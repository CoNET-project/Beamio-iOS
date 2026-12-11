#!/usr/bin/env python3
"""Refresh hashes for registered source entries and the two self pins."""

import hashlib
import json
import os
import re
import sys
import tempfile
from collections import Counter
from pathlib import Path


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def inside(root, relative):
    path = Path(relative)
    if path.is_absolute() or ".." in path.parts:
        raise ValueError("path must stay inside the repository: " + relative)
    result = (root / path).resolve()
    if result != root and root not in result.parents:
        raise ValueError("path must stay inside the repository: " + relative)
    return result


def atomic_write(path, data):
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(mode="wb", dir=path.parent, prefix="." + path.name + ".", delete=False) as stream:
        stream.write(data)
        stream.flush()
        os.fsync(stream.fileno())
        temporary = Path(stream.name)
    os.replace(temporary, path)


def parse_pins(path):
    lines = path.read_text(encoding="utf-8").splitlines()
    found = {}
    for index, line in enumerate(lines):
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        parts = stripped.split()
        if len(parts) != 2 or not re.fullmatch(r"[0-9a-f]{64}", parts[0]):
            raise ValueError("malformed self-pin line " + str(index + 1))
        if parts[1] in found:
            raise ValueError("duplicate self-pin id: " + parts[1])
        found[parts[1]] = (index, parts[0])
    if set(found) != {"freeze-checker", "identifier-registry"}:
        raise ValueError("self-pin ids do not match the two registered ids")
    return lines, found


def main():
    if len(sys.argv) != 5:
        raise ValueError("usage: gen-detector-pins.py <repo> <manifest> <checker> <pins>")

    root = Path(sys.argv[1]).resolve()
    if not root.is_dir():
        raise ValueError("repository root is not a directory")
    manifest_path = inside(root, sys.argv[2])
    checker_path = inside(root, sys.argv[3])
    pins_path = inside(root, sys.argv[4])

    manifest_bytes = manifest_path.read_bytes()
    manifest = json.loads(manifest_bytes.decode("utf-8"))
    block = manifest.get("detector_exemptions")
    if not isinstance(block, dict) or not isinstance(block.get("files"), list):
        raise ValueError("source registration section is malformed")

    categories = manifest.get("categories")
    if not isinstance(categories, list) or not categories:
        raise ValueError("category definitions are missing")
    compiled = []
    for category in categories:
        if not isinstance(category, dict) or not isinstance(category.get("id"), str) or not isinstance(category.get("pattern"), str):
            raise ValueError("category definition is malformed")
        compiled.append((category["id"], re.compile(category["pattern"])))

    updated = []
    seen = set()
    for item in block["files"]:
        if not isinstance(item, dict) or not isinstance(item.get("path"), str):
            raise ValueError("source registration entry is malformed")
        relative = item["path"]
        if relative in seen:
            raise ValueError("duplicate source registration: " + relative)
        seen.add(relative)
        source_path = inside(root, relative)
        body = source_path.read_bytes()
        text = body.decode("utf-8", "replace")
        actual_by_key = {}
        for line_number, line in enumerate(text.splitlines(), start=1):
            for category_id, expression in compiled:
                for match in expression.finditer(line):
                    if match.end() > match.start():
                        key = (category_id, match.group(0))
                        actual_by_key.setdefault(key, []).append(line_number)

        entries = item.get("entries")
        if not isinstance(entries, list):
            raise ValueError("registered hit list is malformed: " + relative)
        expected_by_key = {}
        for entry in entries:
            if not isinstance(entry, dict):
                raise ValueError("registered hit is malformed: " + relative)
            old_line = entry.get("line")
            category_id = entry.get("pattern")
            matched = entry.get("match")
            count = entry.get("count")
            if not isinstance(old_line, int) or isinstance(old_line, bool) or old_line < 1:
                raise ValueError("registered line is invalid: " + relative)
            if not isinstance(category_id, str) or not isinstance(matched, str) or not isinstance(count, int) or isinstance(count, bool) or count < 1:
                raise ValueError("registered hit is invalid: " + relative)
            expected_by_key.setdefault((category_id, matched), []).extend([old_line] * count)
        if set(actual_by_key) != set(expected_by_key) or any(
                len(actual_by_key.get(key, [])) != len(expected_by_key.get(key, []))
                for key in set(actual_by_key) | set(expected_by_key)):
            actual_counts = {key: len(value) for key, value in actual_by_key.items()}
            expected_counts = {key: len(value) for key, value in expected_by_key.items()}
            raise ValueError("registered hit counts, literals, or order differ for " + relative +
                             "; actual=" + repr(actual_counts) + "; expected=" + repr(expected_counts))

        mapped = []
        for key, old_lines in expected_by_key.items():
            actual_lines = actual_by_key[key]
            if old_lines != sorted(old_lines):
                raise ValueError("registered occurrence order is malformed for " + relative + ": " + repr(key))
            mapped.extend(zip(old_lines, actual_lines))
        by_old_line = {}
        for old_line, new_line in mapped:
            by_old_line.setdefault(old_line, []).append(new_line)
        ordered_old_lines = sorted(by_old_line)
        for previous, following in zip(ordered_old_lines, ordered_old_lines[1:]):
            if max(by_old_line[previous]) > min(by_old_line[following]):
                raise ValueError("registered literals changed relative order for " + relative)

        line_changes = []
        cursors = {key: 0 for key in expected_by_key}
        for entry in entries:
            old_line = entry["line"]
            count = entry["count"]
            key = (entry["pattern"], entry["match"])
            cursor = cursors[key]
            new_lines = actual_by_key[key][cursor:cursor + count]
            cursors[key] += count
            if len(set(new_lines)) != 1:
                raise ValueError("one registered hit group moved across lines: " + relative)
            new_line = new_lines[0]
            if old_line != new_line:
                line_changes.append((old_line, new_line, entry["pattern"], entry["match"], count))
                entry["line"] = new_line

        old_hash = item.get("sha256")
        if not isinstance(old_hash, str) or not re.fullmatch(r"[0-9a-f]{64}", old_hash):
            raise ValueError("registered source hash is malformed: " + relative)
        new_hash = sha256(body)
        if old_hash != new_hash or line_changes:
            item["sha256"] = new_hash
            updated.append((relative, old_hash, new_hash, sum(entry["count"] for entry in entries), line_changes))

    pins_lines, pins = parse_pins(pins_path)
    checker_hash = sha256(checker_path.read_bytes())
    manifest_output = (json.dumps(manifest, ensure_ascii=False, indent=2) + "\n").encode("utf-8")
    manifest_hash = sha256(manifest_output)
    pins_lines[pins["freeze-checker"][0]] = checker_hash + " freeze-checker"
    pins_lines[pins["identifier-registry"][0]] = manifest_hash + " identifier-registry"
    pins_output = ("\n".join(pins_lines) + "\n").encode("utf-8")

    atomic_write(manifest_path, manifest_output)
    atomic_write(pins_path, pins_output)

    for relative, old_hash, new_hash, count, line_changes in updated:
        print("UPDATED " + relative + " " + old_hash + " -> " + new_hash + " hits=" + str(count))
        for old_line, new_line, category_id, matched, occurrences in line_changes:
            print("LINE " + relative + ":" + str(old_line) + " -> " + str(new_line) +
                  " pattern=" + category_id + " match=" + matched + " count=" + str(occurrences))
    if not updated:
        print("No registered source hashes changed")
    print("PIN freeze-checker=" + checker_hash)
    print("PIN identifier-registry=" + manifest_hash)
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (OSError, UnicodeError, ValueError, json.JSONDecodeError, re.error) as error:
        print("gen-detector-pins: " + str(error), file=sys.stderr)
        raise SystemExit(2)
