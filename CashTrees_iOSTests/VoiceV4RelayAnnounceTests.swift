@testable import ConetChatSDK
import CryptoKit
import Foundation
import Testing
@testable import CashTrees_iOS

/// Relay announce (protocol §5.2–§5.4, §5 deadline) for the iOS host. Transport cases drive
/// VoiceV4RelayTransport through an injected IO that records calls and never answers.
@MainActor
@Suite(.serialized)
struct VoiceV4RelayAnnounceTests {
    private final class BundleToken {}

    private final class Recorder {
        var routeCalls = 0
        var listenCalls = 0
        var posts = 0
    }

    private final class EventBox: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [VoiceV4RelayTransport.Event] = []
        func append(_ event: VoiceV4RelayTransport.Event) {
            lock.lock(); defer { lock.unlock() }
            events.append(event)
        }
        var hasSetupFailed: Bool {
            lock.lock(); defer { lock.unlock() }
            return events.contains { if case .setupFailed = $0 { return true } else { return false } }
        }
        var hasActive: Bool {
            lock.lock(); defer { lock.unlock() }
            return events.contains { if case .active = $0 { return true } else { return false } }
        }
        var nonAudioSequenceCount: Int {
            lock.lock(); defer { lock.unlock() }
            return events.reduce(into: 0) { count, event in
                if case .nonAudio = event { count += 1 }
            }
        }
        func hasTerminal(_ cause: VoiceV4RuntimeSession.Terminal) -> Bool {
            lock.lock(); defer { lock.unlock() }
            return events.contains { if case .terminal(let c) = $0 { return c == cause } else { return false } }
        }
    }

    private static let nowMs: Int64 = 1_796_256_002_000

    private func fixture() throws -> (offer: [String: Any], accept: [String: Any]) {
        let url = try #require(Bundle(for: BundleToken.self).url(forResource: "offer-accept", withExtension: "json"))
        let wire = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        return (try #require(wire["offer"] as? [String: Any]), try #require(wire["accept"] as? [String: Any]))
    }

    private func session(_ role: VoiceV4RuntimeSession.Role) throws -> VoiceV4RuntimeSession {
        // Prefer an outer withInstalled / withInstalledAsync so Soft cannot restore tableLoad
        // between install and RuntimeSession init under parallel workers. Nested install is OK
        // (NSRecursiveLock); brief install() alone is only for short sync cases.
        VoiceV4FixtureGuardian.install()

        let (offer, accept) = try fixture()
        let caller = try #require(offer["from"] as? String)
        let callee = try #require(accept["from"] as? String)
        let eoa = role == .caller ? caller : callee
        VoiceV4FixtureGuardian.enterRole(eoa)
        return try #require(VoiceV4RuntimeSession(role: role, offer: offer, accept: accept,
            eoa: eoa,
            generation: String(repeating: "a", count: 32), nowMs: Self.nowMs,
            verification: VoiceV4FixtureGuardian.verification))
    }

    private func io(_ recorder: Recorder) -> VoiceV4RelayTransport.IO {
        // routes must invoke its completion; openListen stores the handle from the reply list.
        let stub = [BeamioVoiceV3.Relay(domain: "NODE-1", ip: "10.0.0.1", armor: "armor-1"),
                    BeamioVoiceV3.Relay(domain: "NODE-2", ip: "10.0.0.2", armor: "armor-2")]
        return VoiceV4RelayTransport.IO(
            routes: { reply in
                recorder.routeCalls += 1
                reply(stub)
            },
            listen: { _, _, _, _, opened in
                recorder.listenCalls += 1
                opened({ })
            },
            post: { _, _, done in
                recorder.posts += 1
                done(true)
            })
    }

    private func deadlineMs() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000) + 60_000
    }

    /// Test double for the B6 SDK surface: same identifier format as the SDK at 2625345 (§1).
    private struct FakeRelaySDK: VoiceV4RelaySDK {
        func validRelay(_ text: String?) -> Bool {
            guard let text, (1...63).contains(text.utf8.count) else { return false }
            let bytes = Array(text.utf8)
            guard let first = bytes.first, let last = bytes.last, first != 45, last != 45 else { return false }
            return bytes.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || $0 == 45 }
        }
        /// Unit fakes require a public-key block; the SDK owns complete format verification.
        func hasPublicKeyBlock(_ armor: String) -> Bool { !armor.isEmpty }
    }

    // Callee: only its two own listens open before a verified ready from the caller (§5.4).
    // Stub NODE-* domains are not in the production guardian table; FakeRelaySDK keeps
    // validRelay from failing closed and reopening (which would inflate routeCalls).
    @Test func b6_callee_waits() throws {
        let recorder = Recorder()
        let transport = VoiceV4RelayTransport(session: try session(.callee), deadlineMs: deadlineMs(),
            io: io(recorder), sdk: FakeRelaySDK()) { _ in }
        transport.start()
        #expect(recorder.routeCalls == 2, "callee probes must wait for the caller's verified ready")
        #expect(recorder.posts == 0)
        transport.stop()
    }

    // Caller: its ready probes leave only after its own two listens are ready (§5.3).
    @Test func b6_caller_ready_after_listen() throws {
        let recorder = Recorder()
        let transport = VoiceV4RelayTransport(session: try session(.caller), deadlineMs: deadlineMs(),
            io: io(recorder), sdk: FakeRelaySDK()) { _ in }
        transport.start()
        #expect(recorder.routeCalls == 2, "caller probes must wait for its own listens")
        #expect(recorder.posts == 0)
        transport.stop()
    }

    // Callee accept (§5.2): only the call that completes both own listens triggers it, once.
    // Start-commit: the gate type does not exist, so this file does not compile there (red by compile).
    @Test func b6_listens_callback_fires_once_after_both() {
        let gate = VoiceV4AnnounceGate(role: .callee, ownChannels: ["ev", "eV"])
        #expect(gate.ownListenReady("ev") == false)
        #expect(gate.ownListenReady("eV") == true)
        #expect(gate.ownListenReady("eV") == false)
        #expect(gate.ownListenReady("ev") == false)
    }

    // An unknown channel never completes the set, so the accept waits for both own listens.
    @Test func b6_accept_after_listen() {
        let gate = VoiceV4AnnounceGate(role: .callee, ownChannels: ["ev", "eV"])
        #expect(gate.ownListenReady("cv") == false)
        #expect(gate.ownListenReady("ev") == false)
        #expect(gate.takeProbeOpening() == false, "one own listen is not enough for the callee's ready")
        #expect(gate.ownListenReady("eV") == true)
    }

    // Relay-class ruling: SDK `relay` is classed as host `channel`, host-internal only.
    @Test func b6_relay_class_is_host_channel_only() {
        #expect(VoiceV4RelayErrorClass.hostClass(sdkCode: "relay") == "channel")
        #expect(VoiceV4RelayErrorClass.hostClass(sdkCode: "not_ready") == "not_ready")
        #expect(VoiceV4RelayErrorClass.hostClass(sdkCode: "account") == "account")
        #expect(VoiceV4RelayErrorClass.hostClass(sdkCode: nil) == nil)
    }

    // Relay-class ruling: a relay failure ends without an accept, whatever its host class.
    @Test func b6_relay_error_is_host_channel_no_accept() {
        #expect(VoiceV4RelayErrorClass.classify(sdkCode: "relay")
            == VoiceV4RelayErrorClass.Outcome(hostClass: "channel", emitAccept: false))
    }

    // Deadline (§6 unchanged): with no active call, the transport reports setup failure at the deadline.
    // This is a regression guard for existing behavior, not a red-side proof.
    @Test func b6_deadline_ends_call() async throws {
        let box = EventBox()
        let transport = VoiceV4RelayTransport(session: try session(.callee),
            deadlineMs: Int64(Date().timeIntervalSince1970 * 1000) + 300, io: io(Recorder())) { box.append($0) }
        transport.start()
        for _ in 0..<50 where !box.hasSetupFailed {
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(box.hasSetupFailed)
        transport.stop()
    }
    // MARK: PROTOCOL-B6 host rules (pure, fake SDK seam; the pinned SDK is fail-closed)

    private func table(_ count: Int) -> [BeamioVoiceV3.Relay] {
        (0..<count).map { BeamioVoiceV3.Relay(domain: "NODE-\($0)", ip: "10.0.0.\($0)", armor: "armor-\($0)") }
    }

    // §5.5: the same relay is retried after 1, 2, 4, 8 seconds, then every 8 seconds.
    @Test func b6_retry_schedule() {
        let delays = (0..<6).map { VoiceV4RelayRule.retryDelaySeconds(attempt: $0) }
        #expect(delays == [1, 2, 4, 8, 8, 8])
    }

    // §3: an announced relay is used only when it is in the verified table; an absent one resolves to nothing.
    @Test func b6_resolve_unknown_relay_fails() {
        let nodes = table(3)
        #expect(VoiceV4RelayRule.resolve("NODE-1", table: nodes, sdk: FakeRelaySDK())?.ip == "10.0.0.1")
        #expect(VoiceV4RelayRule.resolve("NODE-9", table: nodes, sdk: FakeRelaySDK()) == nil)
        #expect(VoiceV4RelayRule.resolve("node-1", table: nodes, sdk: FakeRelaySDK())?.domain == "NODE-1")
        #expect(VoiceV4RelayRule.resolve("bad_name", table: nodes, sdk: FakeRelaySDK()) == nil)
    }

    // §5.5 / PLAN §2 b6_loop_460: with 460 routed relays, only the announced one is ever selected.
    @Test func b6_loop_460() {
        let nodes = table(460)
        let picked = VoiceV4RelayRule.resolve("NODE-300", table: nodes, sdk: FakeRelaySDK())
        #expect(picked?.domain == "NODE-300")
        #expect(VoiceV4RelayRule.resolve("NODE-460", table: nodes, sdk: FakeRelaySDK()) == nil)
    }

    // §1, §5.1: the callee's two receive relays come from the verified table; an empty table picks nothing.
    @Test func b6_accept_relays_from_table() {
        let picked = VoiceV4RelayRule.pickAcceptRelays(table(5), sdk: FakeRelaySDK())
        #expect(picked != nil)
        #expect(picked.map { ["NODE-0", "NODE-1", "NODE-2", "NODE-3", "NODE-4"].contains($0.ev.domain) } == true)
        #expect(VoiceV4RelayRule.pickAcceptRelays([], sdk: FakeRelaySDK()) == nil)
    }

    // PROTOCOL-B6 §1, §5.1: a lower-case table domain is announced upper case; without that the validator drops it.
    @Test func b6_accept_relays_upper_case_lower_domain() {
        let lower = [BeamioVoiceV3.Relay(domain: "relay-a", ip: "10.0.0.9", armor: "armor-a")]
        let picked = VoiceV4RelayRule.pickAcceptRelays(lower, sdk: FakeRelaySDK())
        #expect(picked?.ev.domain == "RELAY-A")
        #expect(picked?.eV.domain == "RELAY-A")
    }

    // PROTOCOL-B6 §1, §5.1 (T-PK-3): a domain that fails the identifier rule is dropped; the valid one is still picked.
    @Test func b6_accept_relays_drop_invalid_domain() {
        let mixed = [BeamioVoiceV3.Relay(domain: "NODE_1", ip: "10.0.0.7", armor: "armor-x"),
                     BeamioVoiceV3.Relay(domain: "NODE-2", ip: "10.0.0.2", armor: "armor-2")]
        let picked = VoiceV4RelayRule.pickAcceptRelays(mixed, sdk: FakeRelaySDK())
        #expect(picked?.ev.domain == "NODE-2")
        #expect(picked?.eV.domain == "NODE-2")
    }

    // PLAN §6 T-PK-1 on the production pin: domain + real relayArmor (fixture) both pass; fake armor is refused.
    // Negative control: a validRelay stub that returns false (mutation V3) turns this test red.
    @Test func b6_accept_relays_production_pin_picks_valid_domain() throws {
        let (_, accept) = try fixture()
        let armor = try #require((accept["ev"] as? [String: Any])?["relayArmor"] as? String)
        let nodes = [BeamioVoiceV3.Relay(domain: "NODE-1", ip: "10.0.0.1", armor: armor)]
        let picked = VoiceV4RelayRule.pickAcceptRelays(nodes, sdk: VoiceV4RelaySDKPin.production)
        #expect(picked?.ev.domain == "NODE-1")
        #expect(picked?.eV.domain == "NODE-1")
        #expect(picked?.ev.armor == armor)
        #expect(VoiceV4RelaySDKPin.production.validRelay("NODE-1"))
        #expect(!VoiceV4RelaySDKPin.production.validRelay("node-1"))
        #expect(VoiceV4RelaySDKPin.production.hasPublicKeyBlock(armor))
        #expect(!VoiceV4RelaySDKPin.production.hasPublicKeyBlock("armor-1"))
        #expect(VoiceV4Admission.relayKeyCheckFailed == "relay_key_check_failed")
    }

    // Fail closed: a malformed announced relay (lower case) fails the setup at start, before any probe.
    @Test func b6_malformed_announce_fails_setup_at_start() throws {
        let box = EventBox()
        let transport = VoiceV4RelayTransport(session: try session(.caller), deadlineMs: deadlineMs(),
            io: io(Recorder()), announced: ["ev": "node-1", "eV": "NODE-2"], sdk: FakeRelaySDK()) { box.append($0) }
        transport.start()
        #expect(box.hasSetupFailed)
        transport.stop()
    }

    // A format-invalid announcement (lower case, bad characters) is dropped silently; a well-formed one is adopted.
    @Test func b6_format_invalid_is_silent() {
        #expect(VoiceV4RelayRule.announceVerdict(voice: "node-1", video: "NODE-2", sdk: FakeRelaySDK()) == .silentDrop)
        #expect(VoiceV4RelayRule.announceVerdict(voice: "NODE_1", video: "NODE-2", sdk: FakeRelaySDK()) == .silentDrop)
        #expect(VoiceV4RelayRule.announceVerdict(voice: "NODE-1", video: "NODE-2", sdk: FakeRelaySDK()) == .adopt)
    }

    // §3: a relay missing from the verified table is refreshed once; a second miss is invalid.
    @Test func b6_lookup_miss_refreshes_once() {
        let now: Int64 = 1_000, deadline: Int64 = 60_000
        #expect(VoiceV4RelayRule.lookupVerdict(found: false, refreshed: false, nowMs: now, deadlineMs: deadline) == .refresh)
        #expect(VoiceV4RelayRule.lookupVerdict(found: false, refreshed: true, nowMs: now, deadlineMs: deadline) == .invalid)
        #expect(VoiceV4RelayRule.lookupVerdict(found: true, refreshed: true, nowMs: now, deadlineMs: deadline) == .adopt)
    }

    // §3: the refresh time counts toward the 60 s deadline; after the deadline a miss is invalid without a refresh.
    @Test func b6_refresh_counts_toward_60s() {
        #expect(VoiceV4RelayRule.lookupVerdict(found: false, refreshed: false, nowMs: 59_999, deadlineMs: 60_000) == .refresh)
        #expect(VoiceV4RelayRule.lookupVerdict(found: false, refreshed: false, nowMs: 60_000, deadlineMs: 60_000) == .invalid)
    }

    // Mid-call invalid re-announce is ignored (old relay kept); before active it fails the setup.
    @Test func b6_invalid_after_active_keeps_relay() {
        #expect(VoiceV4RelayRule.onInvalidAnnounce(active: true) == .keepOld)
        #expect(VoiceV4RelayRule.onInvalidAnnounce(active: false) == .fail)
    }

    // The relay failure and the host's own 60 s timeout end with the same code (local_hangup), never connection_lost.
    @Test func b6_fail_code_is_timeout_code() {
        #expect(VoiceV4RelayRule.setupFailureCause == .localHangup)
        #expect(VoiceV4RelayRule.setupFailureCause.rawValue == "local_hangup")
        #expect(VoiceV4RelayRule.setupFailureCause != .connectionLost)
    }

    // MARK: Mutation-guarded checks: V6 and V7 (listen relay kept across reopen),
    // V11 (a failed create releases its sids), V14 (a ready announce is gated by the host verdict).

    /// Records what the transport hands to its IO seam. Every call arrives on the main queue.
    private final class LinkBox {
        var routes: [BeamioVoiceV3.Relay] = []
        var verified: [BeamioVoiceV3.Relay] = []
        var verifiedCalls = 0
        var mediaEntries: [BeamioVoiceV3.Relay] = []
        var routeCalls = 0
        var posts = 0
        var listens: [Captured] = []
        private let mediaLock = NSLock()
        private var mediaEntryDomains: [String] = []
        private var excludedMediaKeys = Set<String>()
        private var excludedLookupMainThreadFlags: [Bool] = []
        private var excludedLookupValues: [Set<String>] = []
        private var prepareActions: [PrepareAction] = []
        private var prepareCalls = 0
        private var completedPrepareCalls = 0
        private var heldPrepareCompletion: ((String?) -> Void)?

        enum PrepareAction: Equatable { case fail, succeed, hold }

        var capturedMediaEntries: [String] {
            mediaLock.lock(); defer { mediaLock.unlock() }
            return mediaEntryDomains
        }
        var mediaExclusionMainThreadFlags: [Bool] {
            mediaLock.lock(); defer { mediaLock.unlock() }
            return excludedLookupMainThreadFlags
        }
        var capturedMediaExclusions: [Set<String>] {
            mediaLock.lock(); defer { mediaLock.unlock() }
            return excludedLookupValues
        }
        var preparationsStarted: Int {
            mediaLock.lock(); defer { mediaLock.unlock() }
            return prepareCalls
        }
        var preparationsCompleted: Int {
            mediaLock.lock(); defer { mediaLock.unlock() }
            return completedPrepareCalls
        }

        func recordMediaEntry(_ domain: String) {
            mediaLock.lock(); defer { mediaLock.unlock() }
            mediaEntryDomains.append(domain)
        }

        func setMediaPrepareActions(_ actions: [PrepareAction]) {
            mediaLock.lock(); defer { mediaLock.unlock() }
            prepareActions = actions
        }

        func readMediaExcludedKeys() -> Set<String> {
            mediaLock.lock(); defer { mediaLock.unlock() }
            excludedLookupMainThreadFlags.append(Thread.isMainThread)
            excludedLookupValues.append(excludedMediaKeys)
            return excludedMediaKeys
        }

        func excludeMediaEntry(_ domain: String) {
            mediaLock.lock(); defer { mediaLock.unlock() }
            excludedMediaKeys.insert(domain.uppercased())
        }

        func prepareMedia(_ literal: Data, completion: @escaping (String?) -> Void) {
            mediaLock.lock()
            prepareCalls += 1
            let action = prepareActions.indices.contains(prepareCalls - 1) ? prepareActions[prepareCalls - 1] : .succeed
            if action == .hold {
                heldPrepareCompletion = completion
                mediaLock.unlock()
                return
            }
            mediaLock.unlock()
            completion(action == .succeed ? literal.base64EncodedString() : nil)
            mediaLock.lock(); completedPrepareCalls += 1; mediaLock.unlock()
        }

        func finishHeldPreparation(with value: String?) {
            mediaLock.lock()
            let completion = heldPrepareCompletion
            heldPrepareCompletion = nil
            mediaLock.unlock()
            completion?(value)
            mediaLock.lock(); completedPrepareCalls += 1; mediaLock.unlock()
        }
    }

    private struct Captured {
        let sid: String
        let relay: String
        let onMessage: ([String: Any]) -> Void
        let onClose: () -> Void
    }

    private final class Slot<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: T?
        func set(_ value: T) { lock.lock(); defer { lock.unlock() }; stored = value }
        var value: T? { lock.lock(); defer { lock.unlock() }; return stored }
    }

    /// Stands in for the SDK seam with a fixed set of accepted relays.
    private struct AllowOnlySDK: VoiceV4RelaySDK {
        let allowed: Set<String>
        func validRelay(_ text: String?) -> Bool { text.map { allowed.contains($0) } ?? false }
        func hasPublicKeyBlock(_ armor: String) -> Bool { VoiceV4RelayKeyIds.hasPublicKeyBlock(armor) }
    }

    private func relay(_ domain: String) -> BeamioVoiceV3.Relay {
        BeamioVoiceV3.Relay(domain: domain, ip: "10.0.0.1", armor: "armor-\(domain)")
    }

    private func fixtureRelayPair() throws -> (ev: BeamioVoiceV3.Relay, eV: BeamioVoiceV3.Relay) {
        let (_, accept) = try fixture()
        let evArmor = try #require((accept["ev"] as? [String: Any])?["relayArmor"] as? String)
        let eVArmor = try #require((accept["eV"] as? [String: Any])?["relayArmor"] as? String)
        return (BeamioVoiceV3.Relay(domain: "TESTRELAY3", ip: "10.0.0.3", armor: evArmor),
                BeamioVoiceV3.Relay(domain: "TESTRELAY4", ip: "10.0.0.4", armor: eVArmor))
    }

    private func linkIO(_ link: LinkBox) -> VoiceV4RelayTransport.IO {
        var io = VoiceV4RelayTransport.IO(
            routes: { completion in
                link.routeCalls += 1
                completion(link.routes)
            },
            listen: { target, command, onMessage, onClose, onCancel in
                link.listens.append(Captured(sid: command["sessionId"] as? String ?? "",
                    relay: target.domain, onMessage: onMessage, onClose: onClose))
                onCancel({ })
            },
            post: { _, _, completion in
                link.posts += 1
                completion(true)
            })
        io.mediaEntries = { link.mediaEntries }
        io.prepareMedia = { _, literal, done in link.prepareMedia(literal, completion: done) }
        io.mediaExcludedKeys = { link.readMediaExcludedKeys() }
        io.postMedia = { _, entry, _, _, done in
            link.recordMediaEntry(entry.domain)
            done(.classify(httpStatus: 200, body: "{\"ok\":true}", transportError: "", elapsedMs: 1))
        }
        return io
    }

    /// Drains `DispatchQueue.main` (transport schedules listen work there) then sleeps until `condition` or timeout.
    private func waitUntil(seconds: Double, _ condition: @escaping () -> Bool) async -> Bool {
        for _ in 0..<Int(seconds * 20) where !condition() {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.async { cont.resume() }
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }

    private func realNowMs() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    private func hexData(_ hex: String) -> Data {
        Data(stride(from: 0, to: hex.count, by: 2).map { offset in
            let start = hex.index(hex.startIndex, offsetBy: offset)
            return UInt8(hex[start..<hex.index(start, offsetBy: 2)], radix: 16)!
        })
    }

    private func prepareSids(_ sids: [String], role: String) async throws {
        for sid in sids {
            VoiceV4SdkAdapter.forget(sid: sid)
            let prepared = await withCheckedContinuation { continuation in
                VoiceV4SdkAdapter.prepare(role: role, sid: sid, needPgp: false) { continuation.resume(returning: $0) }
            }
            guard case .success = prepared else {
                Issue.record("SDK prepare failed for \(sid)")
                throw VoiceV4SdkAdapter.Failure.notReady
            }
        }
    }

    /// A caller-signed voice_channel_ready_v3 on incoming channel `name`, sealed as an SSE event. Its time is
    /// `nowMs` because the transport checks freshness against the real clock.
    private func readyEvent(_ name: String, offer: [String: Any], accept: [String: Any],
                            voiceRelay: String, videoRelay: String, nowMs: Int64) throws -> [String: Any] {
        let receiver = name.hasPrefix("c") ? offer : accept
        let material = try #require(receiver[name] as? [String: Any])
        let sid = try #require(material["sid"] as? String)
        let keyText = try #require(material["key"] as? String)
        let wkText = try #require(material["wk"] as? String)
        let key = try #require(Data(base64Encoded: keyText))
        let wk = try #require(Data(base64Encoded: wkText))
        let sender = try #require((name.hasPrefix("c") ? accept : offer)["from"] as? String)
        let callId = try #require(offer["callId"] as? String)
        let sessionId = try #require(offer["sessionId"] as? String)
        var frame: [String: Any] = ["type": "voice_channel_ready_v3", "callId": callId, "sessionId": sessionId,
            "from": sender, "at": nowMs, "seq": Int64(1), "voiceRelay": voiceRelay, "videoRelay": videoRelay]
        let canonical = try #require(BeamioVoiceV4.frameCanonical(frame))
        let secret = String(repeating: name.hasPrefix("c") ? "22" : "11", count: 32)
        frame["sig"] = try #require(BeamioNativeEthSigner.signEip191(privateKeyHex: secret, message: canonical))
        let opened = BeamioVoiceV4Chunk.Opened(kind: 2, role: name.hasPrefix("c") ? 1 : 0, flags: 0,
            seq: 0, captureMs: UInt64(nowMs), frameId: 0, fragIdx: 0, fragCnt: 1,
            data: try JSONSerialization.data(withJSONObject: frame))
        let literal = try BeamioVoiceV4Chunk.seal(locator: hexData(sid), key: key, wk: wk, frame: opened)
        return ["t": "c", "d": literal.dropFirst(36).base64EncodedString()]
    }

    /// An offer from the caller key (secret "11") to `to`, built at `nowMs` so that it passes verifyOffer now.
    /// Same construction as VoiceV4ContractTests.freshCallerOffer; the fixture offer has expired.
    private func freshCallerOffer(to: String, nowMs: Int64, callId: String = String(repeating: "5", count: 32),
                                  sessionId: String = String(repeating: "6", count: 32)) -> [String: Any] {
        let key = Array(hexData(String(repeating: "11", count: 32)))
        let from = BeamioNativeEthSigner.address(privateKey: key)!.lowercased()
        let expires = nowMs + 120_000
        let temp = "0x" + String(repeating: "d", count: 40)
        let armor: String = {
            if let url = Bundle(for: BundleToken.self).url(forResource: "offer-accept", withExtension: "json"),
               let root = try? JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any],
               let offer = root["offer"] as? [String: Any],
               let cv = offer["cv"] as? [String: Any],
               let a = cv["relayArmor"] as? String { return a }
            return ""
        }()
        func channel(_ role: String, sid: String) -> [String: Any] {
            var ch: [String: Any] = ["sid": sid, "key": "AAAA", "wk": "AAAA", "temp": temp, "tempPgpFpr": "",
                                     "relayArmor": armor]
            var auth: [String: Any] = ["from": from, "validUntil": expires]
            ch["auth"] = auth
            let canonical = BeamioVoiceV4.authCanonical(callId: callId, sessionId: sessionId, role: role, channel: ch)!
            auth["sig"] = BeamioNativeEthSigner.signEip191(privateKey: key, message: canonical)!
            ch["auth"] = auth
            return ch
        }
        var offer: [String: Any] = [
            "type": "voice_call_offer_v1", "proto": 4, "callId": callId, "sessionId": sessionId,
            "from": from, "to": to, "codec": "opus", "createdAt": nowMs, "expiresAt": expires,
            "timestamp": nowMs, "cv": channel("cv", sid: String(repeating: "3", count: 32)),
            "cV": channel("cV", sid: String(repeating: "4", count: 32)),
        ]
        let canonical = BeamioVoiceV4.offerCanonical(offer)!
        offer["sig"] = BeamioNativeEthSigner.signEip191(privateKey: key, message: canonical)!
        return offer
    }

    /// Callee on the fixture: both listens open and ready, then the caller's ready arrives on `ev`.
    /// Returns the route lookups the transport starts after that ready. Each lookup is the first step of a probe,
    /// so a non-zero count shows the ready was admitted and its announce adopted. Sealing needs the EOA signer,
    /// which a unit test does not have, so the probe itself is not asserted past its first step.
    private func calleeReadyDelta(sdk: VoiceV4RelaySDK,
                                  readyRelays: (voice: String, video: String)) async throws -> Int {
        let (offer, accept) = try fixture()
        let rtSession = try session(.callee)
        let evSid = try #require((accept["ev"] as? [String: Any])?["sid"] as? String)
        let eVSid = try #require((accept["eV"] as? [String: Any])?["sid"] as? String)
        try await prepareSids([evSid, eVSid], role: "callee")
        let link = LinkBox()
        link.routes = [relay("TESTRELAY3"), relay("TESTRELAY4")]
        let transport = VoiceV4RelayTransport(session: rtSession, deadlineMs: deadlineMs(),
            io: linkIO(link), listenPick: ["ev": "TESTRELAY3", "eV": "TESTRELAY4"], sdk: sdk) { _ in }
        transport.start()
        #expect(await waitUntil(seconds: 10) { link.listens.count == 2 })
        let base = link.routeCalls
        let evListen = link.listens.first { $0.sid == evSid }
        evListen?.onMessage(["ok": true, "type": "voice_ready", "listen": 3, "v": 2, "sessionId": evSid])
        let ready = try readyEvent("ev", offer: offer, accept: accept, voiceRelay: readyRelays.voice,
            videoRelay: readyRelays.video, nowMs: realNowMs())
        evListen?.onMessage(ready)
        try? await Task.sleep(for: .milliseconds(600))
        transport.stop()
        return link.routeCalls - base
    }

    // V14: a ready whose announced relays fail the host verdict is dropped silently, before any probe.
    // The positive control runs the same ready with valid relays, which must be admitted and probed; otherwise the
    // silent case would pass vacuously.
    @Test func b6_ready_with_rejected_announce_is_silent() async throws {
        // The session admits this ready: the relays are well formed under the production rule, so only the host verdict can drop it.
        let (offer, accept) = try fixture()
        let frame = try readyEvent("ev", offer: offer, accept: accept, voiceRelay: "REJECT-A",
            videoRelay: "REJECT-B", nowMs: realNowMs())
        guard case .ready(let channel, let relays, _)? = try session(.callee).receiveSSE(frame, channel: "ev", nowMs: realNowMs()) else {
            Issue.record("the session must admit a ready with well-formed relays")
            return
        }
        #expect(channel == "ev" && relays.voiceRelay == "REJECT-A" && relays.videoRelay == "REJECT-B")
        let rejected = try await calleeReadyDelta(sdk: AllowOnlySDK(allowed: ["TESTRELAY3", "TESTRELAY4"]),
            readyRelays: ("REJECT-A", "REJECT-B"))
        #expect(rejected == 0, "a ready whose relays fail the host verdict must start no probe")
        let admitted = try await calleeReadyDelta(sdk: VoiceV4RelaySDKPin.production,
            readyRelays: ("TESTRELAY3", "TESTRELAY4"))
        #expect(admitted > 0, "positive control: the same ready is adopted and its relays are looked up when valid")
    }

    // V6, V7 (T-RS-4): a listen that reopens keeps the relay it already listened on, even when routes now list another first.
    @Test func b6_reopen_keeps_listen_relay() async throws {
        try await VoiceV4FixtureGuardian.withInstalledAsync {
            let rtSession = try session(.callee)
            let (_, accept) = try fixture()
            let evSid = try #require((accept["ev"] as? [String: Any])?["sid"] as? String)
            let eVSid = try #require((accept["eV"] as? [String: Any])?["sid"] as? String)
            try await prepareSids([evSid, eVSid], role: "callee")
            let link = LinkBox()
            link.routes = [relay("RELAY-A"), relay("RELAY-B")]
            // FakeRelaySDK: RELAY-* stubs are not production guardian domains.
            let transport = VoiceV4RelayTransport(session: rtSession, deadlineMs: deadlineMs(),
                io: linkIO(link), sdk: FakeRelaySDK()) { _ in }
            transport.start()
            #expect(await waitUntil(seconds: 20) { link.listens.count == 2 })
            #expect(link.listens.first { $0.sid == evSid }?.relay == "RELAY-A")
            link.routes = [relay("RELAY-B"), relay("RELAY-A")]
            link.listens.first { $0.sid == evSid }?.onClose()
            #expect(await waitUntil(seconds: 20) { link.listens.filter { $0.sid == evSid }.count == 2 })
            #expect(link.listens.last { $0.sid == evSid }?.relay == "RELAY-A",
                "a reopened listen must stay on the relay it already listened on")
            transport.stop()
        }
    }

    private func withRealCalleeG2<T>(calleeEoa: String, armor: String, reqId: Int, _ body: () async throws -> T) async throws -> T {
        let readyHost = await TestSupportSdkState.requireVerificationHost()
        #expect(readyHost, "SDK verification host must be ready for init")
        let nodes: [[String: Any]] = [[
            "ip": "203.0.113.13",
            "domain": "1C6E08F30B2C01CE",
            "region": "us",
            "armoredPublicKey": armor,
        ]]
        let res = try await PublicInitPath.initAccount(eoa: calleeEoa, reqId: reqId, nodes: nodes)
        #expect(res.ready, "PublicInitPath.initAccount must reach ready (ackOk=\(String(describing: res.ackOk)))")
        do {
            let value = try await body()
            await MainActor.run { PublicInitPath.endAccountSession() }
            return value
        } catch {
            await MainActor.run { PublicInitPath.endAccountSession() }
            throw error
        }
    }

    // V11 (T-AC-2): a create that fails after taking its sids releases them, so the next create is not refused as not_ready.
    @Test func b6_failed_create_releases_owned_sids() async throws {
        // FixtureGuardian: production.validRelay(TESTRELAY*) + verifyOffer need the seeded guardian table.
        try await VoiceV4FixtureGuardian.withInstalledAsync {
            let (offer, accept) = try fixture()
            let calleeEoa = try #require(accept["from"] as? String)
            let evArmor = try #require((accept["ev"] as? [String: Any])?["relayArmor"] as? String)
            try await withRealCalleeG2(calleeEoa: calleeEoa, armor: evArmor, reqId: 9001) {
                let callerOffer = freshCallerOffer(to: calleeEoa, nowMs: realNowMs())
                let callerEoa = try #require(callerOffer["from"] as? String)
                let callId = try #require(callerOffer["callId"] as? String)
                let sessionId = try #require(callerOffer["sessionId"] as? String)
                let (chainArmor, chainSubkeyFp) = try Self.syntheticCallerKey()
                let savedTransport = AddressPGPChain.transport
                AddressPGPChain.transport = Self.mockChainTransport(
                    keyID: String(chainSubkeyFp.suffix(16)).uppercased(),
                    armor: chainArmor,
                    routeArmor: (offer["cv"] as? [String: Any])?["relayArmor"] as? String ?? ""
                )
                BeamioCallerKeyJudge.forgetVerdicts()
                _ = BeamioCallKeyStore.remove(eoa: calleeEoa)
                defer {
                    AddressPGPChain.transport = savedTransport
                    BeamioCallerKeyJudge.forgetVerdicts()
                    _ = BeamioCallKeyStore.remove(eoa: calleeEoa)
                }
                let verdict = BeamioCallerKeyJudge.judge(callerEoa: callerEoa, localEoa: calleeEoa,
                                                         callId: callId, sessionId: sessionId, now: Date())
                #expect(verdict.passes, "synthetic chain verdict must admit accept creation")
                let factory = VoiceV4HostAnswerFactory(verification: VoiceV4FixtureGuardian.verification)
                defer { factory.reset() }
                // First currentlyAuthorized() is the sync create guard (must pass). Every later stillCurrent
                // check must fail as .notReady. Do not race authorized.set(false) against a fast prepare —
                // under parallel load prepare can finish before the revoke and yield .success.
                let authCalls = Slot<Int>()
                authCalls.set(0)
                let first = Slot<Result<[String: Any], VoiceV4SdkAdapter.Failure>>()
                let relays = try fixtureRelayPair()
                factory.create(offer: callerOffer, eoa: calleeEoa,
                    generation: String(repeating: "a", count: 32), relays: relays,
                    currentlyAuthorized: {
                        let n = (authCalls.value ?? 0) + 1
                        authCalls.set(n)
                        return n == 1
                    }) { first.set($0) }
                #expect(await waitUntil(seconds: 30) { first.value != nil })
                guard case .failure(.notReady)? = first.value else {
                    Issue.record("the revoked create must fail as not_ready; got \(String(describing: first.value))")
                    return
                }
                let second = Slot<Result<[String: Any], VoiceV4SdkAdapter.Failure>>()
                factory.create(offer: callerOffer, eoa: calleeEoa,
                    generation: String(repeating: "a", count: 32), relays: relays,
                    currentlyAuthorized: { true }) { second.set($0) }
                // With the sids released, the second create goes on to prepare and completes later. A leaked sid refuses it at once.
                #expect(second.value == nil, "a second create must not be refused as not_ready after a failed one")
                #expect(await waitUntil(seconds: 30) {
                    if case .success? = second.value { return true }
                    return false
                }, "second create must complete after sids were released; got \(String(describing: second.value))")
            }
        }
    }

    static func syntheticCallerKey() throws -> (armor: String, subkeyFp: String) {
        func be32(_ v: UInt32) -> [UInt8] {
            [UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
        }
        func keyBody(creation: UInt32, material: UInt8, algorithm: UInt8) throws -> [UInt8] {
            let pub = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(repeating: material, count: 32)).publicKey
            var body: [UInt8] = [4] + be32(creation)
            if algorithm == 18 {
                body += [18, 10, 0x2B, 0x06, 0x01, 0x04, 0x01, 0x97, 0x55, 0x01, 0x05, 0x01, 0x01, 0x07, 0x40]
                body += Array(pub.rawRepresentation) + [0x03, 0x01, 0x08, 0x07]
                return body
            }
            body += [algorithm, 9, 0x2B, 0x06, 0x01, 0x04, 0x01, 0xDA, 0x47, 0x0F, 0x01, 0x01, 0x07, 0x40]
            body += Array(pub.rawRepresentation)
            return body
        }
        func packet(_ tag: UInt8, _ body: [UInt8]) -> [UInt8] {
            [0x80 | (tag << 2), UInt8(body.count)] + body
        }
        func mpi(_ value: [UInt8]) -> [UInt8] {
            let trimmed = Array(value.drop(while: { $0 == 0 }))
            guard let first = trimmed.first else { return [0, 0] }
            let bits = (trimmed.count - 1) * 8 + (8 - first.leadingZeroBitCount)
            return [UInt8(bits >> 8), UInt8(bits & 0xFF)] + trimmed
        }
        let primary = try keyBody(creation: 1_700_000_000, material: 3, algorithm: 22)
        let subkey = try keyBody(creation: 1_700_000_000, material: 9, algorithm: 18)
        let selfHashed: [UInt8] = [2, 27, 0x03]
        let selfSig = [4, 0x18, 22, 8, 0, UInt8(selfHashed.count)] + selfHashed + [0, 0, 0, 0]
        let bindHashed: [UInt8] = [2, 27, 0x0C]
        let bindHeader: [UInt8] = [4, 0x18, 22, 8, 0, UInt8(bindHashed.count)] + bindHashed
        var bindInput: [UInt8] = [0x99, UInt8(primary.count >> 8), UInt8(primary.count & 0xFF)] + primary
        bindInput += [0x99, UInt8(subkey.count >> 8), UInt8(subkey.count & 0xFF)] + subkey
        bindInput += bindHeader + [4, 0xFF] + be32(UInt32(bindHeader.count))
        let digest = Data(SHA256.hash(data: Data(bindInput)))
        let signer = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(repeating: 3, count: 32))
        let rawSig = try signer.signature(for: digest)
        let bindSig = bindHeader + [0, 0] + Array(digest.prefix(2)) + mpi(Array(rawSig.prefix(32))) + mpi(Array(rawSig.suffix(32)))
        var packets = packet(6, primary) + packet(13, Array("alice".utf8)) + packet(2, selfSig)
        packets += packet(14, subkey) + packet(2, bindSig)
        let armor = "-----BEGIN PGP PUBLIC KEY BLOCK-----\n\n" + Data(packets).base64EncodedString() + "\n=AAAA\n-----END PGP PUBLIC KEY BLOCK-----\n"
        let subInput = Data([0x99, UInt8(subkey.count >> 8), UInt8(subkey.count & 0xFF)] + subkey)
        let fp = Insecure.SHA1.hash(data: subInput).map { String(format: "%02x", $0) }.joined()
        return (armor, fp)
    }

    static func mockChainTransport(keyID: String, armor: String, routeArmor: String) -> (URL, Data) -> Result<Data, Error> {
        func word(_ n: Int) -> [UInt8] {
            [UInt8](repeating: 0, count: 24) + withUnsafeBytes(of: UInt64(n).bigEndian) { Array($0) }
        }
        func encStr(_ s: String) -> [UInt8] {
            let d = Array(s.utf8)
            return word(d.count) + d + [UInt8](repeating: 0, count: (32 - d.count % 32) % 32)
        }
        func hex(_ b: [UInt8]) -> String { "0x" + b.map { String(format: "%02x", $0) }.joined() }
        func ok(_ id: Any?, _ result: Any) -> Result<Data, Error> {
            do {
                return .success(try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id ?? 1, "result": result]))
            } catch {
                return .failure(error)
            }
        }
        let s1 = encStr(keyID), s2 = encStr(armor), s3 = encStr("")
        let keysBytes = word(128) + word(128 + s1.count) + word(128 + s1.count + s2.count) + word(1) + s1 + s2 + s3
        let t0 = encStr(""), t1 = encStr(""), t2 = encStr("0000000000000000")
        let t3 = encStr(Data(routeArmor.utf8).base64EncodedString())
        let head = 5 * 32
        let routeBytes = word(head) + word(head + t0.count) + word(head + t0.count + t1.count) + word(head + t0.count + t1.count + t2.count) + word(1) + t0 + t1 + t2 + t3
        return { _, body in
            guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let method = obj["method"] as? String else { return .failure(AddressPGPChain.ReadError.malformed) }
            switch method {
            case "eth_chainId": return ok(obj["id"], "0x36ca6")
            case "eth_blockNumber": return ok(obj["id"], "0x1f4")
            case "eth_call":
                let params = obj["params"] as? [Any] ?? []
                let data = ((params.first as? [String: Any])?["data"] as? String) ?? ""
                if data.hasPrefix(hex(AddressPGPChain.selector("_pgpKeys(address)"))) { return ok(obj["id"], hex(keysBytes)) }
                if data == hex(AddressPGPChain.selector("getEncryptedPrivateKey()")) { return ok(obj["id"], hex(word(32) + encStr(""))) }
                if data.hasPrefix(hex(AddressPGPChain.selector("searchKey(address)"))) { return ok(obj["id"], hex(routeBytes)) }
                return .failure(AddressPGPChain.ReadError.rpc("unexpected call"))
            default: return .failure(AddressPGPChain.ReadError.rpc("unexpected method"))
            }
        }
    }

    // MARK: - Relay handle kept for the call (only the entry changes).

    private func calleeListenIds() async throws -> (ev: String, eV: String) {
        let (_, accept) = try fixture()
        let evSid = try #require((accept["ev"] as? [String: Any])?["sid"] as? String)
        let eVSid = try #require((accept["eV"] as? [String: Any])?["sid"] as? String)
        try await prepareSids([evSid, eVSid], role: "callee")
        return (evSid, eVSid)
    }

    private func calleeSessionAndIds() async throws -> (session: VoiceV4RuntimeSession, ids: (ev: String, eV: String)) {
        let rtSession = try session(.callee)
        let ids = try await calleeListenIds()
        return (rtSession, ids)
    }

    /// Closes the newest ev listen (one failed entry) and waits for the reopened listen to appear.
    private func failEvEntry(_ link: LinkBox, sid: String) async -> Bool {
        let before = link.listens.filter { $0.sid == sid }.count
        link.listens.last { $0.sid == sid }?.onClose()
        // 20s: under ≤2 parallel workers the reopen can be delayed by exclusive FixtureGuardian waits.
        return await waitUntil(seconds: 20) { link.listens.filter { $0.sid == sid }.count == before + 1 }
    }

    // A reopen keeps the handle and never asks routes again.
    @Test func reopenDoesNotLookUpRoutes() async throws {
        let (rtSession, ids) = try await calleeSessionAndIds()
        let link = LinkBox()
        link.routes = [relay("RELAY-A"), relay("RELAY-B")]
        let transport = VoiceV4RelayTransport(session: rtSession, deadlineMs: deadlineMs(),
            io: linkIO(link)) { _ in }
        transport.start()
        #expect(await waitUntil(seconds: 10) { link.listens.count == 2 })
        let base = link.routeCalls
        #expect(await failEvEntry(link, sid: ids.ev))
        #expect(link.routeCalls == base, "a reopen must use the kept handle; routes must not be queried again")
        #expect(link.listens.last { $0.sid == ids.ev }?.relay == "RELAY-A")
        transport.stop()
    }

    private final class Tally {
        var n = 0
    }

    /// Callee with a verified table: `routes` lists only the own hot relays, `verified` lists every eligible relay.
    private func linkWithTables(routes: [BeamioVoiceV3.Relay], verified: [BeamioVoiceV3.Relay])
        -> (LinkBox, VoiceV4RelayTransport.IO) {
        let link = LinkBox()
        link.routes = routes
        link.verified = verified
        var io = linkIO(link)
        io.verifiedTable = { reply in
            link.verifiedCalls += 1
            reply(link.verified)
        }
        return (link, io)
    }

    private func linkWithVerifiedTable(routes: [String], verified: [String]) -> (LinkBox, VoiceV4RelayTransport.IO) {
        linkWithTables(routes: routes.map { relay($0) }, verified: verified.map { relay($0) })
    }

    /// The own relays of the accept (ev, eV) as the roster names them, and a peer relay that only the verified table has.
    private func acceptRelays(_ accept: [String: Any]) throws
        -> (ev: BeamioVoiceV3.Relay, eV: BeamioVoiceV3.Relay, peer: BeamioVoiceV3.Relay) {
        let evArmor = try #require((accept["ev"] as? [String: Any])?["relayArmor"] as? String)
        let eVArmor = try #require((accept["eV"] as? [String: Any])?["relayArmor"] as? String)
        let evKey = try #require(VoiceV4RelayKeyIds.keyID(for: evArmor))
        let eVKey = try #require(VoiceV4RelayKeyIds.keyID(for: eVArmor))
        return (BeamioVoiceV3.Relay(domain: evKey, ip: "203.0.113.13", armor: evArmor),
                BeamioVoiceV3.Relay(domain: eVKey, ip: "203.0.113.14", armor: eVArmor),
                BeamioVoiceV3.Relay(domain: "47C7AB79A4DF51CA", ip: "203.0.113.15", armor: "peer-armor"))
    }

    // RED before the fix: the peer's relay (named by its ready) is looked up in routes only. A relay that is in the
    // verified table but not in routes must be adopted: ready goes to it and no setup failure is raised.
    @Test func peerRelayIsFoundInTheVerifiedTable() async throws {
        try await VoiceV4FixtureGuardian.withInstalledAsync {
            let (offer, accept) = try fixture()
            let rtSession = try session(.callee)
            let evSid = try #require((accept["ev"] as? [String: Any])?["sid"] as? String)
            let eVSid = try #require((accept["eV"] as? [String: Any])?["sid"] as? String)
            try await prepareSids([evSid, eVSid], role: "callee")
            let own = try acceptRelays(accept)
            let (link, io) = linkWithTables(routes: [own.ev, own.eV], verified: [own.ev, own.eV, own.peer])
            let events = EventBox()
            let transport = VoiceV4RelayTransport(session: rtSession, deadlineMs: deadlineMs(), io: io,
                                                  listenPick: ["ev": own.ev.domain, "eV": own.eV.domain],
                                                  sdk: FakeRelaySDK()) { events.append($0) }
            transport.start()
            #expect(await waitUntil(seconds: 10) { link.listens.count == 2 })
            let evListen = link.listens.first { $0.sid == evSid }
            evListen?.onMessage(["ok": true, "type": "voice_ready", "listen": 3, "v": 2, "sessionId": evSid])
            link.listens.first { $0.sid == eVSid }?.onMessage(["ok": true, "type": "voice_ready", "listen": 3, "v": 2, "sessionId": eVSid])
            let base = link.posts
            let ready = try readyEvent("ev", offer: offer, accept: accept, voiceRelay: own.peer.domain,
                                       videoRelay: own.peer.domain, nowMs: realNowMs())
            evListen?.onMessage(ready)
            #expect(await waitUntil(seconds: 10) { link.posts > base }, "the peer relay is in the verified table: ready must be sent")
            #expect(!events.hasSetupFailed, "a relay found in the verified table must not fail the setup")
            transport.stop()
        }
    }

    // RED before the fix: an own listen pick absent from routes is looked up in routes only, so the listen never opens
    // on it. With the pick in the verified table, the listen must open on that relay and not reopen.
    @Test func listenPickIsFoundInTheVerifiedTable() async throws {
        try await VoiceV4FixtureGuardian.withInstalledAsync {
            let (rtSession, _) = try await calleeSessionAndIds()
            let (_, accept) = try fixture()
            let own = try acceptRelays(accept)
            let (link, io) = linkWithTables(routes: [own.eV], verified: [own.ev, own.eV])
            let transport = VoiceV4RelayTransport(session: rtSession, deadlineMs: deadlineMs(), io: io,
                                                  listenPick: ["ev": own.ev.domain, "eV": own.eV.domain],
                                                  sdk: FakeRelaySDK()) { _ in }
            transport.start()
            #expect(await waitUntil(seconds: 10) { link.listens.contains { $0.relay == own.ev.domain } },
                    "the picked relay is in the verified table: the ev listen must open on it")
            transport.stop()
        }
    }

    // Control: a peer relay that is in neither routes nor the verified table is refreshed once, then fails the setup.
    @Test func peerRelayAbsentEverywhereStillFails() async throws {
        let (offer, accept) = try fixture()
        let rtSession = try session(.callee)
        let evSid = try #require((accept["ev"] as? [String: Any])?["sid"] as? String)
        let eVSid = try #require((accept["eV"] as? [String: Any])?["sid"] as? String)
        try await prepareSids([evSid, eVSid], role: "callee")
        let (link, io) = linkWithVerifiedTable(routes: ["TESTRELAY4"], verified: ["TESTRELAY4"])
        let events = EventBox()
        let transport = VoiceV4RelayTransport(session: rtSession, deadlineMs: deadlineMs(), io: io,
                                              sdk: FakeRelaySDK()) { events.append($0) }
        transport.start()
        #expect(await waitUntil(seconds: 10) { link.listens.count == 2 })
        let evListen = link.listens.first { $0.sid == evSid }
        evListen?.onMessage(["ok": true, "type": "voice_ready", "listen": 3, "v": 2, "sessionId": evSid])
        let ready = try readyEvent("ev", offer: offer, accept: accept, voiceRelay: "TESTRELAY3",
                                   videoRelay: "TESTRELAY3", nowMs: realNowMs())
        evListen?.onMessage(ready)
        #expect(await waitUntil(seconds: 15) { events.hasSetupFailed }, "a relay absent from every table fails the setup")
        transport.stop()
    }

    // RED before the fix (no verified table offered): reading the verified table must return every eligible relay and
    // must not probe. The probe is injected so that any probe is counted.
    @Test func verifiedTableReadsEveryEligibleRelayWithoutProbing() async {
        let prepared = Tally()
        let probes = Tally()
        let io = VoiceV4RelayTransport.httpIO(prepare: { prepared.n += 1 },
            routingTable: { (relays: [BeamioVoiceV3.Relay(domain: "TESTRELAY3", ip: "10.0.0.3", armor: "a3"),
                                      BeamioVoiceV3.Relay(domain: "TESTRELAY4", ip: "10.0.0.4", armor: "a4")],
                             entries: []) },
            probe: { _, _ in
                probes.n += 1
                return nil
            })
        let slot = Slot<[BeamioVoiceV3.Relay]>()
        io.verifiedTable?({ slot.set($0) })
        #expect(await waitUntil(seconds: 5) { slot.value != nil })
        #expect(slot.value?.map(\.domain) == ["TESTRELAY3", "TESTRELAY4"])
        #expect(probes.n == 0, "a verified-table read must not probe")
        #expect(prepared.n == 1)
    }

    // Three entries in a row that never reach voice_ready on the same handle end the call as connection_lost.
    @Test func threeFailedEntriesEndTheCall() async throws {
        let (rtSession, ids) = try await calleeSessionAndIds()
        let link = LinkBox()
        link.routes = [relay("RELAY-A"), relay("RELAY-B")]
        let events = EventBox()
        let transport = VoiceV4RelayTransport(session: rtSession, deadlineMs: deadlineMs(),
            io: linkIO(link)) { events.append($0) }
        transport.start()
        #expect(await waitUntil(seconds: 10) { link.listens.count == 2 })
        #expect(await failEvEntry(link, sid: ids.ev))
        #expect(await failEvEntry(link, sid: ids.ev))
        link.listens.last { $0.sid == ids.ev }?.onClose()
        #expect(await waitUntil(seconds: 8) { events.hasTerminal(.connectionLost) },
            "the third failed entry on one handle must end the call with connection_lost")
        transport.stop()
    }

    // No usable handle at the first listen ends the call.
    @Test func noHandleEndsTheCall() async throws {
        let (rtSession, _) = try await calleeSessionAndIds()
        let link = LinkBox()
        link.routes = []
        let events = EventBox()
        let transport = VoiceV4RelayTransport(session: rtSession, deadlineMs: deadlineMs(),
            io: linkIO(link)) { events.append($0) }
        transport.start()
        #expect(await waitUntil(seconds: 10) { events.hasTerminal(.connectionLost) },
            "without a usable relay handle the call must end with connection_lost")
        transport.stop()
    }

    // Negative control: a ready listen that then carries no frames does not end the call.
    @Test func silentReadyListenDoesNotEnd() async throws {
        let (rtSession, ids) = try await calleeSessionAndIds()
        let link = LinkBox()
        link.routes = [relay("RELAY-A"), relay("RELAY-B")]
        let events = EventBox()
        let transport = VoiceV4RelayTransport(session: rtSession, deadlineMs: deadlineMs(),
            io: linkIO(link)) { events.append($0) }
        transport.start()
        #expect(await waitUntil(seconds: 10) { link.listens.count == 2 })
        for sid in [ids.ev, ids.eV] {
            link.listens.first { $0.sid == sid }?.onMessage(["ok": true, "type": "voice_ready", "listen": 3, "v": 2, "sessionId": sid])
        }
        try? await Task.sleep(for: .seconds(6))
        #expect(!events.hasTerminal(.connectionLost), "silence alone on a ready listen must not end the call")
        transport.stop()
    }

    // Negative control: a voice_ready resets the consecutive-failure count (two failures, a ready, two failures: no end).
    @Test func voiceReadyResetsTheFailureCount() async throws {
        let (rtSession, ids) = try await calleeSessionAndIds()
        let link = LinkBox()
        link.routes = [relay("RELAY-A"), relay("RELAY-B")]
        let events = EventBox()
        let transport = VoiceV4RelayTransport(session: rtSession, deadlineMs: deadlineMs(),
            io: linkIO(link)) { events.append($0) }
        transport.start()
        #expect(await waitUntil(seconds: 10) { link.listens.count == 2 })
        #expect(await failEvEntry(link, sid: ids.ev))
        #expect(await failEvEntry(link, sid: ids.ev))
        link.listens.last { $0.sid == ids.ev }?.onMessage(["ok": true, "type": "voice_ready", "listen": 3, "v": 2, "sessionId": ids.ev])
        try? await Task.sleep(for: .milliseconds(300))
        #expect(await failEvEntry(link, sid: ids.ev))
        #expect(await failEvEntry(link, sid: ids.ev))
        #expect(!events.hasTerminal(.connectionLost), "a voice_ready must restart the count of failed entries")
        transport.stop()
    }

    // MARK: - Handle-loss voice_end sent once, unlisten before reopen, the four-condition rule

    private final class SendCounter {
        var sends: [(callId: String, sessionId: String)] = []
        var times: [(createdAt: Int, expiresAt: Int)] = []
    }

    // Before active the page owns the handle-loss F7 send; host sends nothing.
    @Test func lostHandleBeforeActiveSendsNoVoiceEnd() async throws {
        let (rtSession, ids) = try await calleeSessionAndIds()
        let link = LinkBox()
        link.routes = [relay("RELAY-A"), relay("RELAY-B")]
        let counter = SendCounter()
        var io = linkIO(link)
        io.sendPeerEnd = { callId, sessionId, _, _ in counter.sends.append((callId, sessionId)) }
        let events = EventBox()
        let transport = VoiceV4RelayTransport(session: rtSession, deadlineMs: deadlineMs(),
            io: io) { events.append($0) }
        transport.start()
        #expect(await waitUntil(seconds: 10) { link.listens.count == 2 })
        #expect(await failEvEntry(link, sid: ids.ev))
        #expect(await failEvEntry(link, sid: ids.ev))
        link.listens.last { $0.sid == ids.ev }?.onClose()
        #expect(await waitUntil(seconds: 8) { events.hasTerminal(.connectionLost) })
        #expect(counter.sends.isEmpty, "before active the host does not send handle-loss F7")
        #expect(!VoiceV4RelayTransport.hostSendsHandleLostEnd(announcedActive: false))
        transport.stop()
    }

    private func driveCalleeActive(
        link: LinkBox,
        events: EventBox,
        ids: (ev: String, eV: String),
        offer: [String: Any],
        accept: [String: Any]
    ) async throws -> Bool {
        let ev = try #require(accept["ev"] as? [String: Any])
        let eV = try #require(accept["eV"] as? [String: Any])
        let cv = try #require(offer["cv"] as? [String: Any])
        let cV = try #require(offer["cV"] as? [String: Any])
        let evKey = try #require(VoiceV4FixtureGuardian.keyID(for: ev["relayArmor"] as! String))
        let eVKey = try #require(VoiceV4FixtureGuardian.keyID(for: eV["relayArmor"] as! String))
        let cvKey = try #require(VoiceV4FixtureGuardian.keyID(for: cv["relayArmor"] as! String))
        let cVKey = try #require(VoiceV4FixtureGuardian.keyID(for: cV["relayArmor"] as! String))
        for sid in [ids.ev, ids.eV] {
            link.listens.first { $0.sid == sid }?.onMessage(["ok": true, "type": "voice_ready", "listen": 3, "v": 2, "sessionId": sid])
        }
        for name in ["ev", "eV"] {
            let frame = try readyEvent(name, offer: offer, accept: accept, voiceRelay: cvKey,
                                       videoRelay: cVKey, nowMs: realNowMs())
            link.listens.first { $0.sid == (name == "ev" ? ids.ev : ids.eV) }?.onMessage(frame)
        }
        let ok = await waitUntil(seconds: 8) { events.hasActive }
        #expect(evKey != cvKey && eVKey != cVKey)
        return ok
    }

    @Test func mediaFramesUseEntryPoolWhileControlPostsKeepTheirPath() async throws {
        try await VoiceV4FixtureGuardian.withInstalledAsync {
            let (offer, accept) = try fixture()
            let calleeEoa = try #require(accept["from"] as? String)
            let evArmor = try #require((accept["ev"] as? [String: Any])?["relayArmor"] as? String)
            try await withRealCalleeG2(calleeEoa: calleeEoa, armor: evArmor, reqId: 9012) {
                let rtSession = try #require(VoiceV4RuntimeSession(role: .callee, offer: offer, accept: accept,
                    eoa: calleeEoa, generation: String(repeating: "b", count: 32), nowMs: Self.nowMs,
                    verification: VoiceV4FixtureGuardian.verification))
                let ids = try await calleeListenIds()
                let table = try fixtureCalleeTable(offer, accept)
                let link = LinkBox()
                link.routes = table.routes
                link.mediaEntries = table.routes + [relay("ENTRY-1"),
                    BeamioVoiceV3.Relay(domain: "ENTRY-2", ip: "203.0.113.22", armor: "armor-ENTRY-2"),
                    BeamioVoiceV3.Relay(domain: "ENTRY-3", ip: "203.0.113.23", armor: "armor-ENTRY-3")]
                let events = EventBox()
                let transport = VoiceV4RelayTransport(session: rtSession, deadlineMs: realNowMs() + 120_000,
                    io: linkIO(link), listenPick: table.listenPick) { events.append($0) }
                transport.start()
                #expect(await waitUntil(seconds: 10) { link.listens.count == 2 })
                #expect(try await driveCalleeActive(link: link, events: events, ids: ids, offer: offer, accept: accept))
                #expect(link.capturedMediaEntries.isEmpty, "ready controls must keep the control POST path")
                #expect(events.nonAudioSequenceCount == 1, "only the admitted audio-channel ready marks a non-audio slot")
                let controlPostCount = link.posts
                transport.sendMedia(Data([1, 2, 3]), kind: 0)
                #expect(await waitUntil(seconds: 3) { !link.capturedMediaEntries.isEmpty })
                #expect(link.posts == controlPostCount, "media frames must not use the control POST path")
                #expect(link.capturedMediaEntries.allSatisfy { ["ENTRY-1", "ENTRY-2", "ENTRY-3"].contains($0) },
                        "mailbox and this call's relay handles must be excluded from entry selection")
                let mediaPostCount = link.capturedMediaEntries.count
                transport.stop(notifyPeer: true)
                #expect(await waitUntil(seconds: 3) { link.posts == controlPostCount + 1 })
                #expect(link.capturedMediaEntries.count == mediaPostCount,
                        "voice_end must keep using the control POST path")
            }
        }
    }

    @Test func mediaExcludedKeysRunsOffMainThreadAndReflectsDynamicUpdates() async throws {
        try await VoiceV4FixtureGuardian.withInstalledAsync {
            let (offer, accept) = try fixture()
            let calleeEoa = try #require(accept["from"] as? String)
            let evArmor = try #require((accept["ev"] as? [String: Any])?["relayArmor"] as? String)
            try await withRealCalleeG2(calleeEoa: calleeEoa, armor: evArmor, reqId: 9031) {
                let rtSession = try #require(VoiceV4RuntimeSession(role: .callee, offer: offer, accept: accept,
                    eoa: calleeEoa, generation: String(repeating: "c", count: 32), nowMs: Self.nowMs,
                    verification: VoiceV4FixtureGuardian.verification))
                let ids = try await calleeListenIds()
                let table = try fixtureCalleeTable(offer, accept)
                let link = LinkBox()
                link.routes = table.routes
                link.mediaEntries = table.routes + [relay("ENTRY-DYNAMIC-1"), relay("ENTRY-DYNAMIC-2"),
                    BeamioVoiceV3.Relay(domain: "ENTRY-DYNAMIC-3", ip: "203.0.113.93", armor: "armor-DYNAMIC-3")]
                let events = EventBox()
                let transport = VoiceV4RelayTransport(session: rtSession, deadlineMs: realNowMs() + 120_000,
                    io: linkIO(link), listenPick: table.listenPick) { events.append($0) }
                transport.start()
                #expect(await waitUntil(seconds: 10) { link.listens.count == 2 })
                #expect(try await driveCalleeActive(link: link, events: events, ids: ids, offer: offer, accept: accept))

                transport.sendMedia(Data([1, 2, 3]), kind: 0)
                #expect(await waitUntil(seconds: 3) { link.capturedMediaEntries.count == 1 })
                let excludedDomain = try #require(link.capturedMediaEntries.first)
                link.excludeMediaEntry(excludedDomain)
                transport.sendMedia(Data([4, 5, 6]), kind: 0)
                #expect(await waitUntil(seconds: 3) { link.capturedMediaEntries.count == 2 })

                #expect(link.mediaExclusionMainThreadFlags.allSatisfy { !$0 })
                #expect(!link.capturedMediaEntries.dropFirst().contains(excludedDomain))
                #expect(link.capturedMediaExclusions.dropFirst().contains { $0.contains(excludedDomain) })
                transport.stop()
            }
        }
    }

    @Test func mediaEncryptionFailureDoesNotPostOrCoolHealthyEntries() async throws {
        try await VoiceV4FixtureGuardian.withInstalledAsync {
            let (offer, accept) = try fixture()
            let calleeEoa = try #require(accept["from"] as? String)
            let evArmor = try #require((accept["ev"] as? [String: Any])?["relayArmor"] as? String)
            try await withRealCalleeG2(calleeEoa: calleeEoa, armor: evArmor, reqId: 9032) {
                let rtSession = try #require(VoiceV4RuntimeSession(role: .callee, offer: offer, accept: accept,
                    eoa: calleeEoa, generation: String(repeating: "d", count: 32), nowMs: Self.nowMs,
                    verification: VoiceV4FixtureGuardian.verification))
                let ids = try await calleeListenIds()
                let table = try fixtureCalleeTable(offer, accept)
                let link = LinkBox()
                link.routes = table.routes
                link.mediaEntries = table.routes + [relay("ENTRY-HEALTHY-1"),
                    BeamioVoiceV3.Relay(domain: "ENTRY-HEALTHY-2", ip: "203.0.113.92", armor: "armor-HEALTHY-2"),
                    BeamioVoiceV3.Relay(domain: "ENTRY-HEALTHY-3", ip: "203.0.113.91", armor: "armor-HEALTHY-3")]
                link.setMediaPrepareActions([.fail, .succeed, .hold])
                let events = EventBox()
                let transport = VoiceV4RelayTransport(session: rtSession, deadlineMs: realNowMs() + 120_000,
                    io: linkIO(link), listenPick: table.listenPick) { events.append($0) }
                transport.start()
                #expect(await waitUntil(seconds: 10) { link.listens.count == 2 })
                #expect(try await driveCalleeActive(link: link, events: events, ids: ids, offer: offer, accept: accept))

                transport.sendMedia(Data([1, 2, 3]), kind: 0)
                #expect(await waitUntil(seconds: 3) { link.preparationsCompleted == 1 })
                #expect(link.capturedMediaEntries.isEmpty)

                transport.sendMedia(Data([4, 5, 6]), kind: 0)
                #expect(await waitUntil(seconds: 3) { link.capturedMediaEntries.count == 1 })
                #expect(link.capturedMediaEntries.count == 1, "the immediately following frame must use a healthy entry")

                transport.sendMedia(Data([7, 8, 9]), kind: 0)
                #expect(await waitUntil(seconds: 3) { link.preparationsStarted == 3 })
                transport.stop()
                link.finishHeldPreparation(with: "closed-frame")
                #expect(link.preparationsCompleted == 3)
                #expect(link.capturedMediaEntries.count == 1, "closing during preparation must prevent POST")
            }
        }
    }

    /// Media preparations that stay open until released, so their frames stay in flight.
    private final class HeldPreparations: @unchecked Sendable {
        private let lock = NSLock()
        private var waiting: [(String?) -> Void] = []
        private var total = 0
        var count: Int { lock.lock(); defer { lock.unlock() }; return total }
        func hold(_ done: @escaping (String?) -> Void) { lock.lock(); waiting.append(done); total += 1; lock.unlock() }
        func releaseAll() { lock.lock(); let all = waiting; waiting = []; lock.unlock(); all.forEach { $0(nil) } }
    }

    /// H44: two audio frames in flight fill the default control limit; the camera switch still leaves.
    @Test func videoSwitchLeavesWhileAudioFramesAreInFlight() async throws {
        try await VoiceV4FixtureGuardian.withInstalledAsync {
            let (offer, accept) = try fixture()
            let calleeEoa = try #require(accept["from"] as? String)
            let evArmor = try #require((accept["ev"] as? [String: Any])?["relayArmor"] as? String)
            try await withRealCalleeG2(calleeEoa: calleeEoa, armor: evArmor, reqId: 9044) {
                let rtSession = try #require(VoiceV4RuntimeSession(role: .callee, offer: offer, accept: accept,
                    eoa: calleeEoa, generation: String(repeating: "e", count: 32), nowMs: Self.nowMs,
                    verification: VoiceV4FixtureGuardian.verification))
                let ids = try await calleeListenIds()
                let table = try fixtureCalleeTable(offer, accept)
                let link = LinkBox()
                link.routes = table.routes
                link.mediaEntries = table.routes + [relay("ENTRY-1")]
                let held = HeldPreparations()
                var io = linkIO(link)
                io.prepareMedia = { _, _, done in held.hold(done) }
                let events = EventBox()
                let transport = VoiceV4RelayTransport(session: rtSession, deadlineMs: realNowMs() + 120_000,
                    io: io, listenPick: table.listenPick) { events.append($0) }
                transport.start()
                defer { held.releaseAll(); transport.stop() }
                #expect(await waitUntil(seconds: 10) { link.listens.count == 2 })
                #expect(try await driveCalleeActive(link: link, events: events, ids: ids, offer: offer, accept: accept))

                transport.sendMedia(Data([1]), kind: 0)
                transport.sendMedia(Data([2]), kind: 0)
                #expect(await waitUntil(seconds: 3) { held.count == 2 })
                transport.sendMedia(Data([3]), kind: 2)
                #expect(await waitUntil(seconds: 1) { held.count > 2 } == false)
                transport.sendVideoSwitch(Data([4]))
                #expect(await waitUntil(seconds: 3) { held.count == 3 })
            }
        }
    }

    /// H45 (第七十一款 ①): capability announces and keyframe requests keep their own in-flight limit of 8 while two audio
    /// frames are in flight. Once the limit is full, further control text is dropped; audio is not changed by this.
    @Test func controlFramesLeaveWhileAudioFramesAreInFlight() async throws {
        try await VoiceV4FixtureGuardian.withInstalledAsync {
            let (offer, accept) = try fixture()
            let calleeEoa = try #require(accept["from"] as? String)
            let evArmor = try #require((accept["ev"] as? [String: Any])?["relayArmor"] as? String)
            try await withRealCalleeG2(calleeEoa: calleeEoa, armor: evArmor, reqId: 9046) {
                let rtSession = try #require(VoiceV4RuntimeSession(role: .callee, offer: offer, accept: accept,
                    eoa: calleeEoa, generation: String(repeating: "f", count: 32), nowMs: Self.nowMs,
                    verification: VoiceV4FixtureGuardian.verification))
                let ids = try await calleeListenIds()
                let table = try fixtureCalleeTable(offer, accept)
                let link = LinkBox()
                link.routes = table.routes
                link.mediaEntries = table.routes + [relay("ENTRY-1")]
                let held = HeldPreparations()
                var io = linkIO(link)
                io.prepareMedia = { _, _, done in held.hold(done) }
                let events = EventBox()
                let transport = VoiceV4RelayTransport(session: rtSession, deadlineMs: realNowMs() + 120_000,
                    io: io, listenPick: table.listenPick) { events.append($0) }
                transport.start()
                defer { held.releaseAll(); transport.stop() }
                #expect(await waitUntil(seconds: 10) { link.listens.count == 2 })
                #expect(try await driveCalleeActive(link: link, events: events, ids: ids, offer: offer, accept: accept))

                transport.sendMedia(Data([1]), kind: 0)
                transport.sendMedia(Data([2]), kind: 0)
                #expect(await waitUntil(seconds: 3) { held.count == 2 })
                transport.sendControl(Data([3]))
                #expect(await waitUntil(seconds: 3) { held.count == 3 })
                for byte in 4...8 { transport.sendControl(Data([UInt8(byte)])) }
                #expect(await waitUntil(seconds: 3) { held.count == 8 })
                transport.sendControl(Data([9]))
                #expect(await waitUntil(seconds: 1) { held.count > 8 } == false)
            }
        }
    }

    /// H45 (第七十一款 ①): audio keeps its own default limit of 8 in flight; the ninth audio frame is not sent.
    @Test func audioKeepsItsInFlightLimitOfEight() async throws {
        try await VoiceV4FixtureGuardian.withInstalledAsync {
            let (offer, accept) = try fixture()
            let calleeEoa = try #require(accept["from"] as? String)
            let evArmor = try #require((accept["ev"] as? [String: Any])?["relayArmor"] as? String)
            try await withRealCalleeG2(calleeEoa: calleeEoa, armor: evArmor, reqId: 9047) {
                let rtSession = try #require(VoiceV4RuntimeSession(role: .callee, offer: offer, accept: accept,
                    eoa: calleeEoa, generation: String(repeating: "d", count: 32), nowMs: Self.nowMs,
                    verification: VoiceV4FixtureGuardian.verification))
                let ids = try await calleeListenIds()
                let table = try fixtureCalleeTable(offer, accept)
                let link = LinkBox()
                link.routes = table.routes
                link.mediaEntries = table.routes + [relay("ENTRY-1")]
                let held = HeldPreparations()
                var io = linkIO(link)
                io.prepareMedia = { _, _, done in held.hold(done) }
                let events = EventBox()
                let transport = VoiceV4RelayTransport(session: rtSession, deadlineMs: realNowMs() + 120_000,
                    io: io, listenPick: table.listenPick) { events.append($0) }
                transport.start()
                defer { held.releaseAll(); transport.stop() }
                #expect(await waitUntil(seconds: 10) { link.listens.count == 2 })
                #expect(try await driveCalleeActive(link: link, events: events, ids: ids, offer: offer, accept: accept))

                for byte in 1...9 { transport.sendMedia(Data([UInt8(byte)]), kind: 0) }
                #expect(await waitUntil(seconds: 3) { held.count == 8 })
                #expect(await waitUntil(seconds: 1) { held.count > 8 } == false)
            }
        }
    }

    /// H45 (第七十一款 ①, degrade notice): the local audio-codec degrade notice is a `voice_media_caps_v1` control text. It
    /// must leave while two audio frames are in flight, or the peer keeps sending Opus that this side cannot hear.
    @Test func degradeNoticeLeavesWhileAudioFramesAreInFlight() async throws {
        try await VoiceV4FixtureGuardian.withInstalledAsync {
            let (offer, accept) = try fixture()
            let calleeEoa = try #require(accept["from"] as? String)
            let evArmor = try #require((accept["ev"] as? [String: Any])?["relayArmor"] as? String)
            try await withRealCalleeG2(calleeEoa: calleeEoa, armor: evArmor, reqId: 9049) {
                let rtSession = try #require(VoiceV4RuntimeSession(role: .callee, offer: offer, accept: accept,
                    eoa: calleeEoa, generation: String(repeating: "a", count: 32), nowMs: Self.nowMs,
                    verification: VoiceV4FixtureGuardian.verification))
                let ids = try await calleeListenIds()
                let table = try fixtureCalleeTable(offer, accept)
                let link = LinkBox()
                link.routes = table.routes
                link.mediaEntries = table.routes + [relay("ENTRY-1")]
                let held = HeldPreparations()
                var io = linkIO(link)
                io.prepareMedia = { _, _, done in held.hold(done) }
                let events = EventBox()
                let transport = VoiceV4RelayTransport(session: rtSession, deadlineMs: realNowMs() + 120_000,
                    io: io, listenPick: table.listenPick) { events.append($0) }
                transport.start()
                defer { held.releaseAll(); transport.stop() }
                #expect(await waitUntil(seconds: 10) { link.listens.count == 2 })
                #expect(try await driveCalleeActive(link: link, events: events, ids: ids, offer: offer, accept: accept))

                transport.sendMedia(Data([1]), kind: 0)
                transport.sendMedia(Data([2]), kind: 0)
                #expect(await waitUntil(seconds: 3) { held.count == 2 })
                let degrade = Data(#"{"type":"voice_media_caps_v1","codec":"bpcm","reason":"opus_failed"}"#.utf8)
                transport.sendControl(degrade)
                #expect(await waitUntil(seconds: 3) { held.count == 3 })
            }
        }
    }

    /// H45 (captured audio): a caller already on main seals and dispatches captured audio in its own turn, not through a
    /// second main-queue hop. The main thread is blocked below; `prepareMedia` runs off main, so it is reached only if the
    /// frame was dispatched synchronously.
    @MainActor
    @Test func capturedAudioIsSealedInItsOwnMainTurn() async throws {
        try await VoiceV4FixtureGuardian.withInstalledAsync {
            let (offer, accept) = try fixture()
            let calleeEoa = try #require(accept["from"] as? String)
            let evArmor = try #require((accept["ev"] as? [String: Any])?["relayArmor"] as? String)
            try await withRealCalleeG2(calleeEoa: calleeEoa, armor: evArmor, reqId: 9048) {
                let rtSession = try #require(VoiceV4RuntimeSession(role: .callee, offer: offer, accept: accept,
                    eoa: calleeEoa, generation: String(repeating: "c", count: 32), nowMs: Self.nowMs,
                    verification: VoiceV4FixtureGuardian.verification))
                let ids = try await calleeListenIds()
                let table = try fixtureCalleeTable(offer, accept)
                let link = LinkBox()
                link.routes = table.routes
                link.mediaEntries = table.routes + [relay("ENTRY-1")]
                let held = HeldPreparations()
                let prepared = DispatchSemaphore(value: 0)
                var io = linkIO(link)
                io.prepareMedia = { _, _, done in
                    prepared.signal()
                    held.hold(done)
                }
                let events = EventBox()
                let transport = VoiceV4RelayTransport(session: rtSession, deadlineMs: realNowMs() + 120_000,
                    io: io, listenPick: table.listenPick) { events.append($0) }
                transport.start()
                defer { held.releaseAll(); transport.stop() }
                #expect(await waitUntil(seconds: 10) { link.listens.count == 2 })
                #expect(try await driveCalleeActive(link: link, events: events, ids: ids, offer: offer, accept: accept))

                transport.sendCapturedAudio(Data([7]))
                #expect(prepared.wait(timeout: .now() + 2) == .success)
            }
        }
    }

    private func fixtureCalleeTable(_ offer: [String: Any], _ accept: [String: Any]) throws -> (routes: [BeamioVoiceV3.Relay], listenPick: [String: String]) {
        let cv = try #require(offer["cv"] as? [String: Any])
        let cV = try #require(offer["cV"] as? [String: Any])
        let ev = try #require(accept["ev"] as? [String: Any])
        let eV = try #require(accept["eV"] as? [String: Any])
        let cvKey = try #require(VoiceV4FixtureGuardian.keyID(for: cv["relayArmor"] as! String))
        let cVKey = try #require(VoiceV4FixtureGuardian.keyID(for: cV["relayArmor"] as! String))
        let evKey = try #require(VoiceV4FixtureGuardian.keyID(for: ev["relayArmor"] as! String))
        let eVKey = try #require(VoiceV4FixtureGuardian.keyID(for: eV["relayArmor"] as! String))
        return (
            [
                BeamioVoiceV3.Relay(domain: evKey, ip: "203.0.113.13", armor: try #require(ev["relayArmor"] as? String)),
                BeamioVoiceV3.Relay(domain: eVKey, ip: "203.0.113.14", armor: try #require(eV["relayArmor"] as? String)),
                BeamioVoiceV3.Relay(domain: cvKey, ip: "203.0.113.11", armor: try #require(cv["relayArmor"] as? String)),
                BeamioVoiceV3.Relay(domain: cVKey, ip: "203.0.113.12", armor: try #require(cV["relayArmor"] as? String)),
            ],
            ["ev": evKey, "eV": eVKey]
        )
    }

    // After active the host sends exactly one voice_end through the injected seam, then ends with connection_lost.
    @Test func lostHandleSendsOneVoiceEndAndEndsWithConnectionLost() async throws {
        try await VoiceV4FixtureGuardian.withInstalledAsync {
            let (offer, accept) = try fixture()
            let calleeEoa = try #require(accept["from"] as? String)
            let evArmor = try #require((accept["ev"] as? [String: Any])?["relayArmor"] as? String)
            try await withRealCalleeG2(calleeEoa: calleeEoa, armor: evArmor, reqId: 9002) {
                let rtSession = try #require(VoiceV4RuntimeSession(role: .callee, offer: offer, accept: accept,
                    eoa: calleeEoa, generation: String(repeating: "a", count: 32), nowMs: Self.nowMs,
                    verification: VoiceV4FixtureGuardian.verification))
                let ids = try await calleeListenIds()
                let table = try fixtureCalleeTable(offer, accept)
                let link = LinkBox()
                link.routes = table.routes
                let counter = SendCounter()
                var io = linkIO(link)
                io.sendPeerEnd = { callId, sessionId, _, _ in counter.sends.append((callId, sessionId)) }
                let events = EventBox()
                let transport = VoiceV4RelayTransport(session: rtSession, deadlineMs: realNowMs() + 120_000,
                    io: io, listenPick: table.listenPick) { events.append($0) }
                transport.start()
                #expect(await waitUntil(seconds: 10) { link.listens.count == 2 })
                let active = try await driveCalleeActive(link: link, events: events, ids: ids, offer: offer, accept: accept)
                #expect(active)
                #expect(VoiceV4RelayTransport.hostSendsHandleLostEnd(announcedActive: true))
                #expect(await failEvEntry(link, sid: ids.ev))
                #expect(await failEvEntry(link, sid: ids.ev))
                link.listens.last { $0.sid == ids.ev }?.onClose()
                #expect(await waitUntil(seconds: 8) { events.hasTerminal(.connectionLost) })
                #expect(counter.sends.count == 1, "the handle-loss voice_end is sent exactly once")
                #expect(counter.sends.first?.callId == offer["callId"] as? String)
                #expect(counter.sends.first?.sessionId == offer["sessionId"] as? String)
                transport.stop()
            }
        }
    }

    // H43 B1: the pre-connect cancel of a natively accepted callee leaves once before active, with or without the
    // caller's ready, and not at all from a stopped transport.
    @Test func preActiveEndLeavesOnceBeforeActive() async throws {
        let (rtSession, _) = try await calleeSessionAndIds()
        let (offer, _) = try fixture()
        let link = LinkBox()
        link.routes = [relay("RELAY-A"), relay("RELAY-B")]
        let counter = SendCounter()
        var io = linkIO(link)
        io.sendPeerEnd = { callId, sessionId, createdAtMs, expiresAtMs in
            counter.sends.append((callId, sessionId))
            counter.times.append((createdAtMs, expiresAtMs))
        }
        let transport = VoiceV4RelayTransport(session: rtSession, deadlineMs: deadlineMs(), io: io) { _ in }
        transport.sendPreActiveEnd()
        #expect(counter.sends.isEmpty, "a transport that is not running sends nothing")
        transport.start()
        #expect(await waitUntil(seconds: 10) { link.listens.count == 2 })
        transport.sendPreActiveEnd()
        transport.sendPreActiveEnd()
        #expect(counter.sends.count == 1)
        #expect(counter.sends.first?.callId == offer["callId"] as? String)
        #expect(counter.sends.first?.sessionId == offer["sessionId"] as? String)
        #expect(counter.times.first.map { $0.expiresAt - $0.createdAt } == BeamioNativeVoiceSignaling.voiceSignalLifetimeMs)
        transport.stop()
        transport.sendPreActiveEnd()
        #expect(counter.sends.count == 1)
    }

    @Test func preActiveEndIsNeverSentOnceActive() async throws {
        try await VoiceV4FixtureGuardian.withInstalledAsync {
            let (offer, accept) = try fixture()
            let calleeEoa = try #require(accept["from"] as? String)
            let evArmor = try #require((accept["ev"] as? [String: Any])?["relayArmor"] as? String)
            try await withRealCalleeG2(calleeEoa: calleeEoa, armor: evArmor, reqId: 9005) {
                let rtSession = try #require(VoiceV4RuntimeSession(role: .callee, offer: offer, accept: accept,
                    eoa: calleeEoa, generation: String(repeating: "a", count: 32), nowMs: Self.nowMs,
                    verification: VoiceV4FixtureGuardian.verification))
                let ids = try await calleeListenIds()
                let table = try fixtureCalleeTable(offer, accept)
                let link = LinkBox()
                link.routes = table.routes
                let counter = SendCounter()
                var io = linkIO(link)
                io.sendPeerEnd = { callId, sessionId, _, _ in counter.sends.append((callId, sessionId)) }
                let events = EventBox()
                let transport = VoiceV4RelayTransport(session: rtSession, deadlineMs: realNowMs() + 120_000,
                    io: io, listenPick: table.listenPick) { events.append($0) }
                transport.start()
                #expect(await waitUntil(seconds: 10) { link.listens.count == 2 })
                let active = try await driveCalleeActive(link: link, events: events, ids: ids, offer: offer, accept: accept)
                #expect(active)
                transport.sendPreActiveEnd()
                #expect(counter.sends.isEmpty)
                transport.stop()
            }
        }
    }

    // The handle-loss end is stamped when the handle is lost and lives the cancel lifetime from there. It does not take
    // the offer's expiresAt: the loss comes after the offer window has closed, and the frame must still satisfy createdAt <= expiresAt.
    @Test func handleLossEndLivesTheCancelLifetimeFromTheLoss() async throws {
        try await VoiceV4FixtureGuardian.withInstalledAsync {
            let (offer, accept) = try fixture()
            let calleeEoa = try #require(accept["from"] as? String)
            let evArmor = try #require((accept["ev"] as? [String: Any])?["relayArmor"] as? String)
            try await withRealCalleeG2(calleeEoa: calleeEoa, armor: evArmor, reqId: 9003) {
                let rtSession = try #require(VoiceV4RuntimeSession(role: .callee, offer: offer, accept: accept,
                    eoa: calleeEoa, generation: String(repeating: "a", count: 32), nowMs: Self.nowMs,
                    verification: VoiceV4FixtureGuardian.verification))
                let ids = try await calleeListenIds()
                let table = try fixtureCalleeTable(offer, accept)
                let link = LinkBox()
                link.routes = table.routes
                let counter = SendCounter()
                var io = linkIO(link)
                io.sendPeerEnd = { callId, sessionId, createdAtMs, expiresAtMs in
                    counter.sends.append((callId, sessionId))
                    counter.times.append((createdAtMs, expiresAtMs))
                }
                let events = EventBox()
                let transport = VoiceV4RelayTransport(session: rtSession, deadlineMs: realNowMs() + 120_000,
                    io: io, listenPick: table.listenPick) { events.append($0) }
                transport.start()
                #expect(await waitUntil(seconds: 10) { link.listens.count == 2 })
                let active = try await driveCalleeActive(link: link, events: events, ids: ids, offer: offer, accept: accept)
                #expect(active)
                #expect(await failEvEntry(link, sid: ids.ev))
                #expect(await failEvEntry(link, sid: ids.ev))
                link.listens.last { $0.sid == ids.ev }?.onClose()
                #expect(await waitUntil(seconds: 8) { events.hasTerminal(.connectionLost) })
                transport.stop()
                let sent = try #require(counter.times.first)
                let offerCreated = Int(try #require(OfferV4Verifier.integer(offer["createdAt"])))
                let offerExpires = Int(try #require(OfferV4Verifier.integer(offer["expiresAt"])))
                #expect(sent.createdAt - offerCreated >= 20 * 60_000, "the loss comes at least 20 minutes after the offer")
                #expect(offerExpires < sent.createdAt, "the offer window has closed when the handle is lost")
                #expect(abs(Int64(sent.createdAt) - realNowMs()) < 60_000, "createdAt is stamped at the loss")
                #expect(sent.expiresAt - sent.createdAt == BeamioNativeVoiceSignaling.voiceSignalLifetimeMs)
                #expect(sent.expiresAt != offerExpires, "the frame does not carry the offer's expiresAt")
                let frame = BeamioNativeVoiceSignaling.handleLostEndSignal(
                    callId: try #require(offer["callId"] as? String), sessionId: try #require(offer["sessionId"] as? String),
                    from: try #require(accept["from"] as? String), to: try #require(offer["from"] as? String),
                    stampMs: sent.createdAt, expiresAtMs: sent.expiresAt)
                #expect(frame["createdAt"] as? Int == sent.createdAt)
                #expect(frame["expiresAt"] as? Int == sent.expiresAt)
                let created = frame["createdAt"] as? Int ?? Int.max
                let expires = frame["expiresAt"] as? Int ?? Int.min
                #expect(created <= expires)
            }
        }
    }

    // The kept handle is unlistened before its reopened listen; the reopen goes to the same relay.
    @Test func reopenSendsUnlistenToTheKeptHandleFirst() async throws {
        let (rtSession, ids) = try await calleeSessionAndIds()
        let link = LinkBox()
        link.routes = [relay("RELAY-A"), relay("RELAY-B")]
        var io = linkIO(link)
        final class Seen: @unchecked Sendable { var calls: [(sid: String, relay: String, listensBefore: Int)] = [] }
        let seen = Seen()
        io.unlisten = { handle, sid, done in
            seen.calls.append((sid, handle.domain, link.listens.count))
            done()
        }
        let transport = VoiceV4RelayTransport(session: rtSession, deadlineMs: deadlineMs(), io: io) { _ in }
        transport.start()
        #expect(await waitUntil(seconds: 10) { link.listens.count == 2 })
        #expect(await failEvEntry(link, sid: ids.ev))
        #expect(seen.calls.count == 1 && seen.calls.first?.sid == ids.ev && seen.calls.first?.relay == "RELAY-A")
        #expect(seen.calls.first?.listensBefore == 2, "unlisten must go out before the reopened listen is sent")
        #expect(link.listens.last { $0.sid == ids.ev }?.relay == "RELAY-A")
        transport.stop()
    }

    // MARK: Four-condition rule for a post-connect voice_end_v1 (pure; the call-level wrapper is thin)

    private static let peerEoa = "0xpeer00000000000000000000000000000000peer"
    private static let localEoa = "0xlocal000000000000000000000000000000local"

    private func endInner(to: String = "0xLOCAL000000000000000000000000000000LOCAL", createdAt: Int64? = nil,
                          expiresAt: Int64? = nil, callId: String = "c1", sessionId: String = "s1") -> [String: Any] {
        var inner: [String: Any] = ["type": "voice_end_v1", "callId": callId, "sessionId": sessionId,
            "from": Self.peerEoa, "to": to, "proto": 4, "timestamp": Self.nowMs]
        inner["createdAt"] = createdAt ?? Self.nowMs
        inner["expiresAt"] = expiresAt ?? Self.nowMs + 60_000
        return inner
    }

    private func admitEnd(from: String = "0xPEER00000000000000000000000000000000PEER", inner: [String: Any],
                          callId: String = "c1", sessionId: String = "s1") -> Bool {
        VoiceV4PeerEndRule.admit(callId: callId, sessionId: sessionId, from: from, inner: inner,
            call: (callId: "c1", sessionId: "s1", peer: Self.peerEoa, local: Self.localEoa), nowMs: Self.nowMs)
    }

    @Test func peerEndWithAllFourConditionsEnds() {
        #expect(admitEnd(inner: endInner()))
    }

    @Test func peerEndFromAnotherSenderIsDropped() {
        #expect(!admitEnd(from: "0x3333333333333333333333333333333333333333", inner: endInner()))
    }

    @Test func peerEndWithAnotherCallIdOrSessionIdIsDropped() {
        #expect(!admitEnd(inner: endInner(callId: "other")))
        #expect(!admitEnd(inner: endInner(sessionId: "other")))
        #expect(!admitEnd(inner: endInner(), callId: "x"))
        #expect(!admitEnd(inner: endInner(), sessionId: "x"))
    }

    @Test func peerEndNotAddressedToThisDeviceIsDropped() {
        #expect(!admitEnd(inner: endInner(to: "0x4444444444444444444444444444444444444444")))
    }

    @Test func peerEndOutsideTheWindowIsDropped() {
        // accept's window: createdAt at most 300 s ahead, now not past expiresAt (both edges inclusive).
        #expect(admitEnd(inner: endInner(createdAt: Self.nowMs + 300_000)))
        #expect(!admitEnd(inner: endInner(createdAt: Self.nowMs + 300_001)))
        #expect(admitEnd(inner: endInner(expiresAt: Self.nowMs)))
        #expect(!admitEnd(inner: endInner(expiresAt: Self.nowMs - 1)))
        var missing = endInner()
        missing["createdAt"] = nil
        #expect(!admitEnd(inner: missing))
    }

    // MARK: Handle-loss voice_end_v1 frame, checked by the SDK's real admission

    /// Fixed clock inside the fixture offer window (created 1796256000000, expires 1796256900000).
    private static let endOfferExpiresAt = 1_796_256_900_000
    private static let endNow = 1_796_256_001_000
    private static let endCaller = "0x19e7e376e7c213b7e7e7e46cc70a5dd086daff2a"
    /// Mixed case on purpose: the page lowercases from and to, and the frame must too.
    private static let endCallee = "0x1563915E194D8CFBA1943570603F7606A3115508"

    private func endFrame(callId: String, sessionId: String) -> [String: Any] {
        BeamioNativeVoiceSignaling.handleLostEndSignal(callId: callId, sessionId: sessionId,
            from: Self.endCallee, to: Self.endCaller, stampMs: Self.endNow,
            expiresAtMs: Self.endNow + BeamioNativeVoiceSignaling.voiceSignalLifetimeMs)
    }

    /// Ids are unique per test so the shared call stage cannot collide between cases.
    private func endIds(_ seed: String) -> (callId: String, sessionId: String) {
        (String(("d534" + seed + String(repeating: "0", count: 32)).prefix(32)),
         String(("d535" + seed + String(repeating: "0", count: 32)).prefix(32)))
    }

    @Test func handleLossEndFrameIsAdmittedBySDK() {
        let ids = endIds("a1")
        BeamioVoiceV4CallStage.retain(callId: ids.callId, sessionId: ids.sessionId,
                                      expiresAt: Int64(Self.endOfferExpiresAt), owner: Self.endCaller)
        let verdict = BeamioVoiceV4InboundAdmission.admit(endFrame(callId: ids.callId, sessionId: ids.sessionId),
            outerFrom: Self.endCallee.lowercased(), localEoa: Self.endCaller, nowMs: Int64(Self.endNow))
        #expect(verdict == nil, "the peer's SDK must admit the handle-loss end; refused as \(verdict ?? "-")")
    }

    @Test func handleLossEndFrameHasExactlyTheNineControlKeys() {
        let ids = endIds("a2")
        let frame = endFrame(callId: ids.callId, sessionId: ids.sessionId)
        #expect(Set(frame.keys) == Set(["type", "proto", "callId", "sessionId", "from", "to",
                                        "createdAt", "expiresAt", "timestamp"]))
        #expect(frame["proto"] as? Int == 4)
    }

    @Test func handleLossEndFrameMatchesThePageCancelShape() {
        let ids = endIds("a3")
        let frame = endFrame(callId: ids.callId, sessionId: ids.sessionId)
        #expect(frame["type"] as? String == "voice_end_v1")
        #expect(frame["from"] as? String == Self.endCallee.lowercased())
        #expect(frame["to"] as? String == Self.endCaller)
        #expect(frame["createdAt"] as? Int == Self.endNow)
        #expect(frame["timestamp"] as? Int == Self.endNow)
        #expect(frame["expiresAt"] as? Int == Self.endNow + BeamioNativeVoiceSignaling.voiceSignalLifetimeMs,
                "expiresAt is the stamp plus the cancel lifetime")
    }

    @Test func handleLossEndForAnotherCallIsRefused() {
        let ids = endIds("a4")
        let other = endIds("a5")
        BeamioVoiceV4CallStage.retain(callId: ids.callId, sessionId: ids.sessionId,
                                      expiresAt: Int64(Self.endOfferExpiresAt), owner: Self.endCaller)
        let verdict = BeamioVoiceV4InboundAdmission.admit(endFrame(callId: other.callId, sessionId: other.sessionId),
            outerFrom: Self.endCallee.lowercased(), localEoa: Self.endCaller, nowMs: Int64(Self.endNow))
        #expect(verdict == "session", "control: a frame for a call not retained here is refused")
    }

    // Active call, quiet listen: a listen that carries no frames for 8 s is reopened, and the call is not ended.
    @Test func quietActiveListenIsReopenedNotEnded() async throws {
        try await VoiceV4FixtureGuardian.withInstalledAsync {
            let (rtSession, ids) = try await calleeSessionAndIds()
            let (offer, accept) = try fixture()
            let link = LinkBox()
            link.routes = [relay("TESTRELAY3"), relay("TESTRELAY4")]
            let events = EventBox()
            let transport = VoiceV4RelayTransport(session: rtSession, deadlineMs: realNowMs() + 120_000,
                io: linkIO(link), listenPick: ["ev": "TESTRELAY3", "eV": "TESTRELAY4"],
                sdk: FakeRelaySDK()) { events.append($0) }
            transport.start()
            #expect(await waitUntil(seconds: 20) { link.listens.count == 2 })
            for sid in [ids.ev, ids.eV] {
                link.listens.first { $0.sid == sid }?.onMessage(["ok": true, "type": "voice_ready", "listen": 3, "v": 2, "sessionId": sid])
            }
            for name in ["ev", "eV"] {
                let frame = try readyEvent(name, offer: offer, accept: accept, voiceRelay: "TESTRELAY3",
                                           videoRelay: "TESTRELAY4", nowMs: realNowMs())
                link.listens.first { $0.sid == (name == "ev" ? ids.ev : ids.eV) }?.onMessage(frame)
            }
            // Quiet reopen is ≥8s product window; under load allow 25s before asserting.
            #expect(await waitUntil(seconds: 25) { link.listens.filter { $0.sid == ids.ev }.count >= 2 },
                    "a quiet active listen must be reopened")
            #expect(!events.hasTerminal(.connectionLost), "silence alone must not end an active call")
            transport.stop()
        }
    }

    // F7 end to end (protocol 5A). The offer is admitted by the SDK at its own time (the SDK retains it with its peer),
    // then the peer's handle-loss frame arrives 20 minutes later. Admission is the SDK's real after-connect branch.
    private func f7Offer(_ seed: String) -> (callId: String, sessionId: String, offer: [String: Any]) {
        let ids = endIds(seed)
        let callee = Self.endCallee.lowercased()
        let offer = freshCallerOffer(to: callee, nowMs: Int64(Self.endNow), callId: ids.callId, sessionId: ids.sessionId)
        return (ids.callId, ids.sessionId, offer)
    }

    private func f7CallerAddress() -> String {
        BeamioNativeEthSigner.address(privateKey: Array(hexData(String(repeating: "11", count: 32))))!.lowercased()
    }

    @Test func f7EndTwentyMinutesIntoACallIsRefusedBeforeActive() {
        VoiceV4FixtureGuardian.install()
        defer { VoiceV4FixtureGuardian.restore() }
        let made = f7Offer("e2")
        let caller = f7CallerAddress()
        let callee = Self.endCallee.lowercased()
        #expect(BeamioVoiceV4InboundAdmission.admit(made.offer, outerFrom: caller, localEoa: callee,
                                                    nowMs: Int64(Self.endNow)) == nil, "control: the offer is admitted")
        let lossMs = Self.endNow + 20 * 60_000
        let frame = BeamioNativeVoiceSignaling.handleLostEndSignal(callId: made.callId, sessionId: made.sessionId,
            from: caller, to: callee, stampMs: lossMs, expiresAtMs: lossMs + BeamioNativeVoiceSignaling.voiceSignalLifetimeMs)
        #expect(BeamioVoiceV4InboundAdmission.admit(frame, outerFrom: caller, localEoa: callee,
                                                    nowMs: Int64(lossMs)) == "session",
                "before MarkActive the offer window has closed, so the preconnect row is gone")
    }

    @Test func f7EndTwentyMinutesIntoACallIsAdmittedOnceActiveThenRefusedOnceEnded() {
        VoiceV4FixtureGuardian.install()
        defer { VoiceV4FixtureGuardian.restore() }
        let made = f7Offer("e1")
        let caller = f7CallerAddress()
        let callee = Self.endCallee.lowercased()
        #expect(BeamioVoiceV4InboundAdmission.admit(made.offer, outerFrom: caller, localEoa: callee,
                                                    nowMs: Int64(Self.endNow)) == nil)
        let lossMs = Self.endNow + 20 * 60_000
        let frame = BeamioNativeVoiceSignaling.handleLostEndSignal(callId: made.callId, sessionId: made.sessionId,
            from: caller, to: callee, stampMs: lossMs, expiresAtMs: lossMs + BeamioNativeVoiceSignaling.voiceSignalLifetimeMs)
        BeamioConetChatModule.voiceV4MarkActive(callId: made.callId, sessionId: made.sessionId)
        #expect(BeamioVoiceV4InboundAdmission.admit(frame, outerFrom: caller, localEoa: callee,
                                                    nowMs: Int64(lossMs)) == nil,
                "the active call keeps its row past the offer window and the SDK admits the peer's end")
        #expect(VoiceV4PeerEndRule.admit(callId: made.callId, sessionId: made.sessionId, from: caller, inner: frame,
                                         call: (callId: made.callId, sessionId: made.sessionId, peer: caller, local: callee),
                                         nowMs: Int64(lossMs)), "the host rule ends the call as the peer's end")
        BeamioConetChatModule.voiceV4MarkEnded(callId: made.callId, sessionId: made.sessionId)
        #expect(BeamioVoiceV4InboundAdmission.admit(frame, outerFrom: caller, localEoa: callee,
                                                    nowMs: Int64(lossMs)) == "session",
                "once the host marks the call ended, the same frame is refused")
    }

}
