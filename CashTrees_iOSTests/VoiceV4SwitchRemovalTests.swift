import Foundation
import Testing
@testable import ConetChatSDK
@testable import CashTrees_iOS

/// Coverage for the Voice V4 switch removal. The page gate is gone, so these cases pin the
/// behaviour that now carries the safety: the fetched-offer account binding (r7-r3 T1, T2, T5,
/// T6, T15), the audio activation after a legacy call (T14), the ready event and its failure paths.
@Suite(.serialized)
struct VoiceV4SwitchRemovalTests {
    private static let accountA = "0x" + String(repeating: "a", count: 40)
    private static let accountB = "0x" + String(repeating: "b", count: 40)
    private static let accountC = "0x" + String(repeating: "c", count: 40)
    private static let callId = String(repeating: "1", count: 32)
    private static let sessionId = String(repeating: "2", count: 32)

    /// The account pointer is shared by every suite in the process. Set it for one case and restore it after.
    /// The whole case runs inside `VoiceHostPointerGate`, so it never overlaps a case of another gated suite.
    private func withPointer(_ eoa: String?, _ body: () throws -> Void) async rethrows {
        try await VoiceHostPointerGate.run {
            let saved = BeamioNativeAccountPointer.get()
            if let eoa { BeamioNativeAccountPointer.set(eoa) } else { BeamioNativeAccountPointer.clear() }
            defer {
                if saved.isEmpty { BeamioNativeAccountPointer.clear() } else { BeamioNativeAccountPointer.set(saved) }
            }
            try body()
        }
    }

    private static func offer(to: String, callId: String = callId, sessionId: String = sessionId) -> [String: Any] {
        ["type": "voice_call_offer_v1", "proto": 4, "from": accountB, "to": to,
         "callId": callId, "sessionId": sessionId]
    }

    private static func stubSystem() -> VoiceV4HostCall.SystemIO {
        VoiceV4HostCall.SystemIO(
            hasCall: { false }, isRinging: { _, _ in false },
            report: { _, _, done in done(nil) },
            start: { _, _, _ in }, connected: { _, _, _ in },
            closeSurface: { _ in }, deactivateAudio: {}, end: { _, _ in },
            legacyEnded: { _, _ in }, mediaReceived: { _, _ in })
    }

    // MARK: - Fetched offer account binding (predicate level)

    @Test func fetchedOfferIsAcceptedOnlyForTheDecryptingCurrentAccount() async {
        await withPointer(Self.accountA) {
            // Positive control: the offer targets the current account and the account that decrypted it.
            #expect(VoiceV4HostCall.fetchedOfferTargetsDecryptAccount(Self.offer(to: Self.accountA),
                callId: Self.callId, sessionId: Self.sessionId, decryptEoa: Self.accountA))
        }
    }

    @Test func fetchedOfferTargetingAnotherAccountIsRefused() async {
        // T1: offer.to is not the current account, even when the decrypting account matches it.
        await withPointer(Self.accountA) {
            #expect(!VoiceV4HostCall.fetchedOfferTargetsDecryptAccount(Self.offer(to: Self.accountB),
                callId: Self.callId, sessionId: Self.sessionId, decryptEoa: Self.accountB))
        }
    }

    @Test func fetchedOfferWithMismatchedCallOrSessionIsRefused() async {
        // T2: the callId or sessionId of the fetched offer differs from the request.
        await withPointer(Self.accountA) {
            let otherCall = String(repeating: "3", count: 32)
            #expect(!VoiceV4HostCall.fetchedOfferTargetsDecryptAccount(Self.offer(to: Self.accountA, callId: otherCall),
                callId: Self.callId, sessionId: Self.sessionId, decryptEoa: Self.accountA))
            #expect(!VoiceV4HostCall.fetchedOfferTargetsDecryptAccount(Self.offer(to: Self.accountA, sessionId: otherCall),
                callId: Self.callId, sessionId: Self.sessionId, decryptEoa: Self.accountA))
        }
    }

    @Test func fetchedOfferDecryptedByAnotherAccountIsRefused() async {
        // T5: the decrypting account (secrets.eoa) differs from offer.to, although offer.to is current.
        await withPointer(Self.accountA) {
            #expect(!VoiceV4HostCall.fetchedOfferTargetsDecryptAccount(Self.offer(to: Self.accountA),
                callId: Self.callId, sessionId: Self.sessionId, decryptEoa: Self.accountB))
        }
    }

    @Test func fetchedOfferAfterAnAccountSwitchDuringFetchIsRefused() async {
        // T6: loaded for A, but the pointer moved to C before the offer came back.
        await withPointer(Self.accountC) {
            #expect(!VoiceV4HostCall.fetchedOfferTargetsDecryptAccount(Self.offer(to: Self.accountA),
                callId: Self.callId, sessionId: Self.sessionId, decryptEoa: Self.accountA))
        }
    }

    @Test func fetchedOfferWithUppercaseTargetComparesLowercasedButAddressStaysStrict() async {
        // T15: the predicate compares lowercased values. The ring is still refused later, because
        // retainIncoming keeps the raw `to` and OfferV4Verifier.address accepts lowercase hex only.
        let upper = "0x" + String(repeating: "A", count: 40)
        await withPointer(Self.accountA) {
            #expect(VoiceV4HostCall.fetchedOfferTargetsDecryptAccount(Self.offer(to: upper),
                callId: Self.callId, sessionId: Self.sessionId, decryptEoa: Self.accountA))
            #expect(!OfferV4Verifier.address(upper))
        }
    }

    // MARK: - Ready event after the page gate

    @Test func readyEventIsEmittedOnlyForTheCurrentAccount() async {
        await withPointer(Self.accountA) {
            let host = VoiceV4HostCall(verification: VoiceV4FixtureGuardian.verification, system: Self.stubSystem(), audio: Self.stubAudio().audio)
            var events: [[String: Any]] = []
            host.pageReady(eoa: Self.accountA) { event, _ in events.append(event) }
            #expect(events.count == 1)
            #expect(events.first?["action"] as? String == "voiceV4NativeReady")
            #expect(events.first?["eoa"] as? String == Self.accountA)
            #expect(events.first?["ready"] as? Bool == true)
            #expect(host.runtimeReady(eoa: Self.accountA))

            // Not the current account: nothing is emitted and no runtime is granted.
            host.pageReady(eoa: Self.accountB) { event, _ in events.append(event) }
            #expect(events.count == 1)
            #expect(!host.runtimeReady(eoa: Self.accountB))
        }
    }

    @Test func switchingAccountsEmitsNotReadyForThePreviousAccount() async {
        await withPointer(Self.accountA) {
            let host = VoiceV4HostCall(verification: VoiceV4FixtureGuardian.verification, system: Self.stubSystem(), audio: Self.stubAudio().audio)
            var events: [[String: Any]] = []
            host.pageReady(eoa: Self.accountA) { event, _ in events.append(event) }
            BeamioNativeAccountPointer.set(Self.accountB)
            host.pageReady(eoa: Self.accountB) { event, _ in events.append(event) }
            #expect(events.count == 3)
            #expect(events[1]["eoa"] as? String == Self.accountA)
            #expect(events[1]["ready"] as? Bool == false)
            #expect(events[2]["eoa"] as? String == Self.accountB)
            #expect(events[2]["ready"] as? Bool == true)
            #expect(!host.runtimeReady(eoa: Self.accountA))
            #expect(host.runtimeReady(eoa: Self.accountB))
        }
    }

    // MARK: - Audio after a legacy call (T14, regression only)

    @Test func audioActivationWithoutAV4CallStartsNoCapture() async {
        await withPointer(Self.accountA) {
            let stub = Self.stubAudio()
            let host = VoiceV4HostCall(verification: VoiceV4FixtureGuardian.verification, system: Self.stubSystem(), audio: stub.audio)
            // A legacy call activates and deactivates the CallKit session. No V4 call exists, so no capture starts.
            host.audioActive(true)
            #expect(stub.counts().started == 0)
            host.audioActive(false)
            #expect(stub.counts().stopped == 1)
            host.audioActive(true)
            #expect(stub.counts().started == 0)
        }
    }

    // MARK: - Failure paths before the native host can act

    @Test func ephemeralBridgeRefusesWithoutAnAccountBeforeAnyKeyIsMade() async {
        await withPointer(nil) {
            var acks: [[String: Any]] = []
            VoiceV4EphemeralBridge().prepare(["reqId": 7, "sid": Self.sessionId, "role": "caller", "needPgp": true]) {
                acks.append($0)
            }
            #expect(acks.count == 1)
            #expect(acks.first?["ok"] as? Bool == false)
            #expect(acks.first?["error"] as? String == "bad_request")
        }
    }

    @Test func offerIssuanceRefusesWhenTheRuntimeIsNotReady() async {
        await withPointer(Self.accountA) {
            var acks: [[String: Any]] = []
            // Dummy relays: early guard fails on runtimeReady before armor is judged.
            let relays = (BeamioVoiceV3.Relay(domain: "NODE-1", ip: "10.0.0.1", armor: "armor-1"),
                          BeamioVoiceV3.Relay(domain: "NODE-2", ip: "10.0.0.2", armor: "armor-2"))
            VoiceV4HostOfferFactory(ledger: VoiceV4OfferLedger(verification: VoiceV4FixtureGuardian.verification),
                verification: VoiceV4FixtureGuardian.verification).create(to: Self.accountB, eoa: Self.accountA,
                reqId: 9, relays: relays, runtimeReady: { false }) { acks.append($0) }
            #expect(acks.count == 1)
            #expect(acks.first?["ok"] as? Bool == false)
            #expect(acks.first?["error"] as? String == "not_ready")
        }
    }

    @Test func offerIssuanceRefusesASelfCallBeforeAnyKeyIsMade() async {
        await withPointer(Self.accountA) {
            var acks: [[String: Any]] = []
            let relays = (BeamioVoiceV3.Relay(domain: "NODE-1", ip: "10.0.0.1", armor: "armor-1"),
                          BeamioVoiceV3.Relay(domain: "NODE-2", ip: "10.0.0.2", armor: "armor-2"))
            VoiceV4HostOfferFactory(ledger: VoiceV4OfferLedger(verification: VoiceV4FixtureGuardian.verification),
                verification: VoiceV4FixtureGuardian.verification).create(to: Self.accountA, eoa: Self.accountA,
                reqId: 10, relays: relays, runtimeReady: { true }) { acks.append($0) }
            #expect(acks.count == 1)
            #expect(acks.first?["error"] as? String == "not_ready")
        }
    }

    // MARK: - Stubs

    /// Records the device audio calls without touching a microphone or the audio session.
    private final class AudioStub {
        var started = 0
        var stopped = 0
        var audio: VoiceV4HostCall.AudioIO {
            VoiceV4HostCall.AudioIO(start: { _ in self.started += 1 }, stop: { self.stopped += 1 },
                setMuted: { _ in }, play: { _ in })
        }
        func counts() -> (started: Int, stopped: Int) { (started, stopped) }
    }

    private static func stubAudio() -> AudioStub { AudioStub() }
}
