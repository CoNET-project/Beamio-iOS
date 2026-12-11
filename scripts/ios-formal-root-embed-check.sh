#!/usr/bin/env bash
# Formal-only check of the repository root freeze manifest and pwa-embed.lock.
# Sourced by scripts/build-ios-formal.sh and scripts/test-ios-formal-root-embed.sh.
# Does not invent a second packaging mode: it only refuses non-formal embed inputs
# before the authoritative gate runs.
#
# Accepted shapes match scripts/syncEmbeddedPwaZipToNativeShells.sh formal writes:
#   (a) lock classification released (:325 default) or approved (:326-330), and iOS
#       root manifest written at :512 as {"status":"none"} (no freeze_kind);
#   (b) lock classification delegated-freeze (:331-333), and root manifest copied
#       at :507-508 with status frozen and freeze_kind pm-delegated-freeze.
# Refused: candidate / unreleased-test classifications; non-formal freeze_kind;
# status/classification pairs sync never writes together; other unknown combinations.
# Lock and root manifest must agree.
#
# formal_root_embed_check MANIFEST LOCK
#   MANIFEST  repository root pwa-freeze-manifest.json
#   LOCK      repository root pwa-embed.lock
# Prints ACCEPT or REFUSE: reason. Returns 0 accept, 1 refuse.
formal_root_embed_check() {
  local manifest="$1" lock="$2" out
  if [[ ! -f "$manifest" || -L "$manifest" ]]; then
    echo "REFUSE: root pwa-freeze-manifest.json missing or a symlink"
    return 1
  fi
  if [[ ! -f "$lock" || -L "$lock" ]]; then
    echo "REFUSE: root pwa-embed.lock missing or a symlink"
    return 1
  fi
  out="$(/usr/bin/python3 -I - "$manifest" "$lock" <<'PY'
import re, sys

manifest_path, lock_path = sys.argv[1], sys.argv[2]
# Formal lock classifications sync writes on the released / approved / delegated paths.
formal_classifications = {"released", "approved", "delegated-freeze"}
refused_classifications = {"qa-candidate", "unreleased-test"}
delegated_freeze_kind = "pm-delegated-freeze"

try:
    import json
    with open(manifest_path, encoding="utf-8") as f:
        m = json.load(f)
except Exception as e:
    print("REFUSE: root manifest unreadable (%s)" % e)
    sys.exit(0)

if not isinstance(m, dict):
    print("REFUSE: root manifest is not a JSON object")
    sys.exit(0)

status = m.get("status")
fk = m.get("freeze_kind")

classification = None
try:
    with open(lock_path, encoding="utf-8") as f:
        for raw in f:
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            if "=" not in line:
                continue
            k, v = line.split("=", 1)
            if k.strip() == "classification":
                classification = v.strip()
                break
except Exception as e:
    print("REFUSE: pwa-embed.lock unreadable (%s)" % e)
    sys.exit(0)

if classification in refused_classifications:
    print(
        "REFUSE: pwa-embed.lock classification is %r (not a formal sync write)"
        % classification
    )
    sys.exit(0)

if classification not in formal_classifications:
    print(
        "REFUSE: pwa-embed.lock classification is %r, not one of %s"
        % (classification, sorted(formal_classifications))
    )
    sys.exit(0)

if isinstance(fk, str) and "qa" in fk.lower():
    print("REFUSE: root manifest freeze_kind %r is not a formal freeze" % fk)
    sys.exit(0)

# (a) released / approved → sync :512 writes only {"status":"none"} (no freeze_kind).
if classification in ("released", "approved"):
    if status != "none":
        print(
            "REFUSE: classification %r requires root manifest status 'none' (sync :512), got %r"
            % (classification, status)
        )
        sys.exit(0)
    if isinstance(fk, str) and fk:
        print(
            "REFUSE: classification %r root manifest must omit freeze_kind (sync :512), got %r"
            % (classification, fk)
        )
        sys.exit(0)
    print("ACCEPT: status=%s classification=%s (sync formal none-manifest)" % (status, classification))
    sys.exit(0)

# (b) delegated-freeze → sync :507-508 copies frozen delegated manifest.
if classification == "delegated-freeze":
    if status != "frozen":
        print(
            "REFUSE: classification delegated-freeze requires root manifest status 'frozen', got %r"
            % status
        )
        sys.exit(0)
    if fk != delegated_freeze_kind:
        print(
            "REFUSE: classification delegated-freeze requires freeze_kind %r, got %r"
            % (delegated_freeze_kind, fk)
        )
        sys.exit(0)
    sha = m.get("zip_sha256")
    if not isinstance(sha, str) or re.fullmatch(r"[0-9a-f]{64}", sha) is None:
        print("REFUSE: root manifest zip_sha256 is not 64 lowercase hex")
        sys.exit(0)
    print(
        "ACCEPT: status=%s freeze_kind=%s classification=%s zip_sha256=%s"
        % (status, fk, classification, sha)
    )
    sys.exit(0)

print("REFUSE: unexpected formal combination status=%r classification=%r" % (status, classification))
PY
)" || { echo "REFUSE: root embed check failed to run"; return 1; }
  case "$out" in
    ACCEPT:*) echo "$out"; return 0 ;;
    REFUSE:*) echo "$out"; return 1 ;;
    *) echo "REFUSE: unexpected root embed check output: ${out:0:120}"; return 1 ;;
  esac
}
