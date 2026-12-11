#!/usr/bin/env python3
"""qa-freeze-check-ios: 冻结源码 QA 检查器（Beamio-iOS 宿主）。

检查对象是冻结提交（--repo/--rev）或一个目录（--root），不是已打包的制品。
清单（类别、正则、范围、豁免）见同目录 qa-freeze-check-ios.manifest.json；检测脚本自身字面量见 detector_exemptions；检查器与清单自身见 scripts/detector-pins.sha256。

用法:
  qa-freeze-check-ios.py --repo <仓库> --rev <提交> [--sdk-repo <SDK仓库> --sdk-rev <提交>] [--gate formal|repo] [--json 输出]
  qa-freeze-check-ios.py --root <目录> [--sdk-root <目录>] ...
  qa-freeze-check-ios.py --selftest --workdir <临时目录>

退出码: 0 = 门禁通过；1 = 门禁命中（formal 范围命中数大于 0，或 --gate repo 时 repo 范围命中数大于 0）；
        2 = 用法、读取或覆盖错误（不得视为通过）。
"""
import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
MANIFEST_DEFAULT = os.path.join(HERE, "qa-freeze-check-ios.manifest.json")
CHECKER_NAME = "scripts/qa-freeze-check-ios.py"
MANIFEST_NAME = "scripts/qa-freeze-check-ios.manifest.json"
# Detector scripts that may carry registrations (D30). Fixed in the checker; widening needs a reviewed checker change.
DETECTOR_SCOPE = frozenset([
    "scripts/build-ios-formal.sh",
    "scripts/ios-formal-root-embed-check.sh",
    "scripts/verify-ios-console-relay-off.sh",
    "scripts/verify-ios-ota-release.sh",
    "scripts/verify-ios-passcode-no-logging.sh",
    "scripts/verify-ios-qa-marker-off.sh",
    "scripts/verify-ios-webinspector-off.sh",
    "scripts/verify-shell-pwa-version.sh",
    "scripts/test-ios-export-options.sh",
    "scripts/test-ios-formal-delegation.sh",
    "scripts/test-ios-formal-root-embed.sh",
    "scripts/test-ios-gate-exit-map.sh",
    "scripts/syncEmbeddedPwaZipToNativeShells.sh",
    "scripts/voice-v4-pwa-peer.test.ts",
    "scripts/voice-v4-si-loopback.cjs",
])
PRODUCT_PREFIX = "CashTrees_iOS/"
TEST_PREFIXES = ("CashTrees_iOSTests/", "CashTrees_iOSUITests/")


def is_product_path(path):
    return isinstance(path, str) and path.startswith(PRODUCT_PREFIX)


def is_registrable_scope_path(path):
    if not isinstance(path, str) or ".." in path:
        return False
    if is_product_path(path):
        return False
    if path in DETECTOR_SCOPE:
        return True
    return any(path.startswith(p) for p in TEST_PREFIXES)
# Self-exemptions (checker + manifest) are pinned by sha256 in PIN_FILE, not whole-file exempt.
PIN_FILE = "scripts/detector-pins.sha256"
PINNED_SELF = {
    "freeze-checker": CHECKER_NAME,
    "identifier-registry": MANIFEST_NAME,
}


def sha256_bytes(data):
    return hashlib.sha256(data).hexdigest()


def sha256_file(path):
    with open(path, "rb") as f:
        return sha256_bytes(f.read())


def glob_to_regex(pattern):
    """`**` 匹配任意层目录，`*` 不跨目录，`?` 匹配单字符。"""
    out = ""
    i = 0
    while i < len(pattern):
        c = pattern[i]
        if pattern.startswith("**/", i):
            out += "(?:.*/)?"
            i += 3
            continue
        if pattern.startswith("**", i):
            out += ".*"
            i += 2
            continue
        if c == "*":
            out += "[^/]*"
        elif c == "?":
            out += "[^/]"
        else:
            out += re.escape(c)
        i += 1
    return re.compile("^" + out + "$")


class Source:
    """列出文件并读取内容。rev 模式读 git 对象，root 模式读目录。"""

    def __init__(self, repo=None, rev=None, root=None, label=""):
        if (repo is None) == (root is None):
            raise ValueError("需要且只需要 --repo/--rev 或 --root 之一")
        self.repo = repo
        self.rev = rev
        self.root = root
        self.label = label
        self._cache = {}
        if repo is not None:
            if rev is None:
                raise ValueError("--repo 需要 --rev")
            out = subprocess.run(["git", "-C", repo, "rev-parse", "--verify", "-q", rev + "^{commit}"],
                                 capture_output=True, text=True)
            if out.returncode != 0:
                raise ValueError(f"找不到提交: {rev}")
            self.commit = out.stdout.strip()
        else:
            self.commit = None

    def describe(self):
        if self.repo is not None:
            return f"git {self.repo} @ {self.commit}"
        return f"dir {self.root}"

    def files(self):
        if self.repo is not None:
            out = subprocess.run(["git", "-C", self.repo, "ls-tree", "-r", "-z", "--name-only", self.commit],
                                 capture_output=True, check=True).stdout
            return sorted(p.decode("utf-8", "surrogateescape") for p in out.split(b"\0") if p)
        result = []
        for dirpath, dirnames, filenames in os.walk(self.root):
            dirnames[:] = [d for d in dirnames if d != ".git"]
            for name in filenames:
                full = os.path.join(dirpath, name)
                result.append(os.path.relpath(full, self.root).replace(os.sep, "/"))
        return sorted(result)

    def read(self, path):
        if path in self._cache:
            return self._cache[path]
        if self.repo is not None:
            data = subprocess.run(["git", "-C", self.repo, "show", f"{self.commit}:{path}"],
                                  capture_output=True, check=True).stdout
        else:
            with open(os.path.join(self.root, path), "rb") as f:
                data = f.read()
        self._cache[path] = data
        return data


def load_manifest(path):
    with open(path, "r", encoding="utf-8") as f:
        return json.load(f)


def compile_categories(manifest):
    cats = []
    for c in manifest["categories"]:
        cats.append({"id": c["id"], "name": c["name"], "re": re.compile(c["pattern"]),
                     "pattern": c["pattern"],
                     "exempt_allowlist": bool(c.get("exempt_allowlist", False)),
                     "exempt_globs": [glob_to_regex(g) for g in c.get("exempt_globs", [])]})
    pr = manifest["path_rule"]
    path_re = re.compile(pr["pattern"])
    union = re.compile("|".join("(?:%s)" % c["pattern"] for c in manifest["categories"]))
    return cats, union, {"id": pr["id"], "name": pr["name"], "re": path_re}


_UNION_CACHE = {}


def active_categories(cats, path):
    """某文件适用的类别：排除 exempt_globs 命中的类别。"""
    return [c for c in cats if not any(g.match(path) for g in c["exempt_globs"])]


def active_union(active):
    key = tuple(c["id"] for c in active)
    if key not in _UNION_CACHE:
        _UNION_CACHE[key] = re.compile("|".join("(?:%s)" % c["pattern"] for c in active)) if active else None
    return _UNION_CACHE[key]


def is_exempt(path, manifest):
    for ex in manifest["exempt"]:
        if "path" in ex and path == ex["path"]:
            return ex
        if "glob" in ex and glob_to_regex(ex["glob"]).match(os.path.basename(path)):
            return ex
    return None


def in_scope(path, includes):
    return any(glob_to_regex(p).match(path) for p in includes)


BLOB_RE = re.compile(r"[A-Za-z0-9+/=]{40,}")


def blob_spans(line, rule):
    spans = []
    if not rule:
        return spans
    for mm in BLOB_RE.finditer(line):
        tok = mm.group(0)
        if len(tok) < rule["min_len"]:
            continue
        if rule.get("requires_digit") and not re.search(r"[0-9]", tok):
            continue
        if any(ch in tok for ch in rule.get("forbid_chars", "")):
            continue
        spans.append(mm.span())
    return spans


def allowlist_entry(label, data, manifest):
    """仅 manifest 的 third_party_allowlist 中逐个列出的第三方压缩库可享受豁免：路径（label）与 sha256 须同时相符。
    同名但内容不符时不豁免，按普通文件计入。"""
    for e in manifest.get("third_party_allowlist", []):
        if e["label"] == label:
            if sha256_bytes(data) == e["sha256"]:
                return e
            return None
    return None



def fail_tool(message):
    print("qa-freeze-check-ios: " + message, file=sys.stderr)
    sys.exit(2)


def line_spans(line, cats):
    """(category id, matched text) for every non-empty match on one line; one entry per match."""
    spans = []
    for c in cats:
        for match in c["re"].finditer(line):
            if match.end() > match.start():
                spans.append((c["id"], match.group(0)))
    return spans


def registry_failure(path, line_no, pattern_id, message):
    return {
        "path": path,
        "line": line_no,
        "category": "DETECTOR-REGISTRY",
        "class": "REGISTRY",
        "ids": [pattern_id] if pattern_id else [],
        "text": message[:200],
    }


def is_int(value):
    return isinstance(value, int) and not isinstance(value, bool)


def load_registry(manifest, cats):
    """Parse detector_exemptions; malformed shape is a tool error (exit 2)."""
    try:
        return _load_registry(manifest, cats)
    except (AttributeError, TypeError, KeyError, ValueError) as exc:
        fail_tool("malformed detector_exemptions section: %s" % exc)


def _load_registry(manifest, cats):
    block = manifest.get("detector_exemptions")
    if block is None:
        return {}, set()
    if not isinstance(block, dict) or not isinstance(block.get("scope"), list):
        fail_tool("detector_exemptions must be an object with a scope list")
    scope = set()
    for path in block["scope"]:
        if not is_registrable_scope_path(path):
            if is_product_path(path):
                fail_tool("detector scope entry must not be a product path under CashTrees_iOS/: %r" % (path,))
            fail_tool("detector scope entry is not registrable (DETECTOR_SCOPE or iOS test target): %r" % (path,))
        scope.add(path)
    pattern_ids = set(c["id"] for c in cats)
    hex64 = re.compile(r"^[0-9a-f]{64}$")
    registry = {}
    for item in block.get("files", []):
        path = item.get("path")
        if path not in scope:
            fail_tool("detector exemption outside the detector scope: %r" % (path,))
        if path in registry:
            fail_tool("duplicate detector exemption file: %r" % (path,))
        pin = item.get("sha256")
        if not isinstance(pin, str) or not hex64.match(pin):
            fail_tool("detector exemption %s lacks a valid sha256 pin" % path)
        if not isinstance(item.get("reason"), str) or not item["reason"].strip():
            fail_tool("detector exemption %s lacks a file reason" % path)
        keys = {}
        for entry in item.get("entries", []):
            pattern_id = entry.get("pattern")
            line_no = entry.get("line")
            matched = entry.get("match")
            count = entry.get("count")
            if pattern_id not in pattern_ids:
                fail_tool("detector exemption %s names an unknown pattern: %r" % (path, pattern_id))
            if not is_int(line_no) or line_no < 1:
                fail_tool("detector exemption %s has a bad line: %r" % (path, line_no))
            if not isinstance(matched, str) or not matched:
                fail_tool("detector exemption %s has an empty match text" % path)
            if not is_int(count) or count < 1:
                fail_tool("detector exemption %s has a bad count: %r" % (path, count))
            if not isinstance(entry.get("reason"), str) or not entry["reason"].strip():
                fail_tool("detector exemption %s line %s lacks a reason" % (path, line_no))
            key = (line_no, pattern_id, matched)
            if key in keys:
                fail_tool("duplicate detector exemption key in %s: %r" % (path, key))
            keys[key] = count
        registry[path] = {"sha256": pin, "keys": keys, "reason": item["reason"]}
    return registry, scope


def file_text_contribution(text, path, cats, path_rule):
    """Recompute one file's scan contribution (hit_lines, occurrences, category line counts, G10)."""
    hit_lines = 0
    occ = 0
    counts = {}
    file_union = active_union(cats)
    for line in text.splitlines():
        if file_union is not None:
            occ += len(list(file_union.finditer(line)))
        hit_here = None
        for c in cats:
            if any(True for _ in c["re"].finditer(line)):
                hit_here = c["id"]
                break
        if hit_here is not None:
            hit_lines += 1
            counts[hit_here] = counts.get(hit_here, 0) + 1
    path_hit = 1 if (path_rule["re"].search(os.path.basename(path)) or
                     path_rule["re"].search(os.path.dirname(path) or "")) else 0
    if path_hit:
        counts[path_rule["id"]] = counts.get(path_rule["id"], 0) + 1
    return hit_lines, occ, counts, path_hit


def apply_registry(report_scope, source, registry, cats, path_rule, prefix=""):
    """Exempt registered detector hits only while sha and every (line,pattern,match) count match.

    EXEMPT: subtract the file's contribution from the scope report.
    INVALID-SHA / MISMATCH / ABSENT: keep hits gated and record a registry failure (gate fail).
    """
    failures = []
    statuses = []
    exempt_files = set()
    exempt_spans = 0
    for path in sorted(registry):
        label = prefix + path
        pinned = registry[path]
        try:
            body = source.read(path)
        except Exception:
            body = None
        if body is None:
            failures.append(registry_failure(path, 0, None, "registered detector file is absent from the scanned source"))
            statuses.append({"path": path, "status": "ABSENT"})
            continue
        actual_sha = sha256_bytes(body)
        if actual_sha != pinned["sha256"]:
            failures.append(registry_failure(path, 0, None, "detector exemption invalid: sha256 differs from the registered pin"))
            statuses.append({"path": path, "status": "INVALID-SHA", "sha256": actual_sha, "pinned_sha256": pinned["sha256"]})
            continue
        text = body.decode("utf-8", "replace")
        actual = {}
        for line_no, line in enumerate(text.splitlines(), start=1):
            for pattern_id, matched in line_spans(line, cats):
                key = (line_no, pattern_id, matched)
                actual[key] = actual.get(key, 0) + 1
        mismatches = [(key, pinned["keys"].get(key, 0), actual.get(key, 0))
                      for key in sorted(set(actual) | set(pinned["keys"]))
                      if pinned["keys"].get(key, 0) != actual.get(key, 0)]
        if mismatches:
            for key, want, got in mismatches:
                if got < want:
                    failures.append(registry_failure(path, key[0], key[1],
                                                     "registered hit missing: %r registered %d, found %d" % (key[2], want, got)))
            statuses.append({"path": path, "status": "MISMATCH", "keys_off": len(mismatches)})
            continue
        # EXEMPT: only subtract when this file contributed to *this* scope.
        # Registry may include repo-only detectors/tests; subtracting them from
        # formal would wipe unrelated formal hits (e.g. generated lock files).
        spans = sum(actual.values())
        if label not in report_scope["per_file"]:
            exempt_files.add(path)
            exempt_spans += spans
            statuses.append({"path": path, "status": "EXEMPT", "sha256": actual_sha,
                             "keys": len(pinned["keys"]), "spans": spans,
                             "hit_lines_removed": 0, "occurrences_removed": 0,
                             "scope": "out-of-scope"})
            continue
        hit_lines, occ, counts, _path_hit = file_text_contribution(text, path, cats, path_rule)
        report_scope["hit_lines"] = max(0, report_scope["hit_lines"] - hit_lines)
        report_scope["occurrences"] = max(0, report_scope["occurrences"] - occ)
        for cid, n in counts.items():
            report_scope["category_totals"][cid] = max(0, report_scope["category_totals"].get(cid, 0) - n)
        del report_scope["per_file"][label]
        exempt_files.add(path)
        exempt_spans += spans
        statuses.append({"path": path, "status": "EXEMPT", "sha256": actual_sha,
                         "keys": len(pinned["keys"]), "spans": spans,
                         "hit_lines_removed": hit_lines, "occurrences_removed": occ})
    return failures, exempt_files, exempt_spans, statuses


def load_pins(source):
    """Read PIN_FILE: '<sha256> <neutral id>' lines; '#' starts a comment."""
    pins = {}
    try:
        raw = source.read(PIN_FILE)
    except Exception:
        return pins
    hex64 = re.compile(r"^[0-9a-f]{64}$")
    for number, line in enumerate(raw.decode("utf-8", "replace").splitlines(), start=1):
        text = line.strip()
        if not text or text.startswith("#"):
            continue
        parts = text.split()
        if len(parts) != 2 or not hex64.match(parts[0]):
            fail_tool("%s line %d is not '<sha256> <id>'" % (PIN_FILE, number))
        if parts[1] not in PINNED_SELF:
            fail_tool("%s line %d names an unknown pin id %r" % (PIN_FILE, number, parts[1]))
        if parts[1] in pins:
            fail_tool("%s names pin id %r more than once" % (PIN_FILE, parts[1]))
        pins[parts[1]] = parts[0]
    return pins


def apply_self_pins(source, pins, manifest_sha):
    """Resolve pinned self-exemptions. Matching pin → skip as exempt; mismatch → keep gated + failure."""
    exempt = set()
    failures = []
    statuses = []
    files = set(source.files())
    for pin_id in sorted(PINNED_SELF):
        path = PINNED_SELF[pin_id]
        if path not in files:
            statuses.append({"id": pin_id, "path": path, "status": "NOT-SCANNED"})
            continue
        body = source.read(path)
        actual = sha256_bytes(body)
        if pin_id == "identifier-registry" and actual != manifest_sha:
            failures.append(registry_failure(path, 0, None, "self-exemption invalid: scanned manifest differs from the manifest in use"))
            statuses.append({"id": pin_id, "path": path, "status": "LIST-IN-USE-DIFFERS", "sha256": actual})
            continue
        if pin_id not in pins:
            failures.append(registry_failure(path, 0, None, "no sha256 pin recorded for self-exemption %s" % pin_id))
            statuses.append({"id": pin_id, "path": path, "status": "NO-PIN", "sha256": actual})
            continue
        if actual != pins[pin_id]:
            failures.append(registry_failure(path, 0, None, "self-exemption invalid: sha256 differs from pin %s" % pin_id))
            statuses.append({"id": pin_id, "path": path, "status": "INVALID-SHA", "sha256": actual,
                             "pinned_sha256": pins[pin_id]})
            continue
        exempt.add(path)
        statuses.append({"id": pin_id, "path": path, "status": "EXEMPT", "sha256": actual})
    return exempt, failures, statuses


def scan(source, paths, cats, union, path_rule, manifest, scope_name, prefix="", pin_exempt=None):
    per_file = {}
    totals = {c["id"]: 0 for c in cats}
    totals[path_rule["id"]] = 0
    lines_total = 0
    occ_total = 0
    blob_skipped = 0
    allow_suppressed = 0
    text_n = 0
    bin_n = 0
    exempt_n = 0
    exempt_list = []
    allow_list = []
    blob_rule = manifest.get("blob_skip")
    for p in paths:
        label = prefix + p
        ex = is_exempt(p, manifest)
        path_hit = 1 if (path_rule["re"].search(os.path.basename(p)) or path_rule["re"].search(os.path.dirname(p) or "")) else 0
        if pin_exempt and p in pin_exempt:
            exempt_n += 1
            exempt_list.append({"path": label, "reason": "pinned self-exemption (detector-pins.sha256)"})
            continue
        if ex is not None:
            exempt_n += 1
            exempt_list.append({"path": label, "reason": ex.get("reason", "")})
            continue
        data = source.read(p)
        counts = {}
        if b"\x00" in data[:8192]:
            bin_n += 1
            if path_hit:
                counts[path_rule["id"]] = 1
                totals[path_rule["id"]] += 1
                per_file[label] = counts
            continue
        text_n += 1
        text = data.decode("utf-8", "replace")
        allow = allowlist_entry(label, data, manifest)
        if allow is not None:
            allow_list.append({"label": label, "sha256": allow["sha256"]})
        # 白名单仅对“路径与 sha256 均相符”的第三方压缩库生效：去掉其 exempt_allowlist 类别，并启用编码串跳过。
        act = [c for c in cats if not (allow is not None and c.get("exempt_allowlist"))]
        file_union = active_union(act)
        suppressed_union = None
        if allow is not None:
            sup = [c for c in cats if c.get("exempt_allowlist")]
            suppressed_union = active_union(sup)
        eff_blob = blob_rule if (allow is not None and blob_rule and blob_rule.get("only_allowlisted")) else None
        file_blob = 0
        for line in text.splitlines():
            blobs = blob_spans(line, eff_blob)

            def in_blob(pos):
                return any(a <= pos < b for a, b in blobs)
            if file_union is not None:
                for mm in file_union.finditer(line):
                    if in_blob(mm.start()):
                        file_blob += 1
                    else:
                        occ_total += 1
            if suppressed_union is not None:
                allow_suppressed += len(suppressed_union.findall(line))
            hit_here = None
            for c in act:
                if any(not in_blob(mm.start()) for mm in c["re"].finditer(line)):
                    hit_here = c["id"]
                    break
            if hit_here is not None:
                lines_total += 1
                counts[hit_here] = counts.get(hit_here, 0) + 1
                totals[hit_here] += 1
        blob_skipped += file_blob
        if file_blob:
            counts["blob_skipped"] = file_blob
        if path_hit:
            counts[path_rule["id"]] = counts.get(path_rule["id"], 0) + 1
            totals[path_rule["id"]] += 1
        # 仅跳过编码串的文件也须入表，使 per_file 与 blob_skipped 合计可逐项对账。
        if counts:
            per_file[label] = counts
    return {
        "scope": scope_name,
        "text_files": text_n,
        "binary_files_name_checked": bin_n,
        "exempt_files": exempt_n,
        "exempt": exempt_list,
        "allowlisted": allow_list,
        "allowlist_suppressed": allow_suppressed,
        "category_totals": totals,
        "hit_lines": lines_total,
        "occurrences": occ_total,
        "blob_skipped": blob_skipped,
        "per_file": per_file,
    }


def coverage_check(src, manifest):
    """正式入口脚本与 pbxproj 阶段脚本引用的 scripts/ 文件须全部位于 scope_formal（含动态展开）。"""
    entries = ["scripts/build-ios-formal.sh", "CashTrees_iOS.xcodeproj/project.pbxproj"]
    includes = manifest["scope_formal"]["include"]
    files = set(src.files())
    if "CashTrees_iOS.xcodeproj/project.pbxproj" not in files:
        return None, ["入口 pbxproj 不存在，覆盖检查无效"]
    referenced = set()
    dynamic = manifest["scope_formal"].get("dynamic_refs", {})
    for e in entries:
        if e not in files:
            continue
        text = src.read(e).decode("utf-8", "replace")
        for mm in re.finditer(r"scripts/[A-Za-z0-9_.\-]+(\$[A-Za-z_]+[A-Za-z0-9_\-.]*)?", text):
            tok = mm.group(0)
            if "$" in tok:
                if tok in dynamic:
                    referenced.update(dynamic[tok])
                else:
                    referenced.add("UNRESOLVED:" + tok)
            else:
                referenced.add(tok)
    missing = sorted(r for r in referenced if r.startswith("UNRESOLVED:") or not in_scope(r, includes))
    return sorted(referenced), missing


def render(report, manifest_sha, checker_sha, src_desc, sdk_desc, gate):
    lines = []
    lines.append(f"qa-freeze-check-ios  checker={checker_sha[:16]}  manifest={manifest_sha[:16]}  gate={gate}")
    lines.append(f"source: {src_desc}")
    if sdk_desc:
        lines.append(f"sdk:    {sdk_desc}")
    for key in ("formal", "repo"):
        r = report.get(key)
        if r is None:
            continue
        lines.append("")
        lines.append(f"[{key}] text={r['text_files']} binary(name-only)={r['binary_files_name_checked']} "
                     f"exempt={r['exempt_files']} hit_lines={r['hit_lines']} occurrences={r['occurrences']} "
                     f"blob_skipped={r['blob_skipped']}")
        t = r["category_totals"]
        lines.append("  categories(lines): " + " ".join(f"{k}={v}" for k, v in t.items()))
    if "formal" in report:
        lines.append("")
        lines.append("[formal] per-file:")
        for path in sorted(report["formal"]["per_file"]):
            c = report["formal"]["per_file"][path]
            lines.append(f"  {path}  " + " ".join(f"{k}={v}" for k, v in sorted(c.items())))
    if "formal" in report and report["formal"].get("allowlisted"):
        lines.append("")
        lines.append("[formal] allowlisted third-party files (path+sha256 matched): " +
                     "; ".join(f"{a['label']} sha256={a['sha256'][:16]}..." for a in report["formal"]["allowlisted"]) +
                     f" ; suppressed_G2w_occurrences={report['formal']['allowlist_suppressed']}")
    if "coverage" in report:
        cov = report["coverage"]
        lines.append("")
        lines.append(f"coverage: referenced={len(cov['referenced'])} missing_from_scope_formal={cov['missing']}")
        lines.append("coverage referenced: " + ", ".join(cov["referenced"]))
    lines.append("")
    de = report.get("detector_exemptions") or {}
    if de:
        lines.append("")
        lines.append("detector_exemptions: exempt_files=%d exempt_spans=%d failures=%d" % (
            len(de.get("exempt_files") or []), de.get("exempt_spans") or 0, len(de.get("failures") or [])))
        for st in de.get("status") or []:
            lines.append("  %s %s" % (st.get("status"), st.get("path")))
    sp = report.get("self_pins") or {}
    if sp:
        lines.append("")
        lines.append("self_pins: exempt=%d failures=%d" % (
            len(sp.get("exempt_files") or []), len(sp.get("failures") or [])))
        for st in sp.get("status") or []:
            lines.append("  %s %s (%s)" % (st.get("status"), st.get("path"), st.get("id")))
    lines.append("RESULT: " + report["result"])
    return "\n".join(lines)


def run_check(args, manifest, cats, union, path_rule, manifest_sha):
    src = Source(repo=args.repo, rev=args.rev, root=args.root)
    all_files = src.files()
    pins = load_pins(src)
    pin_exempt, pin_failures, pin_statuses = apply_self_pins(src, pins, manifest_sha)
    registry, _scope = load_registry(manifest, cats)
    report = {}
    formal_inc = manifest["scope_formal"]["include"]
    formal_paths = [p for p in all_files if in_scope(p, formal_inc)]
    report["formal"] = scan(src, formal_paths, cats, union, path_rule, manifest, "formal", pin_exempt=pin_exempt)
    reg_failures, exempt_files, exempt_spans, reg_statuses = apply_registry(
        report["formal"], src, registry, cats, path_rule)
    report["detector_exemptions"] = {
        "exempt_files": sorted(exempt_files),
        "exempt_spans": exempt_spans,
        "status": reg_statuses,
        "failures": reg_failures,
    }
    report["self_pins"] = {"exempt_files": sorted(pin_exempt), "status": pin_statuses, "failures": pin_failures}
    sdk_desc = ""
    if args.sdk_repo or args.sdk_root:
        sdk = Source(repo=args.sdk_repo, rev=args.sdk_rev, root=args.sdk_root, label="sdk")
        sdk_inc = manifest["scope_formal"]["sdk_package"]["include"]
        sdk_paths = [p for p in sdk.files() if in_scope(p, sdk_inc)]
        if not sdk_paths:
            print("error: SDK 范围为空，拒绝把 SDK 视为已检查", file=sys.stderr)
            sys.exit(2)
        sub = scan(sdk, sdk_paths, cats, union, path_rule, manifest, "formal-sdk", prefix="SDK:")
        for k in ("text_files", "binary_files_name_checked", "exempt_files", "hit_lines", "occurrences", "blob_skipped"):
            report["formal"][k] += sub[k]
        for k, v in sub["category_totals"].items():
            report["formal"]["category_totals"][k] += v
        report["formal"]["per_file"].update(sub["per_file"])
        report["formal"]["exempt"] += sub["exempt"]
        report["formal"]["allowlisted"] += sub["allowlisted"]
        report["formal"]["allowlist_suppressed"] += sub["allowlist_suppressed"]
        sdk_desc = sdk.describe()
    if args.gate == "repo" or args.report_repo:
        report["repo"] = scan(src, all_files, cats, union, path_rule, manifest, "repo", pin_exempt=pin_exempt)
        # Detector exemptions also apply to repo scope when reporting it.
        apply_registry(report["repo"], src, registry, cats, path_rule)
    referenced, missing = coverage_check(src, manifest)
    report["coverage"] = {"referenced": referenced or [], "missing": missing}
    if referenced is None:
        report["result"] = "ERROR（入口文件不可读）"
        return report, sdk_desc, 2
    if missing:
        report["result"] = "ERROR（入口引用的脚本不在正式范围内，覆盖不完整）"
        return report, sdk_desc, 2
    formal_hits = report["formal"]["hit_lines"] + report["formal"]["category_totals"].get(path_rule["id"], 0)
    registry_gate_fail = bool(reg_failures or pin_failures)
    repo_hits = 0
    if "repo" in report:
        repo_hits = report["repo"]["hit_lines"] + report["repo"]["category_totals"].get(path_rule["id"], 0)
    if args.gate == "formal":
        failed = formal_hits > 0 or registry_gate_fail
    else:
        failed = repo_hits > 0 or formal_hits > 0 or registry_gate_fail
    extra = ""
    if registry_gate_fail:
        extra = " registry_fail=%d" % (len(reg_failures) + len(pin_failures))
    report["result"] = ("FAIL（命中 formal=%d%s%s）" % (formal_hits, "" if "repo" not in report else " repo=%d" % repo_hits, extra)
                        if failed else "PASS（formal 命中 0%s）" % ("" if "repo" not in report else ", repo 命中 %d" % repo_hits))
    return report, sdk_desc, (1 if failed else 0)


def selftest(args, manifest, cats, union, path_rule, checker_sha, manifest_sha):
    """负控 + 变异：干净树 PASS；各类植入 FAIL；pins/registry 变异必须被抓住。"""
    base = os.path.abspath(args.workdir)
    os.makedirs(base, exist_ok=True)
    tree = tempfile.mkdtemp(prefix="selftest-", dir=base)
    results = []

    def write(root, rel, text):
        full = os.path.join(root, rel)
        os.makedirs(os.path.dirname(full), exist_ok=True)
        with open(full, "w", encoding="utf-8") as f:
            f.write(text)

    def write_bytes(root, rel, data):
        full = os.path.join(root, rel)
        os.makedirs(os.path.dirname(full), exist_ok=True)
        with open(full, "wb") as f:
            f.write(data)

    def clean_tree(root):
        write(root, "CashTrees_iOS/Clean.swift", "struct Clean {\n    func f() -> Int { 1 }\n}\n")
        write(root, "CashTrees_iOS.xcodeproj/project.pbxproj", "// clean project\n")
        write(root, "scripts/pwa-embed-digest.sh", "#!/bin/sh\necho digest\n")
        write(root, "CashTrees_iOSTests/CleanTests.swift", "import XCTest\nfinal class CleanTests: XCTestCase {}\n")

    # Selftest trees omit the production detector scripts; strip registrations so ABSENT does not fail clean cases.
    bare = json.loads(json.dumps(manifest))
    bare["detector_exemptions"] = {"scope": sorted(DETECTOR_SCOPE), "files": []}

    def run(root, m=None, sdk_root=None, gate="formal", report_repo=True):
        return run_check(argparse.Namespace(repo=None, rev=None, root=root, sdk_repo=None, sdk_rev=None,
                                            sdk_root=sdk_root, gate=gate, report_repo=report_repo),
                         m if m is not None else bare, cats, union, path_rule, manifest_sha)

    def pins_for(**path_to_body):
        """Build detector-pins.sha256 text for given id→body map using PINNED_SELF paths."""
        lines = ["# selftest pins"]
        for pin_id, body in path_to_body.items():
            lines.append("%s %s" % (sha256_bytes(body if isinstance(body, (bytes, bytearray)) else body.encode("utf-8")), pin_id))
        return "\n".join(lines) + "\n"

    samples = {
        "G5": "let k = CashTreesPWAOtaQA.publicKey",
        "G6": "CashTreesWebInspection.apply(to: webView)",
        "G7": "let u = \"beamio://debug-answer?callId=1\"",
        "G3": "BeamioQALog.write(\"native recovery submit\")",
        "G4": "let f = liveOverrideForTests",
        "G1": "#if BEAMIO_QA",
        "G9": "let m = \"beamio-sdk-qa-only-marker-x\"",
        "G2": "let qaThing = 1",
        "G11": "BeamioVoiceV3.postChatMessageOverride = nil",
    }

    # 1. 干净树 PASS
    root = os.path.join(tree, "clean")
    clean_tree(root)
    report, _, rc = run(root)
    results.append(("干净合成树 formal 应 PASS", rc == 0, report["result"]))

    # 2. 每个类别植入一处标识，formal 须 FAIL 并报出该类别
    for cat_id, sample in samples.items():
        root = os.path.join(tree, "plant-" + cat_id)
        clean_tree(root)
        with open(os.path.join(root, "CashTrees_iOS/Clean.swift"), "a", encoding="utf-8") as f:
            f.write(sample + "\n")
        report, _, rc = run(root)
        got = report["formal"]["category_totals"].get(cat_id, 0)
        results.append((f"植入 {cat_id} 应 FAIL 并报 {cat_id}", rc == 1 and got >= 1,
                        f"rc={rc} {cat_id}={got}"))

    # 3. 植入在 repo-only 文件（测试目录）：formal 应 PASS，repo 应报出
    root = os.path.join(tree, "plant-testonly")
    clean_tree(root)
    write(root, "CashTrees_iOSTests/QaOnly.swift", "let a = BeamioQALog.write(\"x\")\n")
    report, _, rc = run(root)
    repo_hits = report["repo"]["hit_lines"]
    results.append(("测试目录植入：formal 应 PASS、repo 应命中", rc == 0 and repo_hits >= 1,
                    f"rc={rc} repo_hit_lines={repo_hits}"))

    # 4. 检查器自身 + 匹配 pin → 豁免，不计入
    root = os.path.join(tree, "plant-exempt")
    clean_tree(root)
    checker_body = b"# BEAMIO_QA BeamioQALog qaTrail\n"
    write_bytes(root, CHECKER_NAME, checker_body)
    write(root, PIN_FILE, pins_for(**{"freeze-checker": checker_body}))
    report, _, rc = run(root)
    repo_lines = report["repo"]["hit_lines"]
    pin_ex = CHECKER_NAME in (report.get("self_pins") or {}).get("exempt_files", [])
    results.append(("检查器自身 + 匹配 pin：豁免且不计入", rc == 0 and repo_lines == 0 and pin_ex,
                    f"rc={rc} repo_hit_lines={repo_lines} pin_exempt={pin_ex}"))

    # 4b. 检查器自身无 pin → 命中保持门禁
    root = os.path.join(tree, "plant-exempt-nopin")
    clean_tree(root)
    write_bytes(root, CHECKER_NAME, checker_body)
    report, _, rc = run(root)
    pin_fail = len((report.get("self_pins") or {}).get("failures") or [])
    results.append(("检查器自身无 pin：命中保持门禁", rc == 1 and pin_fail >= 1,
                    f"rc={rc} pin_failures={pin_fail} hit_lines={report['formal']['hit_lines']}"))

    # 4c. 检查器 pin 被改坏 → INVALID-SHA，命中保持
    root = os.path.join(tree, "plant-exempt-badpin")
    clean_tree(root)
    write_bytes(root, CHECKER_NAME, checker_body)
    write(root, PIN_FILE, pins_for(**{"freeze-checker": b"not-the-checker-body\n"}))
    report, _, rc = run(root)
    st = {(s.get("id"), s.get("status")) for s in (report.get("self_pins") or {}).get("status") or []}
    results.append(("检查器 pin 变异：INVALID-SHA 且门禁失败", rc == 1 and ("freeze-checker", "INVALID-SHA") in st,
                    f"rc={rc} status={st}"))

    # 5. 路径命中：QA 命名的二进制资源（只做路径检查）
    root = os.path.join(tree, "plant-path")
    clean_tree(root)
    write(root, "CashTrees_iOS/Assets.xcassets/BeamioQaMeasure.png", "\x00\x01binary")
    report, _, rc = run(root)
    results.append(("QA 命名的二进制文件：路径命中 G10，formal 应 FAIL", rc == 1 and report["formal"]["category_totals"].get(path_rule["id"], 0) >= 1,
                    f"rc={rc} G10={report['formal']['category_totals'].get(path_rule['id'], 0)}"))

    # 6. 植入 SDK 包：应 FAIL 且 SDK 命中计入 formal
    sdk_root = os.path.join(tree, "sdk-plant")
    write(sdk_root, "Sources/ConetChatSDK/Mod.swift", "public let x = BeamioQALog.write\n")
    write(sdk_root, "Package.swift", "// swift-tools-version:5.9\n")
    root = os.path.join(tree, "clean-with-sdk")
    clean_tree(root)
    report, _, rc = run(root, sdk_root=sdk_root, report_repo=False)
    results.append(("SDK 包植入：formal 应 FAIL", rc == 1, f"rc={rc}"))

    # 7. 独立词 qa：非白名单的 *.min.js 与普通源码均计入 G2w
    root = os.path.join(tree, "plant-word-minjs")
    clean_tree(root)
    write(root, "Sources/ConetChatSDK/Resources/x.min.js", "var qa=1,b=qa;\n")
    report, _, rc = run(root)
    results.append(("非白名单 *.min.js 中的独立词 qa 计入 G2w", report["repo"]["category_totals"].get("G2w", 0) >= 1,
                    f"repo_G2w={report['repo']['category_totals'].get('G2w', 0)}"))
    # 8. 白名单（路径与 sha256 均相符）
    blob_line = "let k = \"" + "zzQA1234567890abcdefghijklmnopqrstuvwxyzABCDEFGHIJ" + "\"\n"
    vendor = "var qa=1;\n" + blob_line
    vsha = sha256_bytes(vendor.encode("utf-8"))
    m2 = json.loads(json.dumps(bare))
    m2["third_party_allowlist"] = [{"label": "CashTrees_iOS/Vendor.min.js", "sha256": vsha}]
    root = os.path.join(tree, "allow-ok")
    clean_tree(root)
    write(root, "CashTrees_iOS/Vendor.min.js", vendor)
    report, _, rc = run(root, m=m2)
    fp = report["formal"]
    results.append(("白名单文件：独立词 qa 与编码串豁免，formal PASS 且计数", rc == 0 and fp["blob_skipped"] >= 1 and len(fp["allowlisted"]) == 1,
                    f"rc={rc} blob_skipped={fp['blob_skipped']} suppressed={fp['allowlist_suppressed']}"))
    # 9. 同一路径但内容改动（sha256 不符）
    root = os.path.join(tree, "allow-changed")
    clean_tree(root)
    write(root, "CashTrees_iOS/Vendor.min.js", vendor + "var more=qa;\n")
    report, _, rc = run(root, m=m2)
    results.append(("白名单路径内容改动（sha 不符）：不豁免，formal FAIL", rc == 1 and len(report["formal"]["allowlisted"]) == 0,
                    f"rc={rc} allowlisted={len(report['formal']['allowlisted'])}"))
    # 10. 非白名单文件中的随机编码串
    root = os.path.join(tree, "blob-nonallow")
    clean_tree(root)
    write(root, "CashTrees_iOS/Blob.swift", blob_line)
    report, _, rc = run(root)
    results.append(("非白名单文件中的编码串：不跳过，formal FAIL", rc == 1 and report["formal"]["blob_skipped"] == 0,
                    f"rc={rc} blob_skipped={report['formal']['blob_skipped']}"))

    # --- D30 detector_exemptions mutations ---
    det_path = "scripts/verify-ios-qa-marker-off.sh"
    det_body = "#!/bin/sh\n# detector sample with BEAMIO_QA and BeamioQALog\necho BEAMIO_QA\necho BeamioQALog\n"
    det_sha = sha256_bytes(det_body.encode("utf-8"))
    # Find which categories match each line for registration
    det_keys = {}
    for line_no, line in enumerate(det_body.splitlines(), start=1):
        for c in cats:
            for mm in c["re"].finditer(line):
                if mm.end() > mm.start():
                    key = (line_no, c["id"], mm.group(0))
                    det_keys[key] = det_keys.get(key, 0) + 1

    def manifest_with_exemptions(files_block, scope=None):
        m = json.loads(json.dumps(bare))
        m["detector_exemptions"] = {
            "scope": scope if scope is not None else [det_path],
            "files": files_block,
        }
        return m

    def exemption_file(path, sha, keys, reason="detector script self-literal"):
        entries = []
        for (line_no, pattern_id, matched), count in sorted(keys.items()):
            entries.append({
                "line": line_no,
                "pattern": pattern_id,
                "match": matched,
                "count": count,
                "reason": reason,
            })
        return {"path": path, "sha256": sha, "reason": reason, "entries": entries}

    # 11. 匹配 pin+counts → EXEMPT，formal PASS（干净产品树）
    root = os.path.join(tree, "det-exempt-ok")
    clean_tree(root)
    write(root, det_path, det_body)
    m_ok = manifest_with_exemptions([exemption_file(det_path, det_sha, det_keys)])
    report, _, rc = run(root, m=m_ok)
    st = {s.get("path"): s.get("status") for s in (report.get("detector_exemptions") or {}).get("status") or []}
    results.append(("检测脚本匹配登记：EXEMPT 且 formal PASS", rc == 0 and st.get(det_path) == "EXEMPT",
                    f"rc={rc} status={st} hit_lines={report['formal']['hit_lines']}"))

    # 12. 登记 sha 变异 → INVALID-SHA，命中保持
    root = os.path.join(tree, "det-bad-sha")
    clean_tree(root)
    write(root, det_path, det_body)
    bad_sha = "ab" * 32
    m_bad = manifest_with_exemptions([exemption_file(det_path, bad_sha, det_keys)])
    report, _, rc = run(root, m=m_bad)
    st = {s.get("path"): s.get("status") for s in (report.get("detector_exemptions") or {}).get("status") or []}
    results.append(("登记 sha 变异：INVALID-SHA 且门禁失败", rc == 1 and st.get(det_path) == "INVALID-SHA",
                    f"rc={rc} status={st}"))

    # 13. 多登记一处字面量（count 高于实际）→ MISMATCH
    root = os.path.join(tree, "det-extra-reg")
    clean_tree(root)
    write(root, det_path, det_body)
    keys_high = dict(det_keys)
    # bump first key count
    first = next(iter(keys_high))
    keys_high[first] = keys_high[first] + 1
    m_high = manifest_with_exemptions([exemption_file(det_path, det_sha, keys_high)])
    report, _, rc = run(root, m=m_high)
    st = {s.get("path"): s.get("status") for s in (report.get("detector_exemptions") or {}).get("status") or []}
    results.append(("登记 count 高于实际：MISMATCH 且门禁失败", rc == 1 and st.get(det_path) == "MISMATCH",
                    f"rc={rc} status={st}"))

    # 14. 脚本多一处未登记字面量 → MISMATCH，命中保持
    root = os.path.join(tree, "det-extra-hit")
    clean_tree(root)
    extra_body = det_body + "echo liveOverrideForTests\n"
    extra_sha = sha256_bytes(extra_body.encode("utf-8"))
    write(root, det_path, extra_body)
    # register only original keys but with new sha (so sha matches file) — counts won't cover new hit
    m_extra = manifest_with_exemptions([exemption_file(det_path, extra_sha, det_keys)])
    report, _, rc = run(root, m=m_extra)
    st = {s.get("path"): s.get("status") for s in (report.get("detector_exemptions") or {}).get("status") or []}
    results.append(("口径A plant① 受豁免文件多一处未登记字面量", rc == 1 and st.get(det_path) == "MISMATCH",
                    f"rc={rc} status={st} hit_lines={report['formal']['hit_lines']}"))

    # plant② 口径A：检测脚本字面量复制到产品路径仍计入门禁
    root = os.path.join(tree, "plant-a-product-leak")
    clean_tree(root)
    write(root, det_path, det_body)
    write(root, "CashTrees_iOS/LeakedDetectorCopy.swift", det_body)
    m_plant2 = manifest_with_exemptions([exemption_file(det_path, det_sha, det_keys)])
    report, _, rc = run(root, m=m_plant2)
    formal_hits = report["formal"]["hit_lines"]
    results.append(("口径A plant② 检测脚本内容移入产品路径仍门禁失败",
                    rc == 1 and formal_hits >= 1,
                    f"rc={rc} formal_hit_lines={formal_hits}"))

    # 15. 产品文件塞进豁免 scope → tool error exit 2
    root = os.path.join(tree, "det-product-in-scope")
    clean_tree(root)
    write(root, "CashTrees_iOS/Product.swift", "let qaThing = 1\n")
    product_path = "CashTrees_iOS/Product.swift"
    try:
        m_prod = manifest_with_exemptions(
            [exemption_file(product_path, sha256_bytes(b"let qaThing = 1\n"), {(1, "G2", "qaThing"): 1})],
            scope=[product_path],
        )
        # load_registry is called inside run_check — should fail_tool → sys.exit(2)
        report, _, rc = run(root, m=m_prod)
        results.append(("产品文件塞进豁免：应 tool error", False, f"unexpected rc={rc}"))
    except SystemExit as e:
        results.append(("产品文件塞进豁免：应 tool error (exit 2)", e.code == 2, f"exit={e.code}"))

    ok = all(r[1] for r in results)
    lines = [f"selftest checker={checker_sha[:16]} manifest={manifest_sha[:16]} tree={tree}"]
    for name, passed, detail in results:
        lines.append(f"  {'PASS' if passed else 'FAIL'}  {name}  [{detail}]")
    lines.append("SELFTEST " + ("OK" if ok else "FAILED"))
    print("\n".join(lines))
    if not args.keep:
        shutil.rmtree(tree, ignore_errors=True)
    return 0 if ok else 1



def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--repo")
    ap.add_argument("--rev")
    ap.add_argument("--root")
    ap.add_argument("--sdk-repo")
    ap.add_argument("--sdk-rev")
    ap.add_argument("--sdk-root")
    ap.add_argument("--manifest", default=MANIFEST_DEFAULT)
    ap.add_argument("--gate", choices=["formal", "repo"], default="formal")
    ap.add_argument("--report-repo", action="store_true", help="同时统计仓库范围（不影响 formal 门禁）")
    ap.add_argument("--json")
    ap.add_argument("--selftest", action="store_true")
    ap.add_argument("--workdir", help="--selftest 的临时目录（须位于任务临时目录内）")
    ap.add_argument("--keep", action="store_true", help="--selftest 保留临时树以便复核")
    args = ap.parse_args()

    try:
        manifest = load_manifest(args.manifest)
        cats, union, path_rule = compile_categories(manifest)
    except Exception as e:  # 清单不可读：不得视为通过
        print(f"error: 清单读取失败: {e}", file=sys.stderr)
        return 2
    checker_sha = sha256_file(os.path.abspath(__file__))
    manifest_sha = sha256_file(args.manifest)

    if args.selftest:
        if not args.workdir:
            print("error: --selftest 需要 --workdir", file=sys.stderr)
            return 2
        return selftest(args, manifest, cats, union, path_rule, checker_sha, manifest_sha)

    if (args.repo is None) == (args.root is None):
        print("error: 需要且只需要 --repo/--rev 或 --root", file=sys.stderr)
        return 2
    if args.repo is not None and not args.rev:
        print("error: --repo 需要 --rev", file=sys.stderr)
        return 2
    try:
        report, sdk_desc, rc = run_check(args, manifest, cats, union, path_rule, manifest_sha)
    except (subprocess.CalledProcessError, ValueError, OSError) as e:
        print(f"error: {e}", file=sys.stderr)
        return 2
    src_desc = f"git {args.repo} @ {args.rev}" if args.repo else f"dir {args.root}"
    print(render(report, manifest_sha, checker_sha, src_desc, sdk_desc, args.gate))
    if args.json:
        report["checker_sha256"] = checker_sha
        report["manifest_sha256"] = manifest_sha
        report["source"] = src_desc
        report["sdk"] = sdk_desc
        with open(args.json, "w", encoding="utf-8") as f:
            json.dump(report, f, ensure_ascii=False, indent=1, sort_keys=True)
    return rc


if __name__ == "__main__":
    sys.exit(main())
