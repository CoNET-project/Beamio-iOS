import Foundation
import Testing
@testable import CashTrees_iOS
@testable import ConetChatSDK

/// Shell side of the caller key verdict: a verdict that does not pass closes the ringing call silently, at most once per call.
/// Driven through `BeamioCallKeyVerdictClose.handle` with a recording end, and through the install point of the observer.
@Suite(.serialized)
struct CallKeyVerdictCloseTests {
    /// Records each end request, in order.
    private final class Probe {
        var ended: [(callId: String, sessionId: String)] = []
        var result = true

        func end(_ callId: String, _ sessionId: String) -> Bool {
            ended.append((callId: callId, sessionId: sessionId))
            return result
        }
    }

    @Test func callKeyVerdict_denyMismatchClosesRingingCall() {
        let probe = Probe()
        BeamioCallKeyVerdictClose.handle(callId: "c-deny", sessionId: "s-deny", verdict: "deny_mismatch", end: probe.end)
        #expect(probe.ended.count == 1)
        #expect(probe.ended.first?.callId == "c-deny")
        #expect(probe.ended.first?.sessionId == "s-deny")
    }

    @Test func callKeyVerdict_unconfirmedClosesRingingCall() {
        let probe = Probe()
        BeamioCallKeyVerdictClose.handle(callId: "c-unconfirmed", sessionId: "s-unconfirmed", verdict: "unconfirmed", end: probe.end)
        #expect(probe.ended.count == 1)
        #expect(probe.ended.first?.callId == "c-unconfirmed")
        #expect(probe.ended.first?.sessionId == "s-unconfirmed")
    }

    @Test func callKeyVerdict_passDoesNotClose() {
        let probe = Probe()
        BeamioCallKeyVerdictClose.handle(callId: "c-pass-same", sessionId: "s-pass", verdict: "pass_same", end: probe.end)
        #expect(probe.ended.isEmpty)
        BeamioCallKeyVerdictClose.handle(callId: "c-pass-first", sessionId: "s-pass", verdict: "pass_first_contact", end: probe.end)
        #expect(probe.ended.isEmpty)
        BeamioCallKeyVerdictClose.handle(callId: "c-pass-changed", sessionId: "s-pass", verdict: "pass_changed", end: probe.end)
        #expect(probe.ended.isEmpty)
    }

    @Test func callKeyVerdict_duplicateAnnounceClosesOnce() {
        let probe = Probe()
        BeamioCallKeyVerdictClose.handle(callId: "c-dup", sessionId: "s-dup", verdict: "deny_mismatch", end: probe.end)
        BeamioCallKeyVerdictClose.handle(callId: "c-dup", sessionId: "s-dup", verdict: "deny_mismatch", end: probe.end)
        BeamioCallKeyVerdictClose.handle(callId: "c-dup", sessionId: "s-dup", verdict: "unconfirmed", end: probe.end)
        #expect(probe.ended.count == 1)
    }

    @Test func callKeyVerdict_closeSendsNoUplink() {
        // The shell's close has one collaborator, the end request. It holds no send, ack, reject or session path, so the
        // only effect of a close is the single end request recorded here. The silent primitive itself is checked by reading code.
        let probe = Probe()
        BeamioCallKeyVerdictClose.handle(callId: "c-quiet", sessionId: "s-quiet", verdict: "deny_mismatch", end: probe.end)
        #expect(probe.ended.count == 1)
    }

    @Test func callKeyVerdict_answeredCallNotClosed() {
        // The primitive refuses an answered call (includeAnswered defaults to false). When it refuses, the shell asks once and does not retry.
        let probe = Probe()
        probe.result = false
        BeamioCallKeyVerdictClose.handle(callId: "c-answered", sessionId: "s-answered", verdict: "deny_mismatch", end: probe.end)
        #expect(probe.ended.count == 1)
        BeamioCallKeyVerdictClose.handle(callId: "c-answered", sessionId: "s-answered", verdict: "deny_mismatch", end: probe.end)
        #expect(probe.ended.count == 1)
    }

    @Test func callKeyVerdict_otherCallNotClosed() {
        let probe = Probe()
        BeamioCallKeyVerdictClose.handle(callId: "c-call-a", sessionId: "s-call-a", verdict: "deny_mismatch", end: probe.end)
        BeamioCallKeyVerdictClose.handle(callId: "c-call-b", sessionId: "s-call-b", verdict: "pass_same", end: probe.end)
        #expect(probe.ended.count == 1)
        #expect(probe.ended.first?.callId == "c-call-a")
        #expect(probe.ended.allSatisfy { $0.callId != "c-call-b" })
    }

    @Test func callKeyVerdict_unknownVerdictClosesFailClosed() {
        let probe = Probe()
        BeamioCallKeyVerdictClose.handle(callId: "c-unknown", sessionId: "s-unknown", verdict: "not_a_verdict", end: probe.end)
        #expect(probe.ended.count == 1)
        #expect(probe.ended.first?.callId == "c-unknown")
    }

    @Test func callKeyVerdict_verdictBeforeRingRegistrationStillCloses() {
        // The shell passes the verdict's callId through unchanged. The judgement entry is called with the PushKit registration
        // key that CallKit holds, so no alias step is needed in the shell.
        // The verdict arrives while CallKit does not hold the call yet: the end is refused and the verdict is kept.
        let probe = Probe()
        probe.result = false
        BeamioCallKeyVerdictClose.handle(callId: "push-key-1", sessionId: "push-session-1", verdict: "deny_mismatch", end: probe.end)
        #expect(probe.ended.count == 1)
        // CallKit then reports the call: the kept verdict closes it, once.
        probe.result = true
        BeamioCallKeyVerdictClose.closePendingIfJudged(callId: "push-key-1", sessionId: "push-session-1", end: probe.end)
        #expect(probe.ended.count == 2)
        #expect(probe.ended.last?.callId == "push-key-1")
        #expect(probe.ended.last?.sessionId == "push-session-1")
        BeamioCallKeyVerdictClose.closePendingIfJudged(callId: "push-key-1", sessionId: "push-session-1", end: probe.end)
        #expect(probe.ended.count == 2)
    }

    @Test func callKeyVerdict_unreportedVerdictIsKeptUntilTheReportSucceeds() {
        // CallKit does not hold the call yet: the default end refuses, so nothing is dismissed and the verdict is kept.
        let dismissed = Probe()
        let end = BeamioCallKeyVerdictClose.makeEnd(dismiss: dismissed.end)
        BeamioCallKeyVerdictClose.handle(callId: "c-kept", sessionId: "s-kept", verdict: "deny_mismatch", end: end)
        #expect(dismissed.ended.isEmpty)
        // The report succeeds (the first-report point marks the call), then the kept verdict closes the call, once.
        BeamioCallKeyVerdictClose.markReported(callId: "c-kept", sessionId: "s-kept")
        BeamioCallKeyVerdictClose.closePendingIfJudged(callId: "c-kept", sessionId: "s-kept", end: end)
        #expect(dismissed.ended.count == 1)
        #expect(dismissed.ended.first?.callId == "c-kept")
        BeamioCallKeyVerdictClose.closePendingIfJudged(callId: "c-kept", sessionId: "s-kept", end: end)
        #expect(dismissed.ended.count == 1)
    }

    @Test func callKeyVerdict_reportedCallClosesOnItsVerdict() {
        // A call already marked as reported closes on its verdict through the real mark, not an injected one.
        BeamioCallKeyVerdictClose.markReported(callId: "c-marked", sessionId: "s-marked")
        let dismissed = Probe()
        BeamioCallKeyVerdictClose.handle(callId: "c-marked", sessionId: "s-marked", verdict: "deny_mismatch",
                                         end: BeamioCallKeyVerdictClose.makeEnd(dismiss: dismissed.end))
        #expect(dismissed.ended.count == 1)
        #expect(dismissed.ended.first?.callId == "c-marked")
    }

    @Test func callKeyVerdict_adoptedReportMarksAndClosesTheKeptVerdict() {
        // The adopted-report point (A') writes the same mark, then closes the kept verdict: the same API as the first report point.
        let dismissed = Probe()
        let end = BeamioCallKeyVerdictClose.makeEnd(dismiss: dismissed.end)
        BeamioCallKeyVerdictClose.handle(callId: "c-aprime", sessionId: "s-aprime", verdict: "unconfirmed", end: end)
        #expect(dismissed.ended.isEmpty)
        BeamioCallKeyVerdictClose.markReported(callId: "c-aprime", sessionId: "s-aprime")
        BeamioCallKeyVerdictClose.closePendingIfJudged(callId: "c-aprime", sessionId: "s-aprime", end: end)
        #expect(dismissed.ended.count == 1)
    }

    @Test func callKeyVerdict_failedReportForgetsTheKeptVerdict() {
        // The report failed for good: the kept verdict is dropped, so a later success closes nothing.
        let dismissed = Probe()
        let end = BeamioCallKeyVerdictClose.makeEnd(dismiss: dismissed.end)
        BeamioCallKeyVerdictClose.handle(callId: "c-failed", sessionId: "s-failed", verdict: "deny_mismatch", end: end)
        BeamioCallKeyVerdictClose.forgetPendingVerdict(callId: "c-failed", sessionId: "s-failed")
        BeamioCallKeyVerdictClose.markReported(callId: "c-failed", sessionId: "s-failed")
        let closed = BeamioCallKeyVerdictClose.closePendingIfJudged(callId: "c-failed", sessionId: "s-failed", end: end)
        #expect(!closed)
        #expect(dismissed.ended.isEmpty)
    }

    @Test func callKeyVerdict_closePendingKeepsTheVerdictWhenTheCloseDidNotRun() {
        // The close runs and refuses (the call is not there): the kept verdict stays for a later report, and closes then.
        let dismissed = Probe()
        dismissed.result = false
        let end = BeamioCallKeyVerdictClose.makeEnd(dismiss: dismissed.end)
        BeamioCallKeyVerdictClose.handle(callId: "c-notrun", sessionId: "s-notrun", verdict: "deny_mismatch", end: end)
        BeamioCallKeyVerdictClose.markReported(callId: "c-notrun", sessionId: "s-notrun")
        #expect(!BeamioCallKeyVerdictClose.closePendingIfJudged(callId: "c-notrun", sessionId: "s-notrun", end: dismissed.end))
        #expect(dismissed.ended.count == 1)
        dismissed.result = true
        #expect(BeamioCallKeyVerdictClose.closePendingIfJudged(callId: "c-notrun", sessionId: "s-notrun", end: dismissed.end))
        #expect(dismissed.ended.count == 2)
    }

    @Test func callKeyVerdict_observerRegisteredAtInstall() {
        BeamioNativeChatHooks.install()
        #expect(BeamioConetChatModule.callKeyVerdictObserver != nil)
    }
}
