import Foundation
import Testing
@testable import ConetChatSDK
@testable import CashTrees_iOS

/// An incoming proto 3 voice offer does not ring on iOS. It is declined with the existing `voice_call_reject_v1`
/// (reason "declined", no proto field). No accept, ringing or channel frame follows, and no CallKit ring stays up.
///
/// Entries. E1 is the chat line (`resolveFromInboundChatLine`). E2 is the verification the mailbox and PushKit resolver
/// ends in (`parseAndVerify`, reached from `resolve(callId:sessionId:)`); the PushKit delegate needs a device, so the cases
/// drive the resolver's verification and the CallKit report the PushKit path makes (low-level `reportIncoming`). E3 is the
/// page report: its branch lives in the ContentView handler, which a unit test cannot call. The case drives
/// `declineProto3Incoming` with the shape that branch builds, and a source guard checks the branch calls it before any ring
/// or CallKit report.
///
/// Control. A proto 4 offer still rings through the v4 entry, which is where the resolver hands proto 4. Every decline frame
/// is captured by the case's own decline effects (passed in as a parameter), so nothing leaves the process.
@MainActor
// Nested in the serialized SdkStateSuite parent, like BeamioEnvelopeSampleTests: a parallel suite that tears down the shared
// OpenPGP host makes the resolve below return nil before the seal runs, and the case would then pass without checking anything.
extension SdkStateSuite {
@Suite(.serialized)
struct VoiceV3IncomingSealTests {
    nonisolated private static let callee = "0x" + String(repeating: "a", count: 40)
    nonisolated private static let tempAddress = "0x" + String(repeating: "d", count: 40)
    nonisolated private static let idDigits = Array("01256789abcdef")

    /// A random 32-digit lowercase hex id that passes `OfferV4Verifier.hex32` and never equals a channel session id.
    private static func randomId() -> String { String((0..<32).map { _ in idDigits.randomElement()! }) }

    /// The persisted voice markers the product writes on end and busy. Cleared so a case starts from no record.
    private static func clearPersistedVoiceState() {
        for key in ["beamio.voice.strictEnded", "beamio.voice.locallyEnded", "beamio.voice.remoteEnded", "beamio.voice.busyRejected"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    nonisolated private static func nowMs() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    /// The account pointer is shared by every suite in the process. Set it for one case and restore it after.
    /// The whole case runs inside `VoiceHostPointerGate`, so it never overlaps a case of another gated suite.
    private func withPointer<T>(_ eoa: String, _ body: () async throws -> T) async rethrows -> T {
        try await VoiceHostPointerGate.run {
            let saved = BeamioNativeAccountPointer.get()
            let host = VoiceV4FixtureGuardian.host
            BeamioNativeAccountPointer.set(eoa)
            let seeded = VoiceV4FixtureGuardian.install()
            #expect(seeded > 0, "VoiceV4FixtureGuardian.install produced 0 SiNodes")
            BeamioNativeAccountPointer.acceptRun(eoa)
            defer {
                host.systemReset()
                VoiceV4FixtureGuardian.restore()
                BeamioNativeAccountPointer.dropRun()
                if saved.isEmpty { BeamioNativeAccountPointer.clear() } else { BeamioNativeAccountPointer.set(saved) }
            }
            return try await body()
        }
    }

    private final class BundleToken {}

    /// B6: offer channels need `relayArmor` for `offerCanonical` / `verifyOffer`. Prefer bundle, then host FS.
    nonisolated private static func fixtureRelayArmors() -> (cv: String, cV: String) {
        if let pair = loadOfferAcceptArmors() { return pair }
        Issue.record("VoiceV3IncomingSealTests: offer-accept.json relayArmor missing (bundle/FS)")
        return ("", "")
    }

    nonisolated private static func loadOfferAcceptArmors() -> (cv: String, cV: String)? {
        let urls: [URL] = {
            var out: [URL] = []
            if let bundled = Bundle(for: BundleToken.self).url(forResource: "offer-accept", withExtension: "json") {
                out.append(bundled)
            }
            var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            for _ in 0..<12 {
                out.append(dir.appendingPathComponent("Fixtures/voice-v4/vectors/wire/offer-accept.json"))
                out.append(dir.appendingPathComponent("CashTrees_iOSTests/Fixtures/voice-v4/vectors/wire/offer-accept.json"))
                let parent = dir.deletingLastPathComponent()
                if parent.path == dir.path { break }
                dir = parent
            }
            return out
        }()
        for url in urls {
            guard let root = try? JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any],
                  let offer = root["offer"] as? [String: Any],
                  let cv = offer["cv"] as? [String: Any],
                  let cV = offer["cV"] as? [String: Any],
                  let cvArmor = cv["relayArmor"] as? String, !cvArmor.isEmpty,
                  let cVArmor = cV["relayArmor"] as? String, !cVArmor.isEmpty else { continue }
            return (cvArmor, cVArmor)
        }
        return nil
    }

    nonisolated private static func freshKey() -> [UInt8] {
        while true {
            let bytes = (0..<32).map { _ in UInt8.random(in: 0...255) }
            if BeamioNativeEthSigner.isValidKey(bytes) { return bytes }
        }
    }

    nonisolated private static func address(of key: [UInt8]) -> String {
        guard let address = BeamioNativeEthSigner.address(privateKey: key)?.lowercased() else {
            Issue.record("VoiceV3IncomingSealTests: address(privateKey:) returned nil for a valid key")
            return ""
        }
        return address
    }

    /// A v3 offer from `key` to `to`, with the caller's offer signature over the SDK's own v3 canonical text.
    nonisolated private static func v3Offer(callId: String, sessionId: String, key: [UInt8], to: String) -> [String: Any] {
        let now = Int(Date().timeIntervalSince1970 * 1000)
        var offer: [String: Any] = [
            "type": "voice_call_offer_v1", "proto": 3, "callId": callId, "sessionId": sessionId,
            "from": address(of: key), "to": to, "createdAt": now, "expiresAt": now + 120_000, "timestamp": now,
        ]
        let canonical = BeamioVoiceOfferIdentity.buildCallerCanonicalText(offer: offer)
        guard let sig = BeamioNativeEthSigner.signEip191(privateKey: key, message: canonical) else {
            Issue.record("v3Offer signEip191 failed")
            return offer
        }
        offer["callerSignature"] = sig
        return offer
    }

    /// An offer from `key` to `to` whose channel and offer signatures pass `BeamioVoiceV4.verifyOffer` now (proto 4).
    nonisolated private static func signedOffer(callId: String, sessionId: String, key: [UInt8], to: String,
                                                createdAt: Int64) -> [String: Any] {
        let from = address(of: key)
        let expires = createdAt + 120_000
        let armors = fixtureRelayArmors()
        func channel(_ role: String, sid: String, armor: String) -> [String: Any] {
            var ch: [String: Any] = ["sid": sid, "key": "AAAA", "wk": "AAAA", "temp": tempAddress, "tempPgpFpr": "",
                                     "relayArmor": armor]
            var auth: [String: Any] = ["from": from, "validUntil": expires]
            ch["auth"] = auth
            guard !armor.isEmpty,
                  let canonical = BeamioVoiceV4.authCanonical(callId: callId, sessionId: sessionId, role: role, channel: ch),
                  let sig = BeamioNativeEthSigner.signEip191(privateKey: key, message: canonical) else {
                Issue.record("signedOffer authCanonical/signEip191 failed for \(role)")
                return ch
            }
            auth["sig"] = sig
            ch["auth"] = auth
            return ch
        }
        var offer: [String: Any] = [
            "type": "voice_call_offer_v1", "proto": 4, "callId": callId, "sessionId": sessionId,
            "from": from, "to": to, "codec": "opus", "createdAt": createdAt, "expiresAt": expires,
            "timestamp": createdAt,
            "cv": channel("cv", sid: String(repeating: "3", count: 32), armor: armors.cv),
            "cV": channel("cV", sid: String(repeating: "4", count: 32), armor: armors.cV),
        ]
        guard let canonical = BeamioVoiceV4.offerCanonical(offer),
              let sig = BeamioNativeEthSigner.signEip191(privateKey: key, message: canonical) else {
            Issue.record("signedOffer offerCanonical/signEip191 failed (relayArmor loaded=\(!armors.cv.isEmpty))")
            return offer
        }
        offer["sig"] = sig
        return offer
    }

    /// The chat envelope for an offer: its signed text is the offer, signed by `key`.
    nonisolated private static func envelopeLine(_ offer: [String: Any], key: [UInt8]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: offer, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8),
              let sig = BeamioNativeEthSigner.signEip191(privateKey: key, message: text) else {
            Issue.record("envelopeLine inner serialization failed")
            return ""
        }
        let envelope: [String: Any] = ["text": text, "signMessage": sig, "from": address(of: key)]
        guard let line = try? JSONSerialization.data(withJSONObject: envelope, options: [.sortedKeys]),
              let result = String(data: line, encoding: .utf8) else {
            Issue.record("envelopeLine outer serialization failed")
            return ""
        }
        return result
    }

    /// The JSON text of an offer, as the resolver's plaintext carries it.
    nonisolated private static func offerText(_ offer: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: offer, options: [.sortedKeys]),
              let result = String(data: data, encoding: .utf8) else {
            Issue.record("offerText serialization failed")
            return ""
        }
        return result
    }

    /// Records every decline frame the product would post, decoded, off the caller's thread.
    nonisolated private final class FrameProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var bodies: [[String: Any]] = []

        func note(_ text: String, noPush: Bool) {
            guard let data = text.data(using: .utf8),
                  var obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return }
            // The flag the send was given rides along with the frame, so a case can check it (reject is NoPush).
            obj["noPush"] = noPush
            lock.lock(); bodies.append(obj); lock.unlock()
        }
        func all() -> [[String: Any]] { lock.lock(); defer { lock.unlock() }; return bodies }
    }

    /// Captures the frames for one case. The decline effects are handed to each entry as a parameter, so no process-wide
    /// state is set or restored. The callee's local EOA is stood in, so no Keychain record is needed.
    private func withFrames<T>(
        _ body: (FrameProbe, BeamioNativeVoiceSignaling.DeclineEffects) async throws -> T
    ) async rethrows -> T {
        let probe = FrameProbe()
        let effects = BeamioNativeVoiceSignaling.DeclineEffects(
            localEoa: { _ in Self.callee },
            postChat: { text, _, _, _, noPush in
                probe.note(text, noPush: noPush)
                return true
            }
        )
        return try await body(probe, effects)
    }

    /// Polls until `condition` holds or `seconds` pass. Returns whether it held.
    private static func waitUntil(seconds: Double, _ condition: () -> Bool) async -> Bool {
        let until = Date().addingTimeInterval(seconds)
        repeat {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        } while Date() < until
        return condition()
    }

    /// Waits for at least one decline frame of this call, then a short settle so a second frame would show up. Frames of
    /// other calls are not counted: other suites post through the same shared override while these cases run.
    private static func settledFrames(_ probe: FrameProbe, callId: String) async -> [[String: Any]] {
        _ = await waitUntil(seconds: 60) { probe.all().contains { $0["callId"] as? String == callId } }
        try? await Task.sleep(for: .milliseconds(300))
        return probe.all().filter { $0["callId"] as? String == callId }
    }

    /// Polls the shared host for a live ring with this callId and sessionId.
    private static func waitForRing(callId: String, sessionId: String, seconds: Double = 2) async -> Bool {
        await waitUntil(seconds: seconds) { VoiceV4FixtureGuardian.host.owns(callId: callId, sessionId: sessionId) }
    }

    /// Waits up to `seconds` for CallKit to report no live or in-flight call. Returns whether it is idle.
    /// The result is not discarded: a timeout must fail the case that waited (callers assert it).
    private static func waitForCallKitIdle(seconds: Double = 3) async -> Bool {
        await waitUntil(seconds: seconds) { !BeamioVoipIncomingBootstrap.shared.callKit.hasLiveCallKitCall() }
    }

    /// Ends a ring the way a local hang-up does, then waits until CallKit reports no live call.
    private static func endRing(_ id: String, sessionId: String) async {
        _ = VoiceV4FixtureGuardian.host.hangUpFromCallScreen(callId: id, sessionId: sessionId)
        #expect(await waitForCallKitIdle(), "CallKit still reports a live or in-flight call after the ring ended")
    }

    /// The decline frame has the existing reject shape: type, reason declined, no proto key, and the call's identifiers.
    private static func expectDeclineFrame(_ frame: [String: Any], callId: String, sessionId: String, caller: String) {
        #expect(frame["type"] as? String == "voice_call_reject_v1")
        #expect(frame["reason"] as? String == "declined")
        #expect(frame["proto"] == nil)
        // 封口：拒收帧 NoPush。
        #expect(frame["noPush"] as? Bool == true)
        #expect(frame["callId"] as? String == callId)
        #expect(frame["sessionId"] as? String == sessionId)
        #expect(frame["from"] as? String == callee)
        #expect(frame["to"] as? String == caller)
    }

    // MARK: E1, the chat line

    @Test func chatLineProto3IsDeclinedAndDoesNotRing() async {
        guard await TestSupportSdkState.requireVerificationHost() else { return }
        Self.clearPersistedVoiceState()
        let key = Self.freshKey()
        let caller = Self.address(of: key)
        let callId = Self.randomId()
        let sessionId = Self.randomId()
        let line = Self.envelopeLine(Self.v3Offer(callId: callId, sessionId: sessionId, key: key, to: Self.callee), key: key)
        await withPointer(Self.callee) {
            await withFrames { probe, effects in
                let resolved: BeamioVoiceOfferIdentity.Resolved? = await withCheckedContinuation { cont in
                    BeamioVoiceOfferIdentity.resolveFromInboundChatLine(line: line, from: caller, declineEffects: effects) {
                        cont.resume(returning: $0)
                    }
                }
                #expect(resolved == nil)
                let frames = await Self.settledFrames(probe, callId: callId)
                #expect(frames.count == 1)
                if let frame = frames.first {
                    Self.expectDeclineFrame(frame, callId: callId, sessionId: sessionId, caller: caller)
                }
                #expect(BeamioNativeVoiceSignaling.cachedOffer(callId: callId, sessionId: sessionId) == nil)
                // The locally-ended marker is not asserted: a parallel suite clears that persisted key.
                #expect(!BeamioVoipIncomingBootstrap.shared.callKit.callKitHasCall(callId: callId))
            }
        }
    }

    /// Control: the v4 entry still rings a proto 4 offer and sends no decline.
    @Test func proto4OfferStillRingsThroughTheV4Entry() async {
        guard await TestSupportSdkState.requireVerificationHost() else { return }
        Self.clearPersistedVoiceState()
        let key = Self.freshKey()
        let callId = Self.randomId()
        let sessionId = Self.randomId()
        let offer = Self.signedOffer(callId: callId, sessionId: sessionId, key: key, to: Self.callee, createdAt: Self.nowMs())
        await withPointer(Self.callee) {
            await withFrames { probe, _ in
                guard let verified = VoiceV4HostCall.verifiedEnvelopeOffer(
                    line: Self.envelopeLine(offer, key: key), from: Self.address(of: key)
                ) else {
                    Issue.record("the proto 4 control offer did not verify")
                    return
                }
                #expect(await Self.waitForCallKitIdle(seconds: 5), "CallKit still reports a live or in-flight call")
                VoiceV4FixtureGuardian.host.retainIncoming(verified)
                #expect(await Self.waitForRing(callId: callId, sessionId: sessionId))
                #expect(await Self.settledFrames(probe, callId: callId).isEmpty)
                await Self.endRing(callId, sessionId: sessionId)
            }
        }
    }

    // MARK: E2, the resolver's verification and the CallKit call the PushKit path reported

    @Test func mailboxResolveProto3IsDeclinedAndItsCallKitCallEnds() async {
        guard await TestSupportSdkState.requireVerificationHost() else { return }
        Self.clearPersistedVoiceState()
        let key = Self.freshKey()
        let caller = Self.address(of: key)
        let callId = Self.randomId()
        let sessionId = Self.randomId()
        let offer = Self.v3Offer(callId: callId, sessionId: sessionId, key: key, to: Self.callee)
        await withPointer(Self.callee) {
            await withFrames { probe, effects in
                let callKit = BeamioVoipIncomingBootstrap.shared.callKit
                // The PushKit path reports the call to CallKit before the offer is resolved. The offer is refused right when
                // the report completes, so the call is listed and not yet torn by the report's own follow-up.
                // CallKit's report is main-thread only. The pointer gate this case runs in is not, so the report is hopped to the
                // main actor here; a report from another thread trips the main-thread assert in the ghost-sticky guard.
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    Task { @MainActor in
                        callKit.reportIncoming(callId: callId, handle: caller, sessionId: sessionId, mustReportForPushKit: true) { _ in
                            cont.resume()
                        }
                    }
                }
                #expect(callKit.callKitHasCall(callId: callId))
                let resolved: BeamioVoiceOfferIdentity.Resolved? = await withCheckedContinuation { cont in
                    BeamioVoiceOfferIdentity.parseAndVerify(
                        plaintext: Self.offerText(offer), callId: "", sessionId: "", expectedCallerEoa: caller,
                        declineEffects: effects
                    ) { cont.resume(returning: $0) }
                }
                #expect(resolved == nil)
                let frames = await Self.settledFrames(probe, callId: callId)
                #expect(frames.count == 1)
                if let frame = frames.first {
                    Self.expectDeclineFrame(frame, callId: callId, sessionId: sessionId, caller: caller)
                }
                #expect(BeamioNativeVoiceSignaling.cachedOffer(callId: callId, sessionId: sessionId) == nil)
                // The locally-ended marker is not asserted: a parallel suite clears that persisted key.
                // The call CallKit listed is ended through the host-ended path, not left ringing.
                #expect(await Self.waitUntil(seconds: 5) { !callKit.callKitHasCall(callId: callId) })
            }
        }
    }

    /// A refusal must end the listed call through the host-ended path (`endDeclinedV3`). The end state alone
    /// cannot show that: in the mailbox flow the decline uplink also starts CallKit's sticky clear, which ends the same call,
    /// so skipping `endDeclinedV3` leaves every end-state assertion green. The product body of `declineProto3Incoming` is
    /// checked for the call, in the same way as the ContentView guard.
    @Test func declineProto3IncomingEndsTheListedCallThroughTheHostEndedPath() {
        let src = Self.productSource("BeamioNativeVoiceSignaling.swift")
        guard let start = src.range(of: "static func declineProto3Incoming(")?.lowerBound,
              let end = src.range(of: "private static func sendDeclineUplink(", range: start..<src.endIndex)?.lowerBound
        else {
            Issue.record("declineProto3Incoming was not found in BeamioNativeVoiceSignaling.swift")
            return
        }
        let body = String(src[start..<end])
        #expect(body.contains("markLocallyEnded(callId: offer.callId, sessionId: offer.sessionId)"))
        #expect(body.contains("endDeclinedV3(callId: offer.callId, sessionId: offer.sessionId)"))
        #expect(body.contains("sendDeclineUplink(offer: offer, rejectReason: \"declined\", effects: effects)"))
    }

    /// The other order: the offer is refused first, and the PushKit report comes after. The call is already marked ended, so
    /// `reportIncoming` makes a temporary report that ends at once (the Apple rule is met, and nothing rings for the call).
    @Test func pushKitReportAfterTheRefusalDoesNotLeaveTheCallRinging() async {
        guard await TestSupportSdkState.requireVerificationHost() else { return }
        Self.clearPersistedVoiceState()
        let key = Self.freshKey()
        let caller = Self.address(of: key)
        let callId = Self.randomId()
        let sessionId = Self.randomId()
        let offer = Self.v3Offer(callId: callId, sessionId: sessionId, key: key, to: Self.callee)
        await withPointer(Self.callee) {
            await withFrames { probe, effects in
                let callKit = BeamioVoipIncomingBootstrap.shared.callKit
                let resolved: BeamioVoiceOfferIdentity.Resolved? = await withCheckedContinuation { cont in
                    BeamioVoiceOfferIdentity.parseAndVerify(
                        plaintext: Self.offerText(offer), callId: "", sessionId: "", expectedCallerEoa: caller,
                        declineEffects: effects
                    ) { cont.resume(returning: $0) }
                }
                #expect(resolved == nil)
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    callKit.reportIncoming(callId: callId, handle: caller, sessionId: sessionId, mustReportForPushKit: true) { _ in
                        cont.resume()
                    }
                }
                #expect(!callKit.callKitHasCall(callId: callId))
                let frames = await Self.settledFrames(probe, callId: callId)
                #expect(frames.count == 1)
                if let frame = frames.first {
                    Self.expectDeclineFrame(frame, callId: callId, sessionId: sessionId, caller: caller)
                }
            }
        }
    }

    // MARK: E3, the page report

    @Test func pageReportProto3IsDeclinedBeforeAnyRing() async {
        Self.clearPersistedVoiceState()
        let key = Self.freshKey()
        let caller = Self.address(of: key)
        let callId = Self.randomId()
        let sessionId = Self.randomId()
        // The shape the ContentView proto 3 branch builds from the page body (no keys in the page report).
        let page = BeamioVoiceOfferIdentity.Resolved(
            callerEoa: caller, beamioTag: "", shortAddress: "", callId: callId, sessionId: sessionId,
            to: Self.callee, proto: 3, callerPgpArmored: "", callerRouteArmored: ""
        )
        await withFrames { probe, effects in
            BeamioNativeVoiceSignaling.declineProto3Incoming(page, effects: effects)
            let frames = await Self.settledFrames(probe, callId: callId)
            #expect(frames.count == 1)
            if let frame = frames.first {
                Self.expectDeclineFrame(frame, callId: callId, sessionId: sessionId, caller: caller)
            }
            #expect(BeamioNativeVoiceSignaling.cachedOffer(callId: callId, sessionId: sessionId) == nil)
            // The locally-ended marker is not asserted: a parallel suite clears that persisted key.
        }
    }

    /// A proto 3 page offer with an empty callId is refused as well. Before the fix the branch required a non-empty
    /// callId, so an empty one fell through to the CallKit report and rang.
    @Test func pageReportProto3WithEmptyCallIdIsDeclinedAndDoesNotRing() async {
        Self.clearPersistedVoiceState()
        let key = Self.freshKey()
        let caller = Self.address(of: key)
        let sessionId = Self.randomId()
        let page = BeamioVoiceOfferIdentity.Resolved(
            callerEoa: caller, beamioTag: "", shortAddress: "", callId: "", sessionId: sessionId,
            to: Self.callee, proto: 3, callerPgpArmored: "", callerRouteArmored: ""
        )
        await withFrames { probe, effects in
            BeamioNativeVoiceSignaling.declineProto3Incoming(page, effects: effects)
            let frames = await Self.settledFrames(probe, callId: "")
            #expect(frames.count == 1)
            if let frame = frames.first {
                Self.expectDeclineFrame(frame, callId: "", sessionId: sessionId, caller: caller)
            }
            #expect(await Self.waitForCallKitIdle(), "an empty-callId proto 3 page offer must not leave a CallKit ring")
        }
    }

    /// The dialer side of a refused call moves the caller's state. The callee's reject ends the active
    /// dialer call; a reject from any other EOA does not. The case seeds the caller's active call, so it exercises the product
    /// handling (`dialerDidReceiveRejectV3`) and checks the state that handling changes, not only the frame it sends.
    @Test func dialerRejectedByTheCalleeLeavesTheCallAndAnOtherEoaDoesNot() {
        let callId = Self.randomId()
        let sessionId = Self.randomId()
        let me = "0x" + String(repeating: "c", count: 40)
        let offer = BeamioVoiceOfferIdentity.Resolved(
            callerEoa: me, beamioTag: "", shortAddress: "", callId: callId, sessionId: sessionId,
            to: Self.callee, proto: 3, callerPgpArmored: "", callerRouteArmored: ""
        )
        BeamioNativeVoiceSignaling.activeCall = BeamioNativeVoiceSignaling.ActiveCall(
            role: .dialer, offer: offer, listenSessionId: Self.randomId(), peerMediaSessionId: "",
            peerEoa: Self.callee, localEoa: me, mediaEnabled: false
        )
        defer { BeamioNativeVoiceSignaling.activeCall = nil }
        BeamioNativeVoiceSignaling.dialerDidReceiveRejectV3(
            type: "voice_call_reject_v1", callId: callId, from: me, reason: "declined"
        )
        #expect(BeamioNativeVoiceSignaling.activeCall != nil, "a reject from an EOA that is not the dialed peer must not end the call")
        BeamioNativeVoiceSignaling.dialerDidReceiveRejectV3(
            type: "voice_call_reject_v1", callId: callId, from: Self.callee, reason: "declined"
        )
        #expect(BeamioNativeVoiceSignaling.activeCall == nil, "the callee's declined reject must end the dialer's active call")
    }

    /// The ContentView proto 3 branch calls the refusal before any ring, cache or CallKit report. The proto 4 branch is
    /// unchanged. A unit test cannot call the WebKit handler, so the branch is checked in the product source.
    @Test func contentViewProto3BranchDeclinesBeforeRingingOrReporting() {
        let src = Self.productSource("ContentView.swift")
        // No callId condition on the proto 3 refusal.
        #expect(src.contains("if offerProto == 3 {"))
        #expect(!src.contains("!callId.isEmpty && offerProto == 3"))
        #expect(src.contains("BeamioNativeVoiceSignaling.declineProto3Incoming(pageOffer)"))
        #expect(!src.contains("BeamioNativeVoiceSignaling.rememberOffer(pageOffer)"))
        #expect(!src.contains("BeamioNativeVoiceSignaling.sendRingingIfNeeded(pageOffer)"))
        #expect(src.contains("VoiceV4HostCall.shared.reportFromPage(body)"))
        guard let caseStart = src.range(of: "case \"reportIncomingSystemCall\":")?.lowerBound,
              let decline = src.range(of: "declineProto3Incoming(pageOffer)", range: caseStart..<src.endIndex)?.lowerBound,
              let report = src.range(of: "BeamioVoipIncomingBootstrap.shared.reportIncomingCallKit(", range: caseStart..<src.endIndex)?.lowerBound
        else {
            Issue.record("the reportIncomingSystemCall case was not found in ContentView.swift")
            return
        }
        #expect(decline < report)
    }

    /// Prefer live `CashTrees_iOS/` sources; fall back to bundled `.swift.src` under Simulator sandbox.
    private static func productSource(_ name: String) -> String {
        ProductSourceReader.read(name)
    }
}
}
