#!/usr/bin/env bash
# Stub tests for formal_root_embed_check. Uses temporary fixtures only; does not rewrite
# repository pwa-freeze-manifest.json / pwa-embed.lock.
#
# Positive fixtures mirror scripts/syncEmbeddedPwaZipToNativeShells.sh formal writes:
#   released / approved → root manifest {"status":"none"} (sync :512); lock classification
#     from :325 default or :326-330 approved path;
#   delegated-freeze → status frozen + freeze_kind pm-delegated-freeze (sync :507-508 / :331-333).
# Calling sync itself needs a real SilentPassUI.zip plus verify-shell-pwa-version.sh (live
# https://beamio.ca/app/update.json); this suite does not access the network, so fields are
# copied from those sync write sites instead of invoking sync.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/ios-formal-root-embed-check.sh"
T="$(mktemp -d "${TMPDIR:-/tmp}/formal-root-embed-test.XXXXXX")"; trap 'rm -rf "$T"' EXIT
Z=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
fails=0

# sync :512 shape for released / approved (no freeze_kind key).
write_none_manifest() {
  printf '%s\n' '{"status": "none"}' > "$1"
}

# Delegated frozen manifest fields (status/freeze_kind/zip_sha256) as copied at sync :507-508.
write_delegated_manifest() {
  printf '%s\n' "{
  \"status\": \"frozen\",
  \"not_frozen\": false,
  \"freeze_kind\": \"pm-delegated-freeze\",
  \"version\": \"0.53.80\",
  \"zip_name\": \"SilentPassUI-0.53.80.zip\",
  \"zip_sha256\": \"$Z\"
}" > "$1"
}

# Non-formal / cross-inconsistent manifests for negative cases.
write_manifest() {  # $1 path, $2 status, $3 freeze_kind
  printf '%s\n' "{
  \"status\": \"$2\",
  \"not_frozen\": false,
  \"freeze_kind\": \"$3\",
  \"version\": \"0.53.80\",
  \"zip_name\": \"SilentPassUI-0.53.80.zip\",
  \"zip_sha256\": \"$Z\"
}" > "$1"
}

# Minimal lock keys matching sync write_lock (:402-410): zip_sha256, zip_ver, classification.
write_lock() {  # $1 path, $2 classification
  printf '%s\n' "# sync-shaped fixture" "zip_sha256=$Z" "zip_ver=0.53.80" "classification=$2" > "$1"
}

expect() {  # $1 name, $2 manifest, $3 lock, $4 ACCEPT|REFUSE
  local out rc got
  out="$(formal_root_embed_check "$2" "$3")"; rc=$?
  if [[ $rc -eq 0 ]]; then got=ACCEPT; else got=REFUSE; fi
  if [[ "$got" == "$4" ]]; then
    echo "ok   $1 -> $got"
  else
    echo "FAIL $1 expected $4 got $got ($out)"
    fails=$((fails + 1))
  fi
}

# --- Positive: sync formal shapes ---
write_none_manifest "$T/none.json"
write_lock "$T/released.lock" "released"
expect formal-released-none "$T/none.json" "$T/released.lock" ACCEPT

write_lock "$T/approved.lock" "approved"
expect formal-approved-none "$T/none.json" "$T/approved.lock" ACCEPT

write_delegated_manifest "$T/deleg.json"
write_lock "$T/deleg.lock" "delegated-freeze"
expect formal-delegated "$T/deleg.json" "$T/deleg.lock" ACCEPT

# --- Negative ---
# Candidate classification (sync :334-336); refuse.
write_manifest "$T/cand.json" "qa-candidate" "qa-candidate-not-frozen"
write_lock "$T/cand.lock" "qa-candidate"
expect candidate-manifest-and-lock "$T/cand.json" "$T/cand.lock" REFUSE

# unreleased-test (sync :337-339 classification; refuse).
write_lock "$T/unreleased.lock" "unreleased-test"
expect unreleased-test-lock "$T/none.json" "$T/unreleased.lock" REFUSE

# Non-formal freeze_kind (refuse even with a formal-looking classification).
write_manifest "$T/frozen-bad-kind.json" "frozen" "qa-candidate-not-frozen"
write_lock "$T/ok-released.lock" "released"
expect frozen-but-bad-kind "$T/frozen-bad-kind.json" "$T/ok-released.lock" REFUSE

# Cross inconsistency: status none with delegated-freeze (sync never writes this).
expect none-but-delegated-lock "$T/none.json" "$T/deleg.lock" REFUSE

# Cross inconsistency: status frozen with released (not delegated-freeze).
write_manifest "$T/frozen-owner.json" "frozen" "owner-freeze"
expect frozen-but-released-lock "$T/frozen-owner.json" "$T/released.lock" REFUSE

# Cross inconsistency: status frozen with approved.
expect frozen-but-approved-lock "$T/frozen-owner.json" "$T/approved.lock" REFUSE

echo "failures: $fails"
exit $fails
