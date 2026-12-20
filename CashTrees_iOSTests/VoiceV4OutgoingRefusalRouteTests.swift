@testable import ConetChatSDK
import Foundation
import Testing
@testable import CashTrees_iOS

/// A callee's pre-connect refusal of this device's own unconnected outgoing V4 ring, entered through the chat router
/// (`BeamioNativeVoiceSignaling.observeChatEvent`) on the shared host. The refusal is either a plaintext line that
/// carries `voice_`, or an encrypted line whose inner layer is opened with this call's own caller temporary key.
///
/// Each case builds its own ring (fresh ids, fresh caller temporary PGP key) and clears it at the end. A positive
/// case waits up to six seconds for the ring to end; a negative case waits 2.5 seconds and then requires the ring
/// to still be owned. The shared host's system is the product CallKit stand-in, as in the cold-ring suites.
@MainActor
@Suite(.serialized)
struct VoiceV4OutgoingRefusalRouteTests {
    nonisolated private static let calleeKey = [UInt8](repeating: 0x33, count: 32)
    nonisolated private static let strangerKey = [UInt8](repeating: 0x44, count: 32)

    nonisolated private static let local = VoiceV4FixtureGuardian.callerEoa
    nonisolated private static let callee: String = {
        BeamioNativeEthSigner.address(privateKey: calleeKey)!.lowercased()
    }()
    nonisolated private static let stranger: String = {
        BeamioNativeEthSigner.address(privateKey: strangerKey)!.lowercased()
    }()

    /// One outgoing ring on the shared host, with the caller's temporary cv PGP key that the callee encrypts to.
    struct Ring {
        let callId: String
        let sessionId: String
        let cvSid: String
        let cVSid: String
        let cvArmor: String
        let cvFpr: String
    }

    nonisolated private static func hex32() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    nonisolated private static func nowMs() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    nonisolated private static func json(_ object: [String: Any]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    /// A caller temporary PGP key for `sid`, from the SDK's own preparation (the same key the offer's cv channel uses).
    nonisolated private static func preparedKey(_ sid: String) -> (armor: String, fpr: String)? {
        guard case .success(let channel) = BeamioVoiceEphemeral.prepare(role: "caller", sid: sid, needPgp: true),
              let armor = channel.tempPgpArmor, !armor.isEmpty
        else { return nil }
        return (armor, channel.tempPgpFpr)
    }

    /// An unsigned-by-us offer body from `local` to `callee`, whose cv and cV channels name the given sids.
    nonisolated private static func offer(callId: String, sessionId: String, cvSid: String, cVSid: String) -> [String: Any] {
        let now = nowMs()
        return [
            "type": "voice_call_offer_v1", "proto": 4, "callId": callId, "sessionId": sessionId,
            "from": local, "to": callee, "codec": "opus", "createdAt": now, "expiresAt": now + 120_000,
            "timestamp": now,
            "cv": ["sid": cvSid], "cV": ["sid": cVSid],
        ]
    }

    /// Runs `body` on the shared host holding one outgoing ring to the callee, not yet connected.
    /// Order matters. Setting the account pointer is an account switch: the passcode session tears the OpenPGP host down
    /// asynchronously and clears the ephemeral keys. So the pointer is set first, the switch is allowed to finish, and only
    /// then is the verification host required and the caller's temporary key prepared.
    private func withRing(_ body: (Ring) async throws -> Void) async throws {
        let callId = Self.hex32()
        let sessionId = Self.hex32()
        let cvSid = Self.hex32()
        let cVSid = Self.hex32()
        try await VoiceHostPointerGate.run {
            let savedAccount = BeamioNativeAccountPointer.get()
            try await VoiceV4FixtureGuardian.withInstalledAsync {
                BeamioNativeAccountPointer.set(Self.local)
                BeamioNativeAccountPointer.acceptRun(Self.local)
                let host = VoiceV4HostCall.shared
                defer {
                    host.systemReset()
                    BeamioNativeAccountPointer.dropRun()
                    if savedAccount.isEmpty { BeamioNativeAccountPointer.clear() }
                    else { BeamioNativeAccountPointer.set(savedAccount) }
                    BeamioVoiceEphemeral.clear(sid: cvSid)
                    BeamioVoiceEphemeral.clear(sid: cVSid)
                }
                try await Task.sleep(for: .seconds(1))
                try #require(await TestSupportSdkState.requireVerificationHost())
                guard let key = Self.preparedKey(cvSid) else {
                    Issue.record("the caller temporary PGP key could not be prepared")
                    return
                }
                let ring = Ring(callId: callId, sessionId: sessionId, cvSid: cvSid, cVSid: cVSid,
                                cvArmor: key.armor, cvFpr: key.fpr)
                host.pageReady(eoa: Self.local, emit: { _, _ in })
                let offerBody = Self.offer(callId: callId, sessionId: sessionId, cvSid: cvSid, cVSid: cVSid)
                #expect(host.retainOutgoing(["generation": Self.hex32(), "result": ["offer": offerBody]], reset: {}))
                try #require(host.owns(callId: callId, sessionId: sessionId))
                try await body(ring)
            }
        }
    }

    /// The inner refusal (or any inner signal) with explicit overrides. `proto: nil` omits the key; `NSNull()` sends null.
    nonisolated private static func inner(_ ring: Ring, type: String = "voice_call_reject_v1", reason: String? = "declined",
                                          proto: Any? = 4, from: String? = nil, to: String? = nil,
                                          callId: String? = nil, sessionId: String? = nil,
                                          expiresAt: Int64? = nil, timestamp: Int64? = nil) -> [String: Any] {
        let now = nowMs()
        var object: [String: Any] = [
            "type": type,
            "callId": callId ?? ring.callId,
            "sessionId": sessionId ?? ring.sessionId,
            "from": from ?? callee,
            "to": to ?? local,
            "createdAt": timestamp ?? now,
            "expiresAt": expiresAt ?? now + 120_000,
            "timestamp": timestamp ?? now,
        ]
        if let reason { object["reason"] = reason }
        if let proto { object["proto"] = proto }
        return object
    }

    /// The chat line: a JSON envelope {text, signMessage, from}. `text` is the inner JSON (plaintext) or the PGP armor of it
    /// (encrypted to the ring's caller temporary key, or to `target` when given). The signature is EIP-191 over `text`.
    nonisolated private static func line(_ ring: Ring, _ inner: [String: Any], encrypted: Bool = true,
                                         signer: [UInt8] = calleeKey, envelopeFrom: String? = nil,
                                         target: (armor: String, fpr: String)? = nil) -> String {
        let text: String
        if encrypted {
            let to = target ?? (ring.cvArmor, ring.cvFpr)
            switch BeamioVoiceEphemeral.encryptInner(plaintext: json(inner), peerArmor: to.armor, peerFingerprint: to.fpr) {
            case .success(let armor): text = armor
            case .failure:
                Issue.record("encryptInner failed for the test refusal")
                return ""
            }
        } else {
            text = json(inner)
        }
        let sig = BeamioNativeEthSigner.signEip191(privateKey: signer, message: text) ?? ""
        return json(["text": text, "signMessage": sig, "from": envelopeFrom ?? callee])
    }

    /// Delivers a chat message from `from` to the router, as the SDK event path does.
    nonisolated private static func deliver(_ line: String, from: String) {
        let payload: [String: Any] = ["line": line, "from": from]
        let event: [String: Any] = ["type": "event:message", "payload": payload]
        BeamioNativeVoiceSignaling.observeChatEvent(["action": "chatModuleEvent", "event": event])
    }

    nonisolated private static func ended(_ ring: Ring) -> Bool {
        !VoiceV4HostCall.shared.owns(callId: ring.callId, sessionId: ring.sessionId)
    }

    /// Waits up to `seconds` for the ring to end; true when it has.
    private static func waitEnded(_ ring: Ring, seconds: Double) async -> Bool {
        let until = Date().addingTimeInterval(seconds)
        while Date() < until {
            if ended(ring) { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return ended(ring)
    }

    private static func settle(seconds: Double) async {
        try? await Task.sleep(for: .milliseconds(Int(seconds * 1000)))
    }

    // MARK: - Positive cases: a valid refusal from the callee ends the ring

    /// RED before the fix: the encrypted line carries no `voice_` marker, so the router sends it to the offer path.
    @Test @MainActor func encryptedDeclinedRefusalEndsTheRingOnce() async throws {
        try await withRing { ring in
            Self.deliver(Self.line(ring, Self.inner(ring, reason: "declined")), from: Self.callee)
            #expect(await Self.waitEnded(ring, seconds: 6), "an encrypted declined refusal from the callee must end the unconnected outgoing ring")
            #expect(Self.ended(ring))
        }
    }

    @Test @MainActor func encryptedBusyRefusalEndsTheRing() async throws {
        try await withRing { ring in
            Self.deliver(Self.line(ring, Self.inner(ring, reason: "busy")), from: Self.callee)
            #expect(await Self.waitEnded(ring, seconds: 6), "an encrypted busy refusal from the callee must end the ring")
        }
    }

    @Test @MainActor func encryptedTimeoutEndsTheRing() async throws {
        try await withRing { ring in
            let timeout = Self.inner(ring, type: "voice_call_timeout_v1", reason: "timeout")
            Self.deliver(Self.line(ring, timeout), from: Self.callee)
            #expect(await Self.waitEnded(ring, seconds: 6), "an encrypted timeout with proto 4 from the callee must end the ring")
        }
    }

    /// RED before the fix: the admit rule rejects a refusal with no proto key.
    @Test @MainActor func encryptedDeclinedRefusalWithoutProtoEndsTheRing() async throws {
        try await withRing { ring in
            Self.deliver(Self.line(ring, Self.inner(ring, reason: "declined", proto: nil)), from: Self.callee)
            #expect(await Self.waitEnded(ring, seconds: 6), "a voice_call_reject_v1 with no proto key must end the ring")
        }
    }

    /// RED before the fix: a plaintext refusal without proto is also rejected by admit today.
    @Test @MainActor func plaintextDeclinedRefusalWithoutProtoEndsTheRing() async throws {
        try await withRing { ring in
            Self.deliver(Self.line(ring, Self.inner(ring, reason: "declined", proto: nil), encrypted: false), from: Self.callee)
            #expect(await Self.waitEnded(ring, seconds: 6), "a plaintext voice_call_reject_v1 with no proto key must end the ring")
        }
    }

    /// Control, passes before and after the fix: the plaintext path with proto 4 already ends the ring.
    @Test @MainActor func plaintextProto4RefusalEndsTheRing() async throws {
        try await withRing { ring in
            Self.deliver(Self.line(ring, Self.inner(ring, reason: "declined", proto: 4), encrypted: false), from: Self.callee)
            #expect(await Self.waitEnded(ring, seconds: 6))
        }
    }

    /// A second identical refusal after the ring has ended changes nothing and ends nothing else.
    @Test @MainActor func duplicateRefusalEndsTheRingOnce() async throws {
        try await withRing { ring in
            let refusal = Self.line(ring, Self.inner(ring, reason: "declined"))
            Self.deliver(refusal, from: Self.callee)
            #expect(await Self.waitEnded(ring, seconds: 6))
            Self.deliver(refusal, from: Self.callee)
            await Self.settle(seconds: 1)
            #expect(Self.ended(ring))
        }
    }

    // MARK: - Negative cases: none of these may end the ring (must hold before and after the fix)

    @Test @MainActor func badOuterSignatureDoesNotEndTheRing() async throws {
        try await withRing { ring in
            // The envelope names the callee, but the signature is the stranger's.
            Self.deliver(Self.line(ring, Self.inner(ring), signer: Self.strangerKey), from: Self.callee)
            await Self.settle(seconds: 2.5)
            #expect(!Self.ended(ring))
        }
    }

    /// The self-proof for the outer check: the same line as `badOuterSignatureDoesNotEndTheRing`, with only the signer
    /// changed back to the callee. It must end the ring, so the rest of that line is valid.
    @Test @MainActor func wellSignedTwinOfTheBadOuterSignatureLineEndsTheRing() async throws {
        try await withRing { ring in
            Self.deliver(Self.line(ring, Self.inner(ring), signer: Self.calleeKey), from: Self.callee)
            #expect(await Self.waitEnded(ring, seconds: 6), "the callee-signed twin of the bad-signature line must end the ring")
        }
    }

    @Test @MainActor func envelopeFromNotTheSenderDoesNotEndTheRing() async throws {
        try await withRing { ring in
            // Signed by the stranger and naming the stranger, but delivered as a line from the callee.
            Self.deliver(Self.line(ring, Self.inner(ring), signer: Self.strangerKey, envelopeFrom: Self.stranger), from: Self.callee)
            await Self.settle(seconds: 2.5)
            #expect(!Self.ended(ring))
        }
    }

    @Test @MainActor func innerFromNotTheCalleeDoesNotEndTheRing() async throws {
        try await withRing { ring in
            Self.deliver(Self.line(ring, Self.inner(ring, from: Self.stranger)), from: Self.callee)
            await Self.settle(seconds: 2.5)
            #expect(!Self.ended(ring))
        }
    }

    @Test @MainActor func innerToNotTheLocalAccountDoesNotEndTheRing() async throws {
        try await withRing { ring in
            Self.deliver(Self.line(ring, Self.inner(ring, to: Self.stranger)), from: Self.callee)
            await Self.settle(seconds: 2.5)
            #expect(!Self.ended(ring))
        }
    }

    @Test @MainActor func wrongCallIdDoesNotEndTheRing() async throws {
        try await withRing { ring in
            Self.deliver(Self.line(ring, Self.inner(ring, callId: Self.hex32())), from: Self.callee)
            await Self.settle(seconds: 2.5)
            #expect(!Self.ended(ring))
        }
    }

    @Test @MainActor func wrongSessionIdDoesNotEndTheRing() async throws {
        try await withRing { ring in
            Self.deliver(Self.line(ring, Self.inner(ring, sessionId: Self.hex32())), from: Self.callee)
            await Self.settle(seconds: 2.5)
            #expect(!Self.ended(ring))
        }
    }

    @Test @MainActor func protoThreeRefusalDoesNotEndTheRing() async throws {
        try await withRing { ring in
            Self.deliver(Self.line(ring, Self.inner(ring, proto: 3)), from: Self.callee)
            await Self.settle(seconds: 2.5)
            #expect(!Self.ended(ring))
        }
    }

    @Test @MainActor func protoNullRefusalDoesNotEndTheRing() async throws {
        try await withRing { ring in
            Self.deliver(Self.line(ring, Self.inner(ring, proto: NSNull())), from: Self.callee)
            await Self.settle(seconds: 2.5)
            #expect(!Self.ended(ring))
        }
    }

    @Test @MainActor func protoStringRefusalDoesNotEndTheRing() async throws {
        try await withRing { ring in
            Self.deliver(Self.line(ring, Self.inner(ring, proto: "4")), from: Self.callee)
            await Self.settle(seconds: 2.5)
            #expect(!Self.ended(ring))
        }
    }

    @Test @MainActor func protoFiveRefusalDoesNotEndTheRing() async throws {
        try await withRing { ring in
            Self.deliver(Self.line(ring, Self.inner(ring, proto: 5)), from: Self.callee)
            await Self.settle(seconds: 2.5)
            #expect(!Self.ended(ring))
        }
    }

    /// A timeout is never relaxed: without proto 4 it does not end the ring.
    @Test @MainActor func timeoutWithoutProtoDoesNotEndTheRing() async throws {
        try await withRing { ring in
            let timeout = Self.inner(ring, type: "voice_call_timeout_v1", reason: "timeout", proto: nil)
            Self.deliver(Self.line(ring, timeout), from: Self.callee)
            await Self.settle(seconds: 2.5)
            #expect(!Self.ended(ring))
        }
    }

    @Test @MainActor func expiredRefusalDoesNotEndTheRing() async throws {
        try await withRing { ring in
            let past = Self.nowMs() - 600_000
            Self.deliver(Self.line(ring, Self.inner(ring, expiresAt: past, timestamp: past)), from: Self.callee)
            await Self.settle(seconds: 2.5)
            #expect(!Self.ended(ring))
        }
    }

    /// A ciphertext for another temporary key (not one of this call's cv or cV keys) cannot be opened here.
    @Test @MainActor func refusalForAnotherEphemeralKeyDoesNotEndTheRing() async throws {
        try await withRing { ring in
            let otherSid = Self.hex32()
            guard let other = Self.preparedKey(otherSid) else {
                Issue.record("the other temporary PGP key could not be prepared")
                return
            }
            defer { BeamioVoiceEphemeral.clear(sid: otherSid) }
            Self.deliver(Self.line(ring, Self.inner(ring), target: other), from: Self.callee)
            await Self.settle(seconds: 2.5)
            #expect(!Self.ended(ring))
        }
    }

    /// An ordinary encrypted chat message (not a refusal) from the callee leaves the ring as it is.
    @Test @MainActor func ordinaryChatCiphertextDoesNotDisturbTheRing() async throws {
        try await withRing { ring in
            let chat = Self.inner(ring, type: "chat_message_v1", reason: nil, proto: nil)
            Self.deliver(Self.line(ring, chat), from: Self.callee)
            await Self.settle(seconds: 2.5)
            #expect(!Self.ended(ring))
        }
    }

    /// The end path is identity-checked when the verification completes: a ring replaced while a refusal is being
    /// verified is not ended by that refusal, and the replacement stays owned.
    @Test @MainActor func refusalDoesNotEndARingReplacedDuringVerification() async throws {
        try await withRing { ring in
            Self.deliver(Self.line(ring, Self.inner(ring)), from: Self.callee)
            let host = VoiceV4HostCall.shared
            host.systemReset()
            let nextCv = Self.hex32()
            let nextCV = Self.hex32()
            let nextCallId = Self.hex32()
            let nextSessionId = Self.hex32()
            let nextBody = Self.offer(callId: nextCallId, sessionId: nextSessionId, cvSid: nextCv, cVSid: nextCV)
            host.pageReady(eoa: Self.local, emit: { _, _ in })
            #expect(host.retainOutgoing(["generation": Self.hex32(), "result": ["offer": nextBody]], reset: {}))
            await Self.settle(seconds: 3)
            #expect(host.owns(callId: nextCallId, sessionId: nextSessionId))
            #expect(!host.owns(callId: ring.callId, sessionId: ring.sessionId))
        }
    }

    // MARK: - Rule-level controls (pass before and after the fix)

    /// A connected call is never inspected for a refusal.
    @Test func connectedCallIsNotInspectedForRefusal() {
        #expect(!VoiceV4OutgoingRefusalRule.inspects(isCaller: true, active: true))
        #expect(VoiceV4OutgoingRefusalRule.inspects(isCaller: true, active: false))
        #expect(!VoiceV4OutgoingRefusalRule.inspects(isCaller: false, active: false))
    }

    @Test func refusalOnAConnectedCallIsNotAdmitted() {
        let inner: [String: Any] = [
            "type": "voice_call_reject_v1", "proto": 4, "reason": "declined",
            "callId": "a", "sessionId": "b", "from": "0x" + String(repeating: "3", count: 40),
            "to": "0x" + String(repeating: "1", count: 40),
        ]
        let call = (callId: "a", sessionId: "b", peer: "0x" + String(repeating: "3", count: 40),
                    local: "0x" + String(repeating: "1", count: 40), active: true)
        #expect(!VoiceV4OutgoingRefusalRule.admit(inner: inner, lineFrom: call.peer, call: call))
    }

    // MARK: - Outcome event: exactly one result event to the page, and no callEnded

    /// One action the host emitted toward the page, with the ids it carried, and whether the call was already ended
    /// (not owned, strictly ended) at the moment of emission.
    struct OutcomeEvent: Equatable {
        let action: String
        let callId: String
        let sessionId: String
    }

    /// Records the page-bound events. Both the result path and the legacy callEnded path reach the page through the same
    /// bridge, so one recorder sees every event the host emits.
    final class OutcomeLog {
        var events: [OutcomeEvent] = []
        var endedAtEmit: [Bool] = []
        var actions: [String] { events.map(\.action) }
    }

    /// Installs the recording bridge for one case and clears it at the end.
    private func withOutcomeLog(_ body: (OutcomeLog) async throws -> Void) async throws {
        let log = OutcomeLog()
        BeamioVoipIncomingBootstrap.shared.setWebBridge { action, callId, sessionId in
            log.events.append(OutcomeEvent(action: action, callId: callId, sessionId: sessionId))
            log.endedAtEmit.append(
                !VoiceV4HostCall.shared.owns(callId: callId, sessionId: sessionId)
                && BeamioNativeVoiceSignaling.wasStrictEnded(callId: callId, sessionId: sessionId)
            )
        }
        defer { BeamioVoipIncomingBootstrap.shared.setWebBridge(nil) }
        try await body(log)
    }

    /// RED before the fix: the refusal emits callEnded through the legacy path, not the outcome event.
    @Test @MainActor func encryptedDeclinedEmitsOnlyCallRejected() async throws {
        try await withOutcomeLog { log in
            try await withRing { ring in
                Self.deliver(Self.line(ring, Self.inner(ring, reason: "declined")), from: Self.callee)
                #expect(await Self.waitEnded(ring, seconds: 6))
                #expect(log.actions == ["callRejected"], "a declined refusal must emit exactly one callRejected and no callEnded, got \(log.actions)")
                #expect(log.events.first?.callId == ring.callId && log.events.first?.sessionId == ring.sessionId,
                        "the outcome event must carry this call's own callId and sessionId")
                #expect(log.endedAtEmit == [true], "the call must already be ended and marked when the event is emitted")
            }
        }
    }

    /// RED before the fix: a busy refusal must emit callBusy, not callEnded.
    @Test @MainActor func encryptedBusyEmitsOnlyCallBusy() async throws {
        try await withOutcomeLog { log in
            try await withRing { ring in
                Self.deliver(Self.line(ring, Self.inner(ring, reason: "busy")), from: Self.callee)
                #expect(await Self.waitEnded(ring, seconds: 6))
                #expect(log.actions == ["callBusy"], "a busy refusal must emit exactly one callBusy, got \(log.actions)")
            }
        }
    }

    /// RED before the fix: a timeout from the callee must emit callTimedOut, not callEnded.
    @Test @MainActor func encryptedTimeoutEmitsOnlyCallTimedOut() async throws {
        try await withOutcomeLog { log in
            try await withRing { ring in
                let timeout = Self.inner(ring, type: "voice_call_timeout_v1", reason: "timeout")
                Self.deliver(Self.line(ring, timeout), from: Self.callee)
                #expect(await Self.waitEnded(ring, seconds: 6))
                #expect(log.actions == ["callTimedOut"], "a timeout must emit exactly one callTimedOut, got \(log.actions)")
            }
        }
    }

    /// RED before the fix: a plaintext declined refusal with proto 4 emits callRejected.
    @Test @MainActor func plaintextProto4DeclinedEmitsCallRejected() async throws {
        try await withOutcomeLog { log in
            try await withRing { ring in
                Self.deliver(Self.line(ring, Self.inner(ring, reason: "declined", proto: 4), encrypted: false), from: Self.callee)
                #expect(await Self.waitEnded(ring, seconds: 6))
                #expect(log.actions == ["callRejected"], "a plaintext proto 4 refusal must emit exactly one callRejected, got \(log.actions)")
            }
        }
    }

    /// RED before the fix: an identical second refusal after the ring has ended emits nothing further.
    @Test @MainActor func duplicateRefusalEmitsOneOutcomeEvent() async throws {
        try await withOutcomeLog { log in
            try await withRing { ring in
                let refusal = Self.line(ring, Self.inner(ring, reason: "declined"))
                Self.deliver(refusal, from: Self.callee)
                #expect(await Self.waitEnded(ring, seconds: 6))
                Self.deliver(refusal, from: Self.callee)
                await Self.settle(seconds: 1)
                #expect(log.actions == ["callRejected"], "a duplicate refusal must not emit a second event, got \(log.actions)")
            }
        }
    }

    /// Negative controls, passing before and after the fix: none of these lines may emit an outcome event or end the ring.
    @Test @MainActor func refusalsThatAreNotAdmittedEmitNoOutcomeEvent() async throws {
        try await withOutcomeLog { log in
            try await withRing { ring in
                Self.deliver(Self.line(ring, Self.inner(ring, reason: "declined"), signer: Self.strangerKey), from: Self.callee)
                Self.deliver(Self.line(ring, Self.inner(ring, reason: "declined"), envelopeFrom: Self.stranger), from: Self.callee)
                Self.deliver(Self.line(ring, Self.inner(ring, reason: "declined", from: Self.stranger)), from: Self.callee)
                Self.deliver(Self.line(ring, Self.inner(ring, reason: "declined", to: Self.stranger)), from: Self.callee)
                Self.deliver(Self.line(ring, Self.inner(ring, reason: "declined", callId: Self.hex32())), from: Self.callee)
                Self.deliver(Self.line(ring, Self.inner(ring, reason: "declined", sessionId: Self.hex32())), from: Self.callee)
                Self.deliver(Self.line(ring, Self.inner(ring, reason: "declined", proto: 3)), from: Self.callee)
                Self.deliver(Self.line(ring, Self.inner(ring, reason: "declined", proto: 5)), from: Self.callee)
                Self.deliver(Self.line(ring, Self.inner(ring, reason: "declined", proto: NSNull())), from: Self.callee)
                Self.deliver(Self.line(ring, Self.inner(ring, type: "voice_call_timeout_v1", reason: "timeout", proto: nil)), from: Self.callee)
                Self.deliver(Self.line(ring, Self.inner(ring, reason: "declined", expiresAt: 1)), from: Self.callee)
                await Self.settle(seconds: 2.5)
                #expect(log.events.isEmpty, "no rejected refusal may emit an outcome event or callEnded, got \(log.actions)")
                #expect(!Self.ended(ring), "no rejected refusal may end the ring")
            }
        }
    }

    /// A refusal arriving after the local end has already torn the call down emits no outcome event.
    @Test @MainActor func refusalAfterLocalEndEmitsNoOutcomeEvent() async throws {
        try await withOutcomeLog { log in
            try await withRing { ring in
                VoiceV4HostCall.shared.systemReset()
                log.events.removeAll()
                Self.deliver(Self.line(ring, Self.inner(ring, reason: "declined")), from: Self.callee)
                await Self.settle(seconds: 2)
                #expect(log.events.isEmpty, "a refusal after the local end must not emit an outcome event, got \(log.actions)")
            }
        }
    }

    // MARK: - Clear order: the system call ends and the own offer is cleared before the outcome event

    /// The steps a private host takes on its way out of an admitted refusal, in order.
    final class OrderLog {
        var steps: [String] = []
    }

    /// A ring on a private host whose system calls, own-offer reset and page event are recorded in order. The shared host
    /// keeps the product CallKit stand-in, so the order is observed here with the same product code.
    private func withRecordingRing(_ body: (OrderLog, Ring, VoiceV4HostCall) async throws -> Void) async throws {
        let callId = Self.hex32()
        let sessionId = Self.hex32()
        let cvSid = Self.hex32()
        let cVSid = Self.hex32()
        let log = OrderLog()
        let io = VoiceV4HostCall.SystemIO(
            hasCall: { false },
            isRinging: { _, _ in false },
            report: { _, _, done in done(nil) },
            start: { _, _, _ in },
            connected: { _, _, _ in },
            closeSurface: { _ in log.steps.append("closeSurface") },
            deactivateAudio: { },
            end: { _, _ in log.steps.append("end") },
            legacyEnded: { _, _ in log.steps.append("legacyEnded") },
            outcomeEvent: { action, _, _ in log.steps.append("event:" + action) },
            mediaReceived: { _, _ in }
        )
        try await VoiceHostPointerGate.run {
            let savedAccount = BeamioNativeAccountPointer.get()
            try await VoiceV4FixtureGuardian.withInstalledAsync {
                BeamioNativeAccountPointer.set(Self.local)
                BeamioNativeAccountPointer.acceptRun(Self.local)
                let host = VoiceV4HostCall(verification: CashTrees_iOSApp.voiceV4Verification, system: io)
                defer {
                    host.systemReset()
                    BeamioNativeAccountPointer.dropRun()
                    if savedAccount.isEmpty { BeamioNativeAccountPointer.clear() }
                    else { BeamioNativeAccountPointer.set(savedAccount) }
                    BeamioVoiceEphemeral.clear(sid: cvSid)
                    BeamioVoiceEphemeral.clear(sid: cVSid)
                }
                try await Task.sleep(for: .seconds(1))
                try #require(await TestSupportSdkState.requireVerificationHost())
                guard let key = Self.preparedKey(cvSid) else {
                    Issue.record("the caller temporary PGP key could not be prepared")
                    return
                }
                let ring = Ring(callId: callId, sessionId: sessionId, cvSid: cvSid, cVSid: cVSid,
                                cvArmor: key.armor, cvFpr: key.fpr)
                host.pageReady(eoa: Self.local, emit: { _, _ in })
                let offerBody = Self.offer(callId: callId, sessionId: sessionId, cvSid: cvSid, cVSid: cVSid)
                #expect(host.retainOutgoing(["generation": Self.hex32(), "result": ["offer": offerBody]],
                                            reset: { log.steps.append("clearOwnOffer") }))
                try #require(host.owns(callId: callId, sessionId: sessionId))
                try await body(log, ring, host)
            }
        }
    }

    /// Passes on the fixed code: the event follows the system end and the own-offer clear, and the clear runs exactly once.
    /// Negative control: with the event moved ahead of the clear, this case must go red.
    @Test @MainActor func outcomeEventComesAfterSystemEndAndOwnOfferClearOnce() async throws {
        try await withRecordingRing { log, ring, host in
            host.peerRefusedOutgoing(line: Self.line(ring, Self.inner(ring, reason: "declined")), from: Self.callee)
            #expect(log.steps == ["closeSurface", "end", "clearOwnOffer", "event:callRejected"],
                    "the order must be system end, then own-offer clear, then the single outcome event, got \(log.steps)")
            #expect(log.steps.filter { $0 == "clearOwnOffer" }.count == 1, "the own offer must be cleared exactly once")
            #expect(!log.steps.contains("legacyEnded"), "no callEnded may follow the outcome event")
        }
    }
}
