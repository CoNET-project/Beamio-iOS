import Foundation
import Testing
@testable import CashTrees_iOS

/// A late-arriving voice offer must not be applied to an ended call, and a late result after the wait is dropped.
/// Synthetic values only (placeholder addresses, a placeholder tag, no key material).
/// CallKit / nowMs test seams were removed from the product; this suite only uses production APIs.
@Suite(.serialized)
struct LateOfferGuardTests {
    private let callId = "push-call-0001"
    private let sessionId = "push-session-0001-synthetic"

    private func answerableOffer(callId id: String? = nil, sessionId sid: String? = nil) -> BeamioVoiceOfferIdentity.Resolved {
        BeamioVoiceOfferIdentity.Resolved(
            callerEoa: "0x2222222222222222222222222222222222222222",
            beamioTag: "@synthetic",
            shortAddress: "0x2222…2222",
            callId: id ?? callId,
            sessionId: sid ?? sessionId,
            to: "0x1111111111111111111111111111111111111111",
            proto: 3,
            callerPgpArmored: "-----BEGIN PGP PUBLIC KEY BLOCK-----",
            callerRouteArmored: "-----BEGIN PGP PUBLIC KEY BLOCK-----",
            signedExpiresAtMs: Date().timeIntervalSince1970 * 1000 + 600_000
        )
    }

    /// A test-unique push callId, so the process-wide stores never mix two cases.
    private func uniqueCallId(_ label: String) -> String {
        "push-live-\(label)-\(UUID().uuidString.prefix(8))"
    }

    /// A test-unique session id, so the ended-marker store never mixes two cases either.
    private func uniqueSessionId(_ label: String) -> String {
        "push-live-session-\(label)-\(UUID().uuidString.prefix(8))"
    }

    @Test func endedCallDropsALateOffer() {
        let id = uniqueCallId("ended")
        let sid = uniqueSessionId("ended")
        BeamioNativeVoiceSignaling.markLocallyEnded(callId: id, sessionId: sid)
        #expect(BeamioNativeVoiceSignaling.isCallStillLive(callId: id, sessionId: sid) == false)
        #expect(BeamioNativeVoiceSignaling.shouldApplyLateOffer(answerableOffer(callId: id, sessionId: sid), callId: id, sessionId: sid) == false)
    }

    @Test func liveCallAppliesALateAnswerableOffer() {
        let id = uniqueCallId("live")
        let sid = uniqueSessionId("live")
        #expect(BeamioNativeVoiceSignaling.shouldApplyLateOffer(answerableOffer(callId: id, sessionId: sid), callId: id, sessionId: sid) == true)
    }

    @Test func aNonAnswerableOfferIsNotAppliedEvenIfLive() {
        let id = uniqueCallId("nonanswerable")
        let sid = uniqueSessionId("nonanswerable")
        var offer = answerableOffer(callId: id, sessionId: sid)
        offer.proto = 2
        #expect(BeamioNativeVoiceSignaling.shouldApplyLateOffer(offer, callId: id, sessionId: sid) == false)
    }

    @Test func aResultDeliveredAfterTheWaitIsDropped() {
        let box = BeamioNativeVoiceSignaling.OfferWaitBox()
        #expect(box.finish() == nil)
        box.deliver(answerableOffer())
        #expect(box.finish() == nil)
    }

    @Test func aResultDeliveredBeforeTheWaitEndsIsKept() {
        let box = BeamioNativeVoiceSignaling.OfferWaitBox()
        box.deliver(answerableOffer())
        #expect(box.finish()?.callId == callId)
    }
}
