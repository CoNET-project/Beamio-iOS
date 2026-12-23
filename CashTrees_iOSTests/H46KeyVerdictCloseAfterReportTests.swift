import CallKit
import Foundation
import Testing
@testable import CashTrees_iOS
@testable import ConetChatSDK

/// H46-B2: a non-pass caller key verdict must close the ringing call once CallKit holds it, through the production
/// report entry (`reportIncomingCallKit`, which runs the post-report close), not through a test-side close call.
///
/// - `nonPassVerdictBeforeReport_closesTheCallWhenTheReportSucceeds`: regression for the verdict-first order.
/// - `nonPassClosedOnce_redeliveredCallIsClosedAgain`: a call closed by a non-pass verdict and reported again
///   (redelivery) must not ring. Red on the code as it was at e8af05c6 when this case fails.
@Suite(.serialized)
@MainActor
struct H46KeyVerdictCloseAfterReportTests {
    private static let peer = "0x" + String(repeating: "a", count: 40)

    private func newCallId() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    /// The production report entry used by the signaling and the host. Waits for its completion.
    private func reportKit(callId: String) async -> Error? {
        await withCheckedContinuation { done in
            BeamioVoipIncomingBootstrap.shared.reportIncomingCallKit(
                callId: callId, sessionId: callId, peerAddress: Self.peer, displayName: "Beamio",
                mustReportForPushKit: true
            ) { error in done.resume(returning: error) }
        }
    }

    /// Calls CallKit lists that have not ended.
    private func liveUUIDs() -> Set<UUID> {
        Set(CXCallObserver().calls.filter { !$0.hasEnded }.map { $0.uuid })
    }

    /// Lets the main queue run a few turns, so the close and the admit steps finish.
    private func drainMain(turns: Int = 1) async {
        for _ in 0..<turns {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.async { cont.resume() }
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    /// The UUIDs that became live since `before`, waiting up to `seconds` for one to appear.
    private func newlyLive(since before: Set<UUID>, seconds: Double = 3) async -> Set<UUID> {
        let until = Date().addingTimeInterval(seconds)
        repeat {
            let created = liveUUIDs().subtracting(before)
            if !created.isEmpty { return created }
            await drainMain()
        } while Date() < until
        return []
    }

    /// True when every given call is no longer live, waiting up to `seconds`.
    private func allEnded(_ uuids: Set<UUID>, seconds: Double = 3) async -> Bool {
        let until = Date().addingTimeInterval(seconds)
        repeat {
            if liveUUIDs().isDisjoint(with: uuids) { return true }
            await drainMain()
        } while Date() < until
        return liveUUIDs().isDisjoint(with: uuids)
    }

    @Test func nonPassVerdictBeforeReport_closesTheCallWhenTheReportSucceeds() async throws {
        let callId = newCallId()
        let before = liveUUIDs()
        // The verdict arrives first: CallKit does not hold the call yet, so the close is refused and the verdict is kept.
        BeamioCallKeyVerdictClose.handle(callId: callId, sessionId: callId, verdict: "deny_mismatch")
        let error = await reportKit(callId: callId)
        try #require(error == nil)
        let created = await newlyLive(since: before)
        try #require(!created.isEmpty)
        #expect(await allEnded(created), "a non-pass verdict kept before the report must close the call after the report succeeds")
    }

    @Test func nonPassClosedOnce_redeliveredCallIsClosedAgain() async throws {
        let callId = newCallId()
        // 1. The call is reported and held by CallKit.
        let firstBefore = liveUUIDs()
        let firstError = await reportKit(callId: callId)
        try #require(firstError == nil)
        let first = await newlyLive(since: firstBefore)
        try #require(!first.isEmpty)
        // 2. The non-pass verdict arrives after the report: the call is closed once.
        BeamioCallKeyVerdictClose.handle(callId: callId, sessionId: callId, verdict: "deny_mismatch")
        #expect(await allEnded(first), "the first report must be closed by its non-pass verdict")
        // 3. The same call is reported again (redelivery) and the report succeeds.
        let againBefore = liveUUIDs()
        let againError = await reportKit(callId: callId)
        #expect(againError == nil)
        let again = await newlyLive(since: againBefore)
        // A redelivery that CallKit does not list again is not a ring; a listed one must not stay ringing.
        let againEnded = again.isEmpty ? true : await allEnded(again)
        #expect(againEnded, "a redelivered report of a call already closed by a non-pass verdict must not ring")
    }

    /// H46-B2: a PushKit report is made first even when the verdict is non-pass (the close runs after the report).
    @Test func pushReportIsMadeEvenWhenTheVerdictIsNonPass() async throws {
        let callId = newCallId()
        BeamioCallKeyVerdictClose.observe(callId: callId, sessionId: callId, verdict: "deny_mismatch")
        let error = await reportKit(callId: callId)
        try #require(error == nil)
        #expect(BeamioCallKeyVerdictClose.isReportedNow(callId: callId, sessionId: callId),
                "a PushKit report with a non-pass verdict did not succeed")
    }
}

/// H46-B2 (rework L2): a pass verdict clears the handled mark, so a later non-pass verdict closes the call again.
/// Red on the code before the L2 fix: the handled mark survived the pass and the later close was refused.
@Suite(.serialized)
struct H46VerdictPassClearsHandledMarkTests {
    @Test func laterNonPassAfterPassClosesTheCallAgain() {
        let callId = "h46l2" + String(UUID().uuidString.prefix(8)).lowercased()
        var ends = 0
        let end: BeamioCallKeyVerdictClose.End = { _, _ in
            ends += 1
            return true
        }
        #expect(BeamioCallKeyVerdictClose.handle(callId: callId, sessionId: callId, verdict: "unconfirmed", end: end))
        BeamioCallKeyVerdictClose.observe(callId: callId, sessionId: callId, verdict: "pass_same")
        #expect(BeamioCallKeyVerdictClose.handle(callId: callId, sessionId: callId, verdict: "deny_mismatch", end: end),
                "a non-pass verdict after a pass did not close the call again")
        #expect(ends == 2)
    }
}

/// H46-B2 (rework): the accept wait for the first verdict, driven by an injected clock. The product constants and
/// helpers are used directly, so a changed deadline or a dropped refusal shows up here.
@Suite(.serialized)
struct H46AcceptVerdictWaitTests {
    /// Fake time in ms: `sleep` advances it; the verdict appears once the clock reaches `verdictAt`.
    private final class FakeClock {
        var t: Int64 = 0
        var verdictAt: Int64?
        var verdict: String?
        var cancelAt: Int64?

        func now() -> Int64 { t }
        func sleep(_ ms: Int64) { t += ms }
        func latest() -> String? {
            guard let at = verdictAt, t >= at else { return nil }
            return verdict
        }
        func alive() -> Bool {
            guard let at = cancelAt else { return true }
            return t < at
        }
        func run() -> VoiceV4AcceptVerdictWait.Outcome {
            VoiceV4AcceptVerdictWait.run(timeoutMs: VoiceV4AcceptVerdictWait.defaultTimeoutMs,
                                         now: { self.now() }, sleep: { self.sleep($0) },
                                         latest: { self.latest() }, alive: { self.alive() })
        }
    }

    private func refuses(_ outcome: VoiceV4AcceptVerdictWait.Outcome) -> Bool {
        VoiceV4AcceptVerdictWait.refusesCreate(outcome, closes: BeamioCallKeyVerdictClose.closes(verdict:))
    }

    @Test func deadlineIsEightSeconds() {
        #expect(VoiceV4AcceptVerdictWait.defaultTimeoutMs == 8_000)
    }

    @Test func passAt7500msEndsTheWaitAndGoesOn() {
        let c = FakeClock()
        c.verdictAt = 7_500
        c.verdict = "pass_same"
        #expect(c.run() == .verdict("pass_same"))
        #expect(c.t == 7_500)
        #expect(!refuses(.verdict("pass_same")))
    }

    @Test func unconfirmedEndsTheWaitAtOnceAndGoesOn() {
        let c = FakeClock()
        c.verdictAt = 200
        c.verdict = "unconfirmed"
        #expect(c.run() == .verdict("unconfirmed"))
        #expect(c.t == 200)
        #expect(!refuses(.verdict("unconfirmed")), "an unconfirmed verdict must go on to the SDK recheck")
    }

    @Test func denyEndsTheWaitAndRefusesTheAccept() {
        let c = FakeClock()
        c.verdictAt = 1_000
        c.verdict = "deny_mismatch"
        #expect(c.run() == .verdict("deny_mismatch"))
        #expect(c.t == 1_000)
        #expect(refuses(.verdict("deny_mismatch")))
    }

    @Test func hangUpDuringTheWaitStopsWithoutCreating() {
        let c = FakeClock()
        c.cancelAt = 1_000
        #expect(c.run() == .cancelled)
        #expect(c.t == 1_000)
        #expect(refuses(.cancelled))
    }

    @Test func noVerdictForEightSecondsThenGoesOn() {
        let c = FakeClock()
        #expect(c.run() == .timedOut)
        #expect(c.t == 8_000)
        #expect(!refuses(.timedOut))
    }

    /// T1 (review r2): the first verdict is unconfirmed and the SDK recheck passes. The shell announces no pass for a
    /// recheck, so the accept result must still be admitted. Red on eb12c1bf (the gate read the non-pass mark).
    @Test func unconfirmedThenRecheckPassAccepts() {
        let callId = "h46t1" + String(UUID().uuidString.prefix(8)).lowercased()
        BeamioCallKeyVerdictClose.observe(callId: callId, sessionId: callId, verdict: "unconfirmed")
        #expect(VoiceV4AcceptResultGate.admits(sameCall: true, alive: true, callId: callId, sessionId: callId),
                "an accept whose recheck passed was dropped because the first verdict was unconfirmed")
    }

    /// A deny that arrives while the accept is built drops the result.
    @Test func denyDuringCreateDropsTheResult() {
        let callId = "h46t5" + String(UUID().uuidString.prefix(8)).lowercased()
        BeamioCallKeyVerdictClose.observe(callId: callId, sessionId: callId, verdict: "deny_mismatch")
        #expect(!VoiceV4AcceptResultGate.admits(sameCall: true, alive: true, callId: callId, sessionId: callId))
    }

    @Test func oneRefusePredicateForTheDenyAndTheGate() {
        let closes = BeamioCallKeyVerdictClose.closes(verdict:)
        #expect(!VoiceV4AcceptVerdictWait.refuses(nil, closes: closes))
        #expect(!VoiceV4AcceptVerdictWait.refuses("unconfirmed", closes: closes))
        #expect(!VoiceV4AcceptVerdictWait.refuses("pass_same", closes: closes))
        #expect(VoiceV4AcceptVerdictWait.refuses("deny_mismatch", closes: closes))
    }

    @Test func aResultOfACallHungUpOrChangedIsDiscarded() {
        let callId = "h46hu" + String(UUID().uuidString.prefix(8)).lowercased()
        #expect(VoiceV4AcceptResultGate.admits(sameCall: true, alive: true, callId: callId, sessionId: callId))
        #expect(!VoiceV4AcceptResultGate.admits(sameCall: true, alive: false, callId: callId, sessionId: callId),
                "a hung-up call must not use a created accept")
        #expect(!VoiceV4AcceptResultGate.admits(sameCall: false, alive: true, callId: callId, sessionId: callId),
                "a result for another call must not be used")
    }
}
