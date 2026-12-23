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
        var mutedUUIDs: [UUID] { actions.compactMap { ($0 as? CXSetMutedCallAction)?.callUUID } }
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

    /// Rebuilds the shared provider so its own delegate takes system transactions again. Call only after the case's own
    /// call has ended: recreateProvider returns at once, without rebuilding, while a live call is still listed.
    private func recreateSharedProvider() async {
        await withCheckedContinuation { done in
            BeamioVoipIncomingBootstrap.shared.callKit.recreateProvider { done.resume() }
        }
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

    /// An own call that no map holds any more, still listed, is cleared by the ghost pass; the other call is not.
    @Test func ghostClearStillEndsAnOwnLeftover() async throws {
        let phone = Phone()
        let cellular = ListedCall()
        phone.calls = [cellular]
        let manager = phone.manager()
        let callId = newCallId()
        let own = try await dial(manager, phone, callId: callId)
        manager.end(callId: callId, sessionId: callId)
        let before = phone.endedUUIDs.filter { $0 == own }.count

        #expect(manager.clearGhostStickyBlockingNewReport(reason: "leftover"))
        #expect(phone.endedUUIDs.filter { $0 == own }.count == before + 1)
        #expect(!phone.endedUUIDs.contains(cellular.uuid))
    }

    // MARK: - Calls an earlier process left in CallKit

    /// A call with this app's UUID prefix that the manager under test never made.
    private func earlierCall() -> ListedCall { ListedCall(uuid: BeamioCallUUID.make()) }

    @Test func callUUIDsAreVersion4WithTheFixedPrefix() {
        let first = BeamioCallUUID.make()
        let second = BeamioCallUUID.make()
        #expect(first != second)
        for uuid in [first, second] {
            #expect(uuid.uuidString.hasPrefix("BEA31000-CA11-4"))
            #expect("89AB".contains(Array(uuid.uuidString)[19]))
            #expect(BeamioCallUUID.hasPrefix(uuid))
        }
        #expect(!BeamioCallUUID.hasPrefix(UUID(uuidString: "BEA31000-CA12-4000-8000-000000000000")!))
    }

    @Test func startEndsALeftoverAndNoOtherCall() {
        let phone = Phone()
        let cellular = ListedCall()
        let old = earlierCall()
        phone.calls = [cellular, old]
        let manager = phone.manager()
        #expect(phone.endedUUIDs == [old.uuid])
        #expect(phone.suspends == 0)
        // The other call is still busy; the ended leftover is not.
        #expect(phone.isBusy)
        phone.calls = [old]
        #expect(!manager.isBusyExcluding(callId: "", sessionId: ""))
    }

    @Test func leftoverListedAfterStartIsEndedBeforeTheBusyAnswer() {
        let phone = Phone()
        let manager = phone.manager()
        let old = earlierCall()
        phone.calls = [old]
        #expect(!manager.isBusyExcluding(callId: "", sessionId: ""))
        #expect(phone.endedUUIDs == [old.uuid])
    }

    @Test func anotherCallListedAfterStartStaysAndIsBusy() {
        let phone = Phone()
        let manager = phone.manager()
        phone.calls = [ListedCall()]
        #expect(manager.isBusyExcluding(callId: "", sessionId: ""))
        #expect(phone.endedUUIDs.isEmpty)
    }

    @Test func newDialEndsALeftoverAndNoOtherCall() async throws {
        let phone = Phone()
        let cellular = ListedCall()
        phone.calls = [cellular]
        let manager = phone.manager() // the start pass has run
        let old = earlierCall()
        phone.calls.append(old)
        _ = try await dial(manager, phone, callId: newCallId())
        #expect(phone.endedUUIDs == [old.uuid])
        #expect(phone.suspends == 0)
    }

    @Test func ghostClearEndsALeftoverAndNoOtherCall() {
        let phone = Phone()
        let cellular = ListedCall()
        phone.calls = [cellular]
        let manager = phone.manager()
        let old = earlierCall()
        phone.calls.append(old)
        #expect(manager.clearGhostStickyBlockingNewReport(reason: "leftover"))
        #expect(phone.endedUUIDs == [old.uuid])
    }

    @Test func aLeftoverNeverSuspendsThePage() {
        let phone = Phone()
        phone.calls = [ListedCall()]
        let manager = phone.manager()
        phone.calls = [earlierCall()]
        #expect(!manager.hasLiveOwnCall())
        manager.forceSuspendToKeepLiveCallChrome(reason: "became-active")
        #expect(phone.suspends == 0)
    }

    /// Reports a real incoming call on `manager` and returns its UUID, read from a mute request for this call.
    private func reportRinging(_ manager: BeamioCallKitManager, _ phone: Phone, callId: String) async throws -> UUID {
        manager.reportIncoming(callId: callId, handle: "Beamio", sessionId: callId, mustReportForPushKit: true)
        // The booking is one main-queue turn later.
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        manager.requestMuted(callId: callId, sessionId: callId, muted: false)
        return try #require(phone.mutedUUIDs.first)
    }

    /// The report is real. It is ended only once the system lists it, and the case waits until it is gone, so no
    /// ringing call is left for later cases.
    private func endRinging(_ manager: BeamioCallKitManager, callId: String, uuid: UUID) async throws {
        let system = CXCallObserver()
        func listedLive() -> Bool { system.calls.contains { $0.uuid == uuid && !$0.hasEnded } }
        for _ in 0..<200 where !listedLive() { try await Task.sleep(for: .milliseconds(10)) }
        manager.end(callId: callId, sessionId: callId)
        for _ in 0..<500 where listedLive() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!listedLive())
    }

    /// A call this process has just reported, still ringing, is not a leftover.
    @Test func ownRingingCallSurvivesTheStartPass() async throws {
        let phone = Phone()
        let manager = phone.manager()
        let callId = newCallId()
        let uuid = try await reportRinging(manager, phone, callId: callId)
        #expect(BeamioCallUUID.hasPrefix(uuid))

        phone.calls = [ListedCall(uuid: uuid, hasConnected: false)]
        _ = manager.isBusyExcluding(callId: "", sessionId: "") // first look at a non-empty list
        _ = manager.clearGhostStickyBlockingNewReport(reason: "ringing", incomingCallId: callId, incomingSessionId: callId)
        #expect(phone.endedUUIDs.isEmpty)

        try await endRinging(manager, callId: callId, uuid: uuid)
    }

    /// The CXEnd of a leftover leaves another, ringing call alone: its ringing snapshot stays and nothing is sent.
    @Test func endingALeftoverKeepsTheRingingCallAndSendsNothing() async throws {
        let phone = Phone()
        let manager = phone.manager()
        var sent: [String] = []
        manager.onAction = { action, _, _ in sent.append(action) }
        let callId = newCallId()
        let uuid = try await reportRinging(manager, phone, callId: callId)
        // With no system call listed, the published busy snapshot shows the ringing snapshot as its ghost.
        for _ in 0..<500 where phone.busy?.ghost == nil { try await Task.sleep(for: .milliseconds(10)) }
        try #require(phone.busy?.ghost != nil)

        let old = earlierCall()
        phone.calls = [old]
        let bare = CXProvider(configuration: CXProviderConfiguration())
        manager.provider(bare, perform: CXEndCallAction(call: old.uuid))
        bare.invalidate()
        // Ending the leftover itself publishes the busy snapshot again, from the state the action left.
        _ = manager.clearGhostStickyBlockingNewReport(reason: "republish")
        try await Task.sleep(for: .milliseconds(100))
        #expect(phone.busy?.ghost != nil, "the ringing call keeps its snapshot")
        #expect(sent.isEmpty, "no decline and no end is sent")

        phone.calls = []
        try await endRinging(manager, callId: callId, uuid: uuid)
        await recreateSharedProvider()
    }

    /// The foreground handler lives in a view, so its branch is checked in the source.
    @Test func becameActiveAsksForAnOwnCall() throws {
        let source = ProductSourceReader.read("ContentView.swift")
        try #require(!source.isEmpty)
        #expect(source.contains("} else if ck.hasLiveOwnCall() {"))
        #expect(!source.contains("ck.hasLiveCallKitCall()"))
    }

    /// H46 T4: a user answer while the cold offer is still awaited keeps the call answered, so a non-pass verdict does not
    /// dismiss it silently. Control N4 drops the answered mark written at the cold wait; this case must then go red.
    @Test func answerWhileTheColdOfferIsAwaitedKeepsTheCallAnswered() async throws {
        let phone = Phone()
        let manager = phone.manager()
        let callId = newCallId()
        let uuid = try await reportRinging(manager, phone, callId: callId)
        let bare = CXProvider(configuration: CXProviderConfiguration())
        manager.provider(bare, perform: CXAnswerCallAction(call: uuid))
        bare.invalidate()
        #expect(!manager.dismissIncomingSystemCall(callId: callId, sessionId: callId),
                "an answered call is not dismissed by a non-pass verdict while the cold offer is awaited")
        #expect(phone.endedUUIDs.isEmpty)
        try await endRinging(manager, callId: callId, uuid: uuid)
        await recreateSharedProvider()
    }
}
