#!/bin/bash
set -euo pipefail

sdk_dir="$(cd "$(dirname "$0")/../../../chat-sdk-ios/call-v4-sdk" && pwd)"
expected="61062211a927a5ea464d5597fcb42d7e41c3bed4"
actual="$(git -C "$sdk_dir" rev-parse HEAD)"
if [[ "$actual" != "$expected" ]]; then
  echo "Voice V4 iOS SDK revision mismatch: expected $expected, got $actual" >&2
  exit 1
fi
if [[ -n "$(git -C "$sdk_dir" status --porcelain)" ]]; then
  echo "Voice V4 iOS SDK worktree is not clean" >&2
  exit 1
fi
# Linked-tree check. The checks above are kept unchanged.
# Fail-closed: the SDK directory is read from the project's own ConetChatSDK package reference, not from a fixed path.
# Pin (formal release tag v0.2.11 of chat-sdk-ios): the PUSHED SDK commit 0f737c18b357406800637c574d3a377f352a7bf6, read back from the remote main and the tag.
# Formal tag pin. Relay-key checks below are unchanged.
pin_commit="d2884ce2602c60f49622567c05049834a1926119"
pin_tag="v0.2.14"
script_root="$(cd "$(dirname "$0")/.." && pwd -P)"
pbxproj="$script_root/CashTrees_iOS.xcodeproj/project.pbxproj"
if [[ ! -r "$pbxproj" ]]; then
  echo "Linked Voice V4 SDK check: project file not readable: $pbxproj" >&2
  exit 1
fi
if ! pbx_json="$(plutil -convert json -o - "$pbxproj" 2>/dev/null)"; then
  echo "Linked Voice V4 SDK check: project file cannot be parsed: $pbxproj" >&2
  exit 1
fi
if ! rel_path="$(printf '%s' "$pbx_json" | python3 -c '
import json, sys
objs = json.load(sys.stdin)["objects"]
prods = [o for o in objs.values() if o.get("isa") == "XCSwiftPackageProductDependency" and o.get("productName") == "ConetChatSDK"]
if len(prods) != 1:
    sys.exit("expected exactly one ConetChatSDK product dependency, found %d" % len(prods))
pkg = objs.get(prods[0].get("package", ""))
if not pkg or pkg.get("isa") != "XCLocalSwiftPackageReference":
    sys.exit("ConetChatSDK is not a local package reference")
rel = pkg.get("relativePath")
if not isinstance(rel, str) or not rel:
    sys.exit("ConetChatSDK relativePath missing")
print(rel)
')"; then
  echo "Linked Voice V4 SDK check: cannot read ConetChatSDK relativePath from $pbxproj" >&2
  exit 1
fi
case "$rel_path" in
  /*) linked_target="$rel_path" ;;
  *) linked_target="$script_root/$rel_path" ;;
esac
if ! linked_dir="$(cd "$linked_target" 2>/dev/null && pwd -P)"; then
  echo "Linked Voice V4 SDK check: linked directory does not exist: $linked_target" >&2
  exit 1
fi
if ! top_dir="$(git -C "$linked_dir" rev-parse --show-toplevel 2>/dev/null)" || [[ "$(cd "$top_dir" && pwd -P)" != "$linked_dir" ]]; then
  echo "Linked Voice V4 SDK check: linked directory is not a git worktree root: $linked_dir" >&2
  exit 1
fi
if ! linked_head="$(git -C "$linked_dir" rev-parse HEAD 2>/dev/null)"; then
  echo "Linked Voice V4 SDK check: cannot read HEAD of $linked_dir" >&2
  exit 1
fi
if [[ "$linked_head" != "$pin_commit" ]]; then
  echo "Linked Voice V4 SDK check: revision mismatch: pinned $pin_commit, linked $linked_head ($linked_dir)" >&2
  exit 1
fi
if ! tag_commit="$(git -C "$linked_dir" rev-parse --verify --quiet "refs/tags/$pin_tag^{commit}")" || [[ "$tag_commit" != "$pin_commit" ]]; then
  echo "Linked Voice V4 SDK check: formal tag $pin_tag does not resolve to $pin_commit in $linked_dir" >&2
  exit 1
fi
if ! linked_status="$(git -C "$linked_dir" status --porcelain)"; then
  echo "Linked Voice V4 SDK check: git status failed in linked worktree: $linked_dir" >&2
  exit 1
fi
if [[ -n "$linked_status" ]]; then
  echo "Linked Voice V4 SDK check: linked worktree is not clean: $linked_dir" >&2
  exit 1
fi
# Key files of the linked package must exist and declare the product that the project links.
if [[ ! -f "$linked_dir/Package.swift" || ! -d "$linked_dir/Sources/ConetChatSDK" ]]; then
  echo "Linked Voice V4 SDK check: key files missing (Package.swift or Sources/ConetChatSDK): $linked_dir" >&2
  exit 1
fi
if ! grep -Fq 'name: "ConetChatSDK"' "$linked_dir/Package.swift"; then
  echo "Linked Voice V4 SDK check: Package.swift does not declare ConetChatSDK: $linked_dir" >&2
  exit 1
fi
# The pinned SDK must carry the after-connect end branch (protocol 5A). The host opens MarkActive only with it, so a pin without
# it would refuse the peer's F7 after connect.
if ! grep -Fq 'return admitAnsweredEnd(signal, outerFrom: outerFrom, localEoa: localEoa, callId: callId, sessionId: sessionId, nowMs: nowMs)' "$linked_dir/Sources/ConetChatSDK/BeamioVoiceV4InboundAdmission.swift" \
   || ! grep -Fq 'BeamioVoiceV4.afterConnectEndValid(' "$linked_dir/Sources/ConetChatSDK/BeamioVoiceV4InboundAdmission.swift" \
   || ! grep -Fq 'static func afterConnectEndValid(' "$linked_dir/Sources/ConetChatSDK/BeamioVoiceV4.swift"; then
  echo "Linked Voice V4 SDK check: pinned SDK lacks the after-connect end branch (afterConnectEndValid): $linked_dir" >&2
  exit 1
fi
# The host no longer calls the SDK's relay-key helpers. The pinned SDK must still run the relay-key check inside offer and
# accept verification, and must use the same failure code that the host keeps as its own literal.
sdk_v4="$linked_dir/Sources/ConetChatSDK/BeamioVoiceV4.swift"
if ! grep -Fq 'static let relayKeyCheckFailed = "relay_key_check_failed"' "$sdk_v4" \
   || ! grep -Fq 'guard let armor = relayArmorText(channel), relayArmorFormatOK(armor, now: watcher.now()) else { return false }' "$sdk_v4" \
   || ! grep -Fq 'guard offerRelayKeyCheckPassesImpl(offer, recipient: recipient, watcher: watcher) else { return relayKeyCheckFailed }' "$sdk_v4" \
   || ! grep -Fq 'guard relayKeyCheckPassesImpl(parts.ev, recipient: recipient, peer: parts.callee, watcher: watcher),' "$sdk_v4"; then
  echo "Linked Voice V4 SDK check: pinned SDK lacks the relay-key check in offer or accept verification: $linked_dir" >&2
  exit 1
fi
echo "Linked Voice V4 SDK pinned: $linked_dir @ $linked_head (tag $pin_tag)"
echo "Voice V4 iOS SDK r5 verified: $actual"
