# Beamio for iOS

This repository contains the native iOS shell for **Beamio: Onchain Rewards** (`com.beamio.beamio`). The app loads the Beamio consumer PWA from a bundled ZIP and provides iOS integrations for wallet flows, push notifications, deep links, and chat and calls through the [CoNET iOS Chat SDK](https://github.com/CoNET-project/chat-sdk-ios).

## Voice V4 integration status

### Voice relay origin policy

The iOS host and the SDK use named HTTPS origins for SI /post and mailbox and media SSE. Guardian route IDs enter URL construction only as one validated ASCII DNS label; the parsed origin supplies the TLS name and HTTP Host. The legacy entry pool uses the IP only to select the corresponding named roster entry. A roster row without a usable name cannot open a connection. The transport refuses redirects and Upgrade responses. AddressPGP and Guardian RPCs use the same CoNET HTTPS origin checks and a session that refuses redirects.

The isolated SI fixture returns a real 307 for POST and SSE and counts requests to its alternate origin. The test requires zero requests there. Production uses DNS and system TLS validation; the test build uses loopback for its network endpoint while retaining the validated origin in the request.

### Local-first terminal handling against PWA r9

The read-only r9 baseline is `9922ee1e0c5516e22647202971322bc52c13fba9`. The host stops microphone capture, camera and native UI, CallKit, and its audio session on the same turn before the best-effort authenticated end is queued. System hangup also closes locally when the WebView cannot return a command. A subsequent matching page command has no network effect. An authenticated peer end or the 25-second loss terminal performs local teardown without an end echo. The end sender uses the authenticated peer audio route and the native account signer. Both local temporary keys can be cleared before the POST finishes.

Run `r9PairedPwaWorkerOverOriginalSI` with the environment and scripts listed below. The fixture parks individual HTTP POSTs after unwrapping and before the original SI handler. The test checks that local shutdown and sid cleanup complete while the POST is parked, then releases it to verify authenticated delivery. It tests an inbound terminal with an unrelated media POST in flight, both local termination entry points, and 25-second loss. The simulator substitutes the device media, audio session and CallKit endpoints. The tested read-only PWA controls the real Worker and sends commands to the real Swift host ledger.

The production readiness gate now checks the reviewed r9 browser and shell entry digests. The current embedded ZIP remains 0.53.75. Publishing and recording the common PWA ZIP precede same-artifact WKWebView, PushKit and CallKit verification.

### Runtime wiring against PWA r8

The read-only PWA baseline is `86a549cdf6c089e73ad30c9741171d258d05e8dc` from `READY-r8`. The local SDK lock is `c6f7f6b50e5472dcc214db438d712c7355194bb0`.

A cold VoIP wake uses the call and session identifiers to fetch the original recipient armor through separate entry and mailbox OpenPGP layers. The host checks the fetch response and offer envelope, and the SDK admits the original armor through the same authenticated inbox path and deduplication as live delivery. After the system accepts, the host retains the answer intent until the trusted page receives its generation-bound unlock request. The protected callback, signed accept and four pays are verified on both sides. A system hangup emits the active call identity in `nativeCallHangup`; the r8 page forwards one matching `voiceV4Hangup`, which sends the authenticated end control and clears this call's local temporary keys.

`r8PairedPwaWorkerOverOriginalSI` exercises the production cold offer resolver and the host ledger with the r8 PWA controller and Worker. The fixture runs the original SI offer store/fetch and HTTP/SSE media handlers. Its test shell supplies an in-memory index, mailbox, and wake receipt. Enable the host Voice V4 fixture environment documented in `CashTrees_iOSTests/VOICE_V4_TEST_ENV.md`, run the two modes of `scripts/voice-v4-si-loopback.cjs`, and run `scripts/voice-v4-pwa-peer.test.ts` as a Jest test in a disposable archive of the fixed PWA commit. The test uses synthetic system UI events and media, and exchanges PWA commands and host events over localhost. It covers both caller roles, both voice/video directions, authenticated ends from the PWA and the iOS system UI, and the 25-second loss deadline.

The isolated host emitted `voiceV4NativeReady` and the r8 controller used it. The shipped bridge only emits readiness with a verified active bundle and a matching r8 entry script digest. The existing embedded bundle is `0.53.75`. Official shell embedding requires the released common ZIP and a same-artifact check of the trust gate, APNs cold start and system UI.

### Runtime wiring against PWA r7

The read-only PWA baseline is `5ab0d899e0f1226d6f888c9a7433d763f94c2c18`, bound by the PWA team's `READY-r7` marker. Its generation-bound `passcodeUnlock` and `nativeIdentityCheck` reach the trusted `CashTreesIOS` command handler. The host checks the waiting call, account, request ID and page generation, gives the native passcode SDK its existing command shape, and returns the generation with the SDK's answer. Only a successful matching unlock can advance `voiceV4ResumeAnswer` and issue one signed `voiceV4AcceptReady`.

The host connects its call ledger, CallKit answer and audio activation, SDK temporary keys, protected accept verification, four-channel relay transport and terminal cleanup. Each listen and chunk has separate entry and relay OpenPGP layers. Streams use HTTP/SSE and only an explicit successful relay response counts as uplink. The Node PWA Worker and the iOS transport exercise both caller/callee roles in `scripts/voice-v4-pwa-peer.test.ts` and `r7PairedPwaWorkerOverOriginalSI`. They use the original SI listen and chunk handlers, native and PWA OpenPGP, a local exchange for the offer and protected accept, and synthetic media. This test enters the Swift factories and relay transport directly. The tests for the injected bridge and the r7 PWA controller exercise the command shapes and generation gate separately.

The runtime readiness gate remains closed. The fixed r7 caller uses ordinary chat send, while the original SI schedules VoIP wake and creates the `voice_offer_fetch` lookup on `voice_offer_store` with `push:1`. Cold launch still needs one authenticated offer delivery that also uses the approved wake path. The r7 handler for the native system hangup event clears the page without issuing V4's generation-bound `voiceV4Hangup`. Route that event to the same single intent as the page hangup button. The host currently closes locally if it receives no such intent. Both paths need completion and an isolated capture from the real trusted WebView bridge before emitting `voiceV4NativeReady`.

Unit and mixed relay tests use the host fixture mode documented in `CashTrees_iOSTests/VOICE_V4_TEST_ENV.md`. That mode skips app boot network services and the bundled page, stops test SDK Guardian refresh and rejects non-loopback SI destinations. The wrapped fixture listens on `127.0.0.1:18766` and the peeled fixture on `127.0.0.1:18765`. High-port selection requires the XCTest compile flags listed in that test note.

### HI r8 SDK r5 receive handoff (local only, 2026-12-02)

The host now pins the clean local SDK commit `05ebe81e7307f8a557ac8ff97e19f00aaccaf786` and carries the complete read-only r5 contract fixture from `beamio-chat-sdk` `377aeffef04288dc8d5d0a964e1f86abcd7b336c` (manifest SHA256 `40de227917770da59b59ee382ae18cb536ab71e5ad06db212126364c7dd41073`). `VoiceV4RelayReceive` feeds the SI's SSE `B` into SDK `decodeRelayBlob` with a signed-call channel binding, then admits media or signed ready/end through the SDK's shared 64-position receive window. Four channel vectors and sid/tag/replay negatives pass. This is a receive component; no V4 HTTP/SSE listen, media, CallKit, cold answer or terminal runtime is wired to it yet. `voiceV4NativeReady` remains closed. Local `build-for-testing` and all serial host unit tests pass (442 Swift Testing plus 12 XCTest; zero failures).

`VoiceV4RuntimeSession` now stages the verified offer/accept-bound four-channel ready, media, signed end and dual-condition loss state. Its two-direction local vectors pass, including immediate authenticated end and uplink-only recovery. `VoiceV4HostAnswerFactory` stages callee `ev/eV` preparation and SDK-built complete accept after the caller supplies a live answer authorization. Neither component is connected to the live CallKit and HTTP/SSE path, so they do not change the closed runtime gate.

The isolated `scripts/voice-v4-si-loopback.cjs` fixture runs the original local `CoNET-SI/src/util/voiceForward.ts` listen/chunk handlers behind a loopback HTTP/SSE test shell. The fixture loopback `/post` seam supplies a previously peeled SI command or CVC2 literal; it substitutes PGP entry routing, not the SI verification and forwarding functions. With the Voice V4 loopback fixture environment from `CashTrees_iOSTests/VOICE_V4_TEST_ENV.md` in the test target's `.xctestrun`, all four signed v:3 listens returned the exact `voice_ready` handshake, malformed MACs were rejected by SI, valid media arrived as `B` and passed the host/SDK decoder, and replays failed. The serial host test run passed 443 Swift Testing cases plus 12 XCTest cases. The fixed read-only PWA r6 commit was archived into a task-temporary test copy; its two targeted bridge suites passed all 10 cases. This is a codec/relay and mock bridge loopback, not a complete PWA-to-native call.

Contract r5 §7.2 additionally needs a per-call generation on the UI unlock command and its ACK. The read-only PWA r6 `passcodeUnlock` command has only `type,reqId,eoa,passcode`, while the already-unlocked path uses `nativeIdentityCheck`; neither carries the waiting call's `(callId,sessionId,eoa,generation)` or verifies a matching-generation ACK. The PWA integration owner must bind both paths to the current V4 answer intent and wait for the matching ACK before `voiceV4ResumeAnswer`. The host must validate that tuple, strip its metadata before passing the existing passcode command to the SDK, and echo the generation only after successful unlock while the intent remains current. No PWA source was changed in this host pass.

### HI r7 local SDK interface stop (2026-12-02)

The PWA r6 source is `b042472fa8794d04f9bbb96a51ff38ce9070067f`; its four simulated bridge traces pass their SHA256 manifest. The iOS bridge now exposes SDK-backed `voiceEphemeralPrepare` / `voiceEphemeralForget`, stages a complete host-signed offer builder behind the closed runtime gate, and routes `voiceV4DecryptInner` through the caller's retained original offer, generation, and SDK recipient-key-ID selector. The caller's `voiceV4AcceptReceived` also requires the current signer. The new bridge tests and the full serial host suite pass, but these are component tests, not a running V4 call. `voiceV4CreateOffer` still returns `not_ready` because the complete native runtime is not connected. `voiceV4ResumeAnswer` and `voiceV4Hangup` remain closed. No `voiceV4NativeReady` is emitted.

The first required SDK extension is on the receive side of four-channel media. The original SI's `voiceForward.ts` checks the incoming CVC2 locator/MAC and forwards only `B = nonce | ciphertext | tag` as SSE `{t:"c",d:base64(B)}`. Locked SDK r4 only exposes `BeamioVoiceV4.decodeCVC2(literal:...)`, which requires `CVC2 | L | MAC | B`; `DecodedCVC2` cannot be initialized by the host for SDK `FrameSequence` admission. The SDK needs a public decoder for the relay's authenticated `B`, bound to the previously verified local sid/key/channel, returning `DecodedCVC2` without advancing the receive window on failure. It must reuse the current GCM/AAD, role, kind, length, and padding checks. The host must not fabricate a received MAC to call `decodeCVC2`. Per the HI r7 task's explicit SDK-interface stop rule, CallKit V4, cold-answer/accept issuance, four HTTP/SSE channels, authenticated terminal, and the 25-second fallback are not marked complete and will resume after that interface is provided. The shared contract's later r5 commit records the PWA r6 commands; this task retains the specified r4 local copy.

The `feat/call-v4-ios-host` branch contains a checked, read-only copy of the r4 Voice V4 contract vectors in `CashTrees_iOSTests/Fixtures/voice-v4/` (source commit `cf159d7df9a3d4f571090b473bcac77dad4a53c5`, contract SHA256 `b94757af98accf60723e0ead6d175f2f8d02fd4d215bf22b3b5eb3f2b1efa287`, manifest SHA256 `c7cbc8380c434aa9d7d6d674944ff5281c431e7a2f80a782dd0e11b94c9e4a0d`). The injected iOS page bridge now passes the nested signed offer and dial ID unchanged. Staged host gates compare the signed offer with bridge hints, retain the caller's original offer in process memory, use the r4 SDK to reverify received accept and four pays, and bind unlock ACKs to 32-character random generations. The CVC2 receive sequence still admits exactly `[H-63,H]` without wrap.

For local build and unit testing, `CashTrees_iOS.xcodeproj` resolves `ConetChatSDK` from `../../chat-sdk-ios/call-v4-sdk`, now at the clean r4 commit `7d825ef0e1219a7ce1e18854379b6b82a045a8c0`. This local package reference follows that worktree's current HEAD rather than pinning an immutable remote revision; verify its clean HEAD before each build. `xcodebuild build-for-testing` and the complete `CashTrees_iOSTests` target passed 450/450 on iOS 27.0 Simulator, compared with 445/445 against r3. No package was pushed.

The active `BeamioNativeVoiceSignaling`, media channel and CallKit path still use V3; the new SDK hello capability alone does not prove host V4 support. The PWA r4 field package passes a complete signed offer, but this host does not yet provide its `window.BeamioShell` transport or V4 accept/callback runtime. The new `CashTreesIOS` V4 accept command has a strict ACK gate, but a live outgoing call does not yet populate its ledger. `ContentView` continues to reject V4 system start and report requests before CallKit. A V4 native call must stay closed until the complete bridge, callee accept builder, four-channel HTTP/SSE path, authenticated immediate end, cold unlock and 25-second dual-loss behavior are connected and tested together. The 60/5-second control freshness parameter still needs cross-device clock and SSE delay measurements. No native V4 call, cold start, six cross-platform directions, live relay, or release has been accepted.

### Sixth host pass (local only)

The r4 PWA sample manifest (`9ab98600568acbee307fe7b86524faa54ab661fec8db895798bdc6ab1de180f9`) names the checked PWA commit `a9e76f37c8033fc36093c04c100a4ea1df8bc1de`; all 12 sample hashes passed. The iOS project still uses the local `ConetChatSDK` path, and its build now rejects any revision or dirty state other than `7d825ef0e1219a7ce1e18854379b6b82a045a8c0`.

The host now uses the SDK's generation-scoped temporary-key prepare timeout, avoiding a late timeout that could clear a replacement key. Its HTTP relay POST path treats only an explicit JSON boolean `ok:true` as acceptance; empty, malformed, or uncertain responses remain failures, while `target_voice_session_not_found` remains distinct. `build-for-testing` passed with the XCTest compile flags from `CashTrees_iOSTests/VOICE_V4_TEST_ENV.md` enabled in the build configuration; the full serial iOS Simulator unit suite passed **452/452** (r4 baseline 450/450). An initial parallel run had three unrelated state/timing failures; all passed on the full serial rerun.

The runtime remains closed. The exact r4 PWA source chooses `shellVoiceEphemeralV4` for every native caller, but that store sends `voiceEphemeralPrepare/Forget` only through Android's `window.BeamioShell`; iOS injects `CashTreesIOS` and does not supply that transport. The PWA retains temporary-key callback decrypt state only for browser calls. The r4 handoff also leaves the caller generation, decrypted accept delivery, cold-start unlock source, Shown receipt and resume command undefined. Adding a partial `BeamioShell` global in iOS would reroute unrelated page commands. Those cross-package interfaces must be defined and landed before this host can begin a native V4 offer or emit `voiceV4NativeReady`. The current host still has no V4 CallKit, four-channel HTTP/SSE, authenticated terminal, or cold-start runtime acceptance.

## Build locally

1. Install Xcode with an iOS SDK compatible with the project's deployment target. Xcode 27.2 was used for build 105.
2. Open `CashTrees_iOS.xcodeproj` and select the `CashTrees_iOS` scheme. Xcode resolves ZIPFoundation and the CoNET Chat SDK through Swift Package Manager.
3. Run on an iOS simulator or a provisioned device. Hardware features such as push notifications and CallKit should be verified on a physical device. An App Store archive requires authorized signing for the application's bundle identifier.

```sh
xcodebuild -resolvePackageDependencies -project CashTrees_iOS.xcodeproj -scheme CashTrees_iOS
```

## Embedded PWA and updates

- Package exactly one consumer PWA archive, `CashTrees_iOS/SilentPassUI.zip`. The ZIP version and SHA-256 should match the reviewed release record. Verify the archived `.app` also contains exactly one copy with that name.
- The shell launches the bundled PWA offline. It checks `https://beamio.ca/app/update.json` and downloads versioned archives from `https://beamio.ca/app/`. Verify that an update activates only after staging succeeds and that a cold launch preserves the existing wallet state and local data.
- For a release, use a specific commit from this repository. Record the iOS version and build number, embedded ZIP SHA-256, and signed artifact SHA-256 with the test results. TestFlight uploads and public App Store releases are separate steps.

Keep device captures, test-account recovery material, provisioning profiles, and signing credentials out of this repository.

## Verify the release archive

Use the approved PWA version and SHA-256 from the release record. Run the post-build check outside the Xcode build sandbox so it can scan the complete app bundle, including frameworks and other resources.

```sh
scripts/verify-ios-single-zip.sh pre --ver "$PWA_VERSION" --sha256 "$PWA_ZIP_SHA256"
scripts/verify-ios-single-zip.sh post --ver "$PWA_VERSION" --sha256 "$PWA_ZIP_SHA256" "$IOS_ARCHIVE_PATH"
```

The initial `1.5.8 (105)` source import carries PWA `0.52.933`, SHA-256 `f0aa310315164d1edf646b583665fccaa35febdd35cc87572ea3dd0f352c288d`.
