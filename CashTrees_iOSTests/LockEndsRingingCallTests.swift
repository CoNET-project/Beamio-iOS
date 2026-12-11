import Foundation
import Testing
@testable import CashTrees_iOS

/// Host side of "a lock ends the ringing call" (Chat call guide §2.4). Driven through the same entry points the
/// page command and the SDK event use: `arm` / `clear` for the command, `handleDestroyed` for the event.
@Suite(.serialized)
struct LockEndsRingingCallTests {
    private static let alice = "0x" + String(repeating: "a", count: 40)
    private static let bob = "0x" + String(repeating: "b", count: 40)

    /// Fakes for one run: the ringing list, what was ended, and what was reported as ended.
    private final class Probe {
        var ringing: [(callId: String, sessionId: String, to: String)]
        var ended: [String] = []
        var reported: [String] = []
        init(ringing: [(callId: String, sessionId: String, to: String)]) { self.ringing = ringing }

        func end(_ callId: String, _ sessionId: String) -> Bool {
            ended.append(callId)
            return true
        }

        func report(_ callId: String, _ sessionId: String) {
            reported.append(callId)
        }

        func run(account: String) -> Int {
            let ringingList = ringing
            return BeamioLockEndsRinging.handleDestroyed(
                currentEoa: account,
                ringing: { ringingList },
                end: { callId, sessionId in self.end(callId, sessionId) },
                ended: { callId, sessionId in self.report(callId, sessionId) }
            )
        }
    }

    private static func ring(_ callId: String, to: String = alice) -> (callId: String, sessionId: String, to: String) {
        (callId: callId, sessionId: "s-" + callId, to: to)
    }

    @Test func lockEndsRingingCall() {
        BeamioLockEndsRinging.clear()
        BeamioLockEndsRinging.arm(eoa: Self.alice)
        let probe = Probe(ringing: [Self.ring("call-one-0001")])
        let count = probe.run(account: Self.alice)
        #expect(count == 1)
        #expect(probe.ended == ["call-one-0001"])
        // The end is reported once, so the page records the call as ended (cancelled).
        #expect(probe.reported == ["call-one-0001"])
    }

    @Test func identityClearDoesNotEndRingingCall() {
        BeamioLockEndsRinging.clear()
        BeamioLockEndsRinging.arm(eoa: Self.alice)
        BeamioLockEndsRinging.clear()   // clearIdentity arrives before its destroyed event
        let probe = Probe(ringing: [Self.ring("call-clr-0001")])
        #expect(probe.run(account: Self.alice) == 0)
        #expect(probe.ended.isEmpty)
    }

    @Test func destroyedWithoutCommandDoesNotEnd() {
        BeamioLockEndsRinging.clear()
        let probe = Probe(ringing: [Self.ring("call-nocmd-0001")])
        #expect(probe.run(account: Self.alice) == 0)
        #expect(probe.ended.isEmpty)
    }

    @Test func accountSwitchDoesNotEnd() {
        BeamioLockEndsRinging.clear()
        BeamioLockEndsRinging.arm(eoa: Self.alice)
        let probe = Probe(ringing: [Self.ring("call-swt-0001", to: Self.bob)])
        #expect(probe.run(account: Self.bob) == 0)
        #expect(probe.ended.isEmpty)
    }

    @Test func staleMarkerDoesNotEndLaterCall() {
        BeamioLockEndsRinging.clear()
        BeamioLockEndsRinging.arm(eoa: Self.alice)
        // The first destroyed finds nothing to end and spends the mark.
        #expect(Probe(ringing: []).run(account: Self.alice) == 0)
        // A later unrelated destroyed (no command) must not end a call that rings now.
        let later = Probe(ringing: [Self.ring("call-stale-0001")])
        #expect(later.run(account: Self.alice) == 0)
        #expect(later.ended.isEmpty)
    }

    @Test func lockMarkIsSpentOnce() {
        BeamioLockEndsRinging.clear()
        BeamioLockEndsRinging.arm(eoa: Self.alice)
        let first = Probe(ringing: [Self.ring("call-once-0001")])
        #expect(first.run(account: Self.alice) == 1)
        let second = Probe(ringing: [Self.ring("call-once-0002")])
        #expect(second.run(account: Self.alice) == 0)
        #expect(second.ended.isEmpty)
    }

    @Test func initDropsPendingMark() {
        BeamioLockEndsRinging.clear()
        BeamioLockEndsRinging.arm(eoa: Self.alice)
        BeamioLockEndsRinging.clear()   // page sent init for a new identity entry
        let probe = Probe(ringing: [Self.ring("call-init-0001")])
        #expect(probe.run(account: Self.alice) == 0)
        #expect(probe.ended.isEmpty)
    }

    @Test func ringingWithoutOfferIsNotEnded() {
        BeamioLockEndsRinging.clear()
        BeamioLockEndsRinging.arm(eoa: Self.alice)
        // No offer is known for this ring, so its owner cannot be proven: it keeps ringing.
        let probe = Probe(ringing: [Self.ring("call-nooffer-01", to: "")])
        #expect(probe.run(account: Self.alice) == 0)
        #expect(probe.ended.isEmpty)
    }

    @Test func duplicateRingEntriesEndOnce() {
        BeamioLockEndsRinging.clear()
        BeamioLockEndsRinging.arm(eoa: Self.alice)
        let probe = Probe(ringing: [Self.ring("call-dup-00001"), Self.ring("call-dup-00001")])
        #expect(probe.run(account: Self.alice) == 1)
        #expect(probe.ended == ["call-dup-00001"])
    }
}
