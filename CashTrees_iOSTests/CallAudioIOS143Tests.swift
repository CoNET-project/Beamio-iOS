import Foundation
import XCTest
@testable import CashTrees_iOS

/// Targeted tests for call audio in iOS 1.5.8 (143):
/// - ringback only for the user's own dial (an incoming call waiting for media stays silent);
/// - an idle video listen is stale-eligible only while actual video frames arrived recently;
/// - edge and once-per-call dedupe for the diagnostic points;
/// - system audio deactivates at hang-up when CallKit activated it before the call started.
@MainActor
final class CallAudioIOS143Tests: XCTestCase {

    // MARK: ringback gate

    func testIncomingAwaitingMediaDoesNotPlayRingbackOnDidActivate() {
        let model = BeamioInCallScreenModel.shared
        let tone = BeamioCallTonePlayer.shared
        model.begin(callId: "ios143-incoming-call", sessionId: "ios143-incoming-session", tag: "", address: "",
                    awaitingMedia: true)
        defer {
            tone.callAudioDidDeactivate()
            model.end(callId: "ios143-incoming-call")
        }
        tone.callAudioDidActivate()
        XCTAssertFalse(tone.isRingbackPlaying,
                       "an incoming call waiting for media must not play ringback on didActivate")
    }

    func testOutgoingDialPlaysRingbackOnDidActivate() {
        let model = BeamioInCallScreenModel.shared
        let tone = BeamioCallTonePlayer.shared
        model.beginOutgoing(callId: "ios143-outgoing-call", sessionId: "ios143-outgoing-session", address: "")
        defer {
            tone.callAudioDidDeactivate()
            model.end(callId: "ios143-outgoing-call")
        }
        tone.callAudioDidActivate()
        XCTAssertTrue(tone.isRingbackPlaying, "an outgoing dial keeps ringback on didActivate")
    }

    // MARK: idle video listen (eV / cV) stale eligibility, condition = actual video frame arrival time

    private let t0: Int64 = 1_000_000

    /// (c) A call that never showed video: the idle video listen is not eligible; voice listens are unchanged.
    func testCallWithoutVideoNeverReopensIdleVideoListen() {
        XCTAssertFalse(VoiceV4RelayTransport.staleReopenEligible(channel: "eV", lastVideoFrameMs: nil, nowMs: t0))
        XCTAssertFalse(VoiceV4RelayTransport.staleReopenEligible(channel: "cV", lastVideoFrameMs: nil, nowMs: t0 + 60_000))
        XCTAssertTrue(VoiceV4RelayTransport.staleReopenEligible(channel: "ev", lastVideoFrameMs: nil, nowMs: t0),
                      "voice listen ev keeps its stale reopen")
        XCTAssertTrue(VoiceV4RelayTransport.staleReopenEligible(channel: "cv", lastVideoFrameMs: nil, nowMs: t0),
                      "voice listen cv keeps its stale reopen")
    }

    /// (a) Video was on and then off: once no video frame has arrived within the live window, the video listen
    /// is not eligible, so a voice-only stage does not reopen it.
    func testVideoOffThenVoiceOnlyStageDoesNotReopenVideoListen() {
        let lastVideo = t0
        let window = VoiceV4RelayTransport.videoLiveWindowMs
        XCTAssertFalse(VoiceV4RelayTransport.staleReopenEligible(channel: "eV", lastVideoFrameMs: lastVideo,
                                                                  nowMs: lastVideo + window),
                       "after the live window the idle eV is not eligible")
        XCTAssertFalse(VoiceV4RelayTransport.staleReopenEligible(channel: "eV", lastVideoFrameMs: lastVideo,
                                                                  nowMs: lastVideo + window + 60_000))
        XCTAssertFalse(VoiceV4RelayTransport.staleReopenEligible(channel: "cV", lastVideoFrameMs: lastVideo,
                                                                  nowMs: lastVideo + window + 1))
    }

    /// (b) New video frames after a video-off stage: the video listen is eligible again with the original rule;
    /// while video frames are live the stale reopen of the video listen is kept.
    func testNewVideoFramesRestoreOriginalEligibility() {
        let newVideo = t0 + 300_000
        XCTAssertTrue(VoiceV4RelayTransport.staleReopenEligible(channel: "eV", lastVideoFrameMs: newVideo,
                                                                 nowMs: newVideo + 1_000),
                      "a fresh video frame restores eligibility of the video listen")
        XCTAssertTrue(VoiceV4RelayTransport.staleReopenEligible(channel: "cV", lastVideoFrameMs: newVideo,
                                                                 nowMs: newVideo),
                      "a live video call keeps the stale reopen of cV")
        XCTAssertTrue(VoiceV4RelayTransport.isVideoChannel("eV"))
        XCTAssertTrue(VoiceV4RelayTransport.isVideoChannel("cV"))
        XCTAssertFalse(VoiceV4RelayTransport.isVideoChannel("ev"))
        XCTAssertFalse(VoiceV4RelayTransport.isVideoChannel("cv"))
    }

    // MARK: diagnostics: edge and once-per-call dedupe

    func testSilenceEdgeFiresOncePerRunAndRearms() {
        var latch = VoiceV4EdgeLatch()
        XCTAssertFalse(latch.rise(false))
        XCTAssertTrue(latch.rise(true), "the first tick of a silent run fires once")
        XCTAssertFalse(latch.rise(true), "continuous silence must not fire again")
        XCTAssertFalse(latch.rise(true))
        XCTAssertFalse(latch.rise(false), "hearing the peer again re-arms the edge")
        XCTAssertTrue(latch.rise(true), "a later silent run fires once more")
    }

    func testOnceKeysAreFirstTimeOnly() {
        var once = VoiceV4OnceKeys()
        XCTAssertTrue(once.first("ev#1"))
        XCTAssertFalse(once.first("ev#1"), "the same channel and attempt is logged once")
        XCTAssertTrue(once.first("ev#2"))
    }

    // MARK: deactivate at hang-up

    func testDeactivateConditionCoversActivatedBeforeStart() {
        XCTAssertTrue(VoiceV4InAppAudioPolicy.shouldDeactivateSystemAudio(started: false, sessionActive: true),
                      "CallKit activated the session before call.started; hang-up must deactivate")
        XCTAssertTrue(VoiceV4InAppAudioPolicy.shouldDeactivateSystemAudio(started: true, sessionActive: false),
                      "a started call still deactivates as before")
        XCTAssertFalse(VoiceV4InAppAudioPolicy.shouldDeactivateSystemAudio(started: false, sessionActive: false),
                       "no session and no start: nothing to deactivate")
    }
}
