import CallKit
import Testing
import UIKit
@testable import CashTrees_iOS

/// H44: a cellular or other-app call is never suspended for and never ended, and it still counts as busy.
/// The manager is a separate instance; its system calls, CallKit requests and app suspend are recorded here.
@Suite(.serialized)
@MainActor
struct BeamioCallOwnershipTests {
    private struct ListedCall: BeamioObservedCall {
        var uuid = UUID()
        var isOutgoing = false
        var hasConnected = true
        var hasEnded = false
    }

    @MainActor private final class Phone {
        var calls: [ListedCall] = []
        var actions: [CXAction] = []
        var suspends = 0
        var busy: BeamioBusySnapshot?

        var endedUUIDs: [UUID] { actions.compactMap { ($0 as? CXEndCallAction)?.callUUID } }
        var startedUUIDs: [UUID] { actions.compactMap { ($0 as? CXStartCallAction)?.callUUID } }
        var isBusy: Bool {
            guard let busy else { return false }
            return BeamioBusyRule.isBusy(busy, excludingCallId: "", excludingSessionId: "",
                                         now: CFAbsoluteTimeGetCurrent())
        }

        func manager() -> BeamioCallKitManager {
            var system = BeamioCallSystem()
            system.calls = { self.calls }
            system.request = { transaction, done in
                self.actions.append(contentsOf: transaction.actions)
                done(nil)
            }
            system.suspendApp = { self.suspends += 1 }
            system.appState = { .active }
            system.publishBusy = { self.busy = $0 }
            return BeamioCallKitManager(system: system)
        }
    }

    /// Dials once and lists the new call as CallKit would. Returns its UUID.
    private func dial(_ manager: BeamioCallKitManager, _ phone: Phone, callId: String) async throws -> UUID {
        let before = phone.startedUUIDs.count
        manager.startOutgoing(callId: callId, handle: "@peer", sessionId: callId)
        for _ in 0..<200 where phone.startedUUIDs.count == before {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(phone.startedUUIDs.count == before + 1)
        let uuid = phone.startedUUIDs[before]
        phone.calls.append(ListedCall(uuid: uuid, isOutgoing: true, hasConnected: false))
        return uuid
    }

    private func newCallId() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    @Test func onlyAnotherAppsCall_isBusyButNeverSuspendedForOrEnded() throws {
        let phone = Phone()
        let cellular = ListedCall()
        let ringing = ListedCall(isOutgoing: false, hasConnected: false)
        phone.calls = [cellular, ringing]
        // A new manager with no maps is also the cold start with calls already up.
        let manager = phone.manager()
        try #require(!manager.hasAnsweredLiveCall())

        #expect(phone.isBusy)
        #expect(manager.hasLiveCallKitCall())
        #expect(!manager.hasLiveOwnCall())
        manager.forceSuspendToKeepLiveCallChrome(reason: "became-active")
        #expect(phone.suspends == 0)
        #expect(!manager.clearGhostStickyBlockingNewReport(reason: "cold", incomingCallId: newCallId()))
        #expect(!manager.clearGhostStickyBlockingNewReport(reason: "cold"))
        #expect(phone.endedUUIDs.isEmpty)
    }

    @Test func onlyOwnCall_stillSuspendsAndIsStillEnded() async throws {
        let phone = Phone()
        let manager = phone.manager()
        try #require(!manager.hasAnsweredLiveCall())
        let first = try await dial(manager, phone, callId: newCallId())

        #expect(manager.hasLiveOwnCall())
        manager.forceSuspendToKeepLiveCallChrome(reason: "became-active")
        #expect(phone.suspends == 1)
        _ = try await dial(manager, phone, callId: newCallId())
        #expect(phone.endedUUIDs == [first])
    }

    @Test func mixedCalls_newDialEndsOnlyTheOwnLeftover() async throws {
        let phone = Phone()
        let cellular = ListedCall()
        phone.calls = [cellular]
        let manager = phone.manager()
        try #require(!manager.hasAnsweredLiveCall())
        let first = try await dial(manager, phone, callId: newCallId())
        #expect(phone.endedUUIDs.isEmpty)

        #expect(manager.hasLiveOwnCall())
        _ = try await dial(manager, phone, callId: newCallId())
        #expect(phone.endedUUIDs == [first])
        #expect(!phone.endedUUIDs.contains(cellular.uuid))
    }

    @Test func ownCallJustEnded_anotherCallStillUp_noSuspend() async throws {
        let phone = Phone()
        let cellular = ListedCall()
        phone.calls = [cellular]
        let manager = phone.manager()
        try #require(!manager.hasAnsweredLiveCall())
        let callId = newCallId()
        let own = try await dial(manager, phone, callId: callId)
        manager.end(callId: callId, sessionId: callId)
        try #require(phone.endedUUIDs.contains(own))

        // The observer still lists the ended call for a moment.
        #expect(!manager.hasLiveOwnCall())
        manager.forceSuspendToKeepLiveCallChrome(reason: "became-active")
        // Then it drops the call.
        phone.calls = [cellular]
        #expect(!manager.hasLiveOwnCall())
        manager.forceSuspendToKeepLiveCallChrome(reason: "became-active")
        #expect(phone.suspends == 0)
        #expect(!phone.endedUUIDs.contains(cellular.uuid))
    }
}
