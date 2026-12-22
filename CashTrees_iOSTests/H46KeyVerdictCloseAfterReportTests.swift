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
