import Testing
@testable import CashTrees_iOS

/// Once-per-call start order for call audio. Pure state, no AVAudioSession or engine.
@Suite struct VoiceV4AudioStartGateTests {
    /// Calls claimStart and returns its result, so each #expect reads a plain value.
    private func claim(_ gate: inout VoiceV4AudioStartGate, callActive: Bool = true) -> Bool {
        gate.claimStart(callActive: callActive)
    }

    @Test func inAppAnswerFirstThenCallKitStartsOnce() {
        var gate = VoiceV4AudioStartGate()
        gate.callBegan()
        gate.sessionActivated()                       // in-app foreground answer
        let first = claim(&gate)                      // engine starts when media is active
        #expect(first)
        gate.sessionActivated()                       // CallKit didActivate arrives later
        let second = claim(&gate)
        #expect(!second)                              // no second start
    }

    @Test func callKitFirstThenInAppAnswerStartsOnce() {
        var gate = VoiceV4AudioStartGate()
        gate.callBegan()
        gate.sessionActivated()                       // CallKit didActivate
        let beforeActive = claim(&gate, callActive: false)
        #expect(!beforeActive)                        // call not active yet: nothing starts
        let whenActive = claim(&gate)
        #expect(whenActive)
        gate.sessionActivated()                       // in-app answer activates again
        let again = claim(&gate)
        #expect(!again)
    }

    @Test func repeatedTriggersStartOnlyOnce() {
        var gate = VoiceV4AudioStartGate()
        gate.callBegan()
        gate.sessionActivated()
        var starts = 0
        for _ in 0..<5 where claim(&gate) { starts += 1 }
        gate.sessionActivated()
        gate.sessionActivated()
        for _ in 0..<5 where claim(&gate) { starts += 1 }
        #expect(starts == 1)
    }

    @Test func noStartWithoutAnActivatedSession() {
        var gate = VoiceV4AudioStartGate()
        gate.callBegan()
        let unactivated = claim(&gate)
        #expect(!unactivated)
    }

    @Test func nextCallStartsAfterEndAndReset() {
        var gate = VoiceV4AudioStartGate()
        gate.callBegan()
        gate.sessionActivated()
        let firstCall = claim(&gate)
        #expect(firstCall)
        gate.callEnded()
        #expect(!gate.sessionActive)
        let afterEnd = claim(&gate)
        #expect(!afterEnd)                            // ended: no start, even with the session flag set
        gate.sessionActivated()
        let lateActivation = claim(&gate)
        #expect(!lateActivation)
        gate.callBegan()                              // next call
        gate.sessionActivated()
        let nextCall = claim(&gate)
        #expect(nextCall)
    }

    @Test func endRacingStartLeavesNoRunningEngine() {
        var gate = VoiceV4AudioStartGate()
        gate.callBegan()
        gate.sessionActivated()
        let claimedBeforeEnd = claim(&gate)
        #expect(claimedBeforeEnd)                    // start claimed, engine would run
        gate.callEnded()                              // hang-up lands before the engine work is observed
        let racing = claim(&gate)
        #expect(!racing)                              // a racing start after the end is refused
        #expect(gate.ended)
    }

    @Test func deactivationAllowsARestartWithinTheSameCall() {
        var gate = VoiceV4AudioStartGate()
        gate.callBegan()
        gate.sessionActivated()
        let initial = claim(&gate)
        #expect(initial)
        gate.sessionDeactivated()                     // CallKit interruption: audio stopped
        gate.sessionActivated()
        let restarted = claim(&gate)
        #expect(restarted)                            // reactivated: restart is allowed
    }
}

/// Who activates and who releases the call session. Pure decisions.
@Suite struct VoiceV4InAppAudioPolicyTests {
    @Test func callKitAnsweredCallNeverActivatesInApp() {
        let decision = VoiceV4InAppAudioPolicy.shouldActivateInApp(answeredByCallKit: true, sessionActive: false)
        #expect(!decision)
    }

    @Test func inAppAnswerActivatesWhenNoSessionYet() {
        let decision = VoiceV4InAppAudioPolicy.shouldActivateInApp(answeredByCallKit: false, sessionActive: false)
        #expect(decision)
    }

    @Test func inAppAnswerDoesNotActivateAgainAfterDidActivate() {
        let decision = VoiceV4InAppAudioPolicy.shouldActivateInApp(answeredByCallKit: false, sessionActive: true)
        #expect(!decision)
    }

    @Test func onlyTheAppActivatedSessionIsReleasedByTheApp() {
        #expect(VoiceV4InAppAudioPolicy.shouldReleaseOwnSession(appActivated: true))
        #expect(!VoiceV4InAppAudioPolicy.shouldReleaseOwnSession(appActivated: false))
    }
}
