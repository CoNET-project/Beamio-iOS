import Foundation
import Testing
@testable import CashTrees_iOS

/// The busy rule for the device (contract G1 and the ringing gate): the pure rule, the snapshot build,
/// the ledger's thread behaviour and silent-call memory, and the wiring points pinned by source guards.
/// `BeamioCallKitManager.callIds` is private, so the publish hooks are pinned by source guards, not by driving the map.
@Suite(.serialized)
struct BeamioNativeBusyTests {
    private let now: CFAbsoluteTime = 1_000_000

    private func busy(_ snapshot: BeamioBusySnapshot, _ callId: String, _ sessionId: String, at time: CFAbsoluteTime? = nil) -> Bool {
        BeamioBusyRule.isBusy(snapshot, excludingCallId: callId, excludingSessionId: sessionId, now: time ?? now)
    }

    private func liveSnapshot(_ ids: Set<String>, uuid: UUID = UUID()) -> BeamioBusySnapshot {
        var snapshot = BeamioBusySnapshot()
        snapshot.live = [BeamioBusySnapshot.Live(uuid: uuid, ids: ids)]
        return snapshot
    }

    /// Prefer live `CashTrees_iOS/` sources; fall back to bundled `.swift.src` under Simulator sandbox.
    private static func productSource(_ name: String) -> String {
        ProductSourceReader.read(name)
    }

    // MARK: rule

    @Test func emptySnapshotNotBusy() {
        #expect(!busy(BeamioBusySnapshot(), "c-new", "s-new"))
    }

    @Test func liveOtherCallIsBusy() {
        #expect(busy(liveSnapshot(["c-a", "s-a"]), "c-b", "s-b"))
    }

    @Test func sameCallNotBusy() {
        #expect(!busy(liveSnapshot(["c-a", "s-a"]), "c-a", "s-a"))
    }

    @Test func sameCallIdDifferentSessionIsSameCall() {
        #expect(!busy(liveSnapshot(["c-a", "s-a"]), "c-a", "s-other"))
    }

    @Test func sameSessionDifferentCallIdIsSameCall() {
        #expect(!busy(liveSnapshot(["c-a", "s-a"]), "c-other", "s-a"))
    }

    @Test func pushAndMailboxSameCallNotBusy() {
        // The push and mailbox copies of one call carry the same callId and sessionId.
        let snapshot = liveSnapshot(["c-push", "s-push"])
        #expect(!busy(snapshot, "c-push", "s-push"))
    }

    @Test func unmappedLiveIsBusyAndNeverExcluded() {
        let snapshot = liveSnapshot([])
        #expect(busy(snapshot, "c-a", "s-a"))
        #expect(busy(snapshot, "", ""))
    }

    @Test func mappedWithoutCallKitNotBusy() {
        var inputs = BeamioBusyInputs()
        inputs.mapped[UUID()] = BeamioBusyIdentity(callId: "c-orphan", sessionId: "s-orphan")
        #expect(!busy(BeamioBusyRule.build(from: inputs), "c-new", "s-new"))
    }

    @Test func reportInFlightIsBusy() {
        var snapshot = BeamioBusySnapshot()
        snapshot.inFlight = [BeamioBusySnapshot.Pending(ids: ["c-pend"], startedAt: now - 1)]
        #expect(busy(snapshot, "c-new", "s-new"))
    }

    @Test func inFlightWindowIsTenSeconds() {
        var nine = BeamioBusySnapshot()
        nine.inFlight = [BeamioBusySnapshot.Pending(ids: ["c-pend"], startedAt: now - 9.9)]
        #expect(busy(nine, "c-new", "s-new"))
        var eleven = BeamioBusySnapshot()
        eleven.inFlight = [BeamioBusySnapshot.Pending(ids: ["c-pend"], startedAt: now - 10.1)]
        #expect(!busy(eleven, "c-new", "s-new"))
    }

    @Test func preparedDialReservationIsBusyOnlyInsideTheTenSecondWindow() {
        var inputs = BeamioBusyInputs()
        inputs.preparedDialReservations["prepare-a"] = now - 9.9
        let active = BeamioBusyRule.build(from: inputs)
        #expect(busy(active, "c-new", "s-new"))
        #expect(!busy(active, "prepare-a", "s-new"))
        inputs.preparedDialReservations["prepare-a"] = now - 10.1
        #expect(!busy(BeamioBusyRule.build(from: inputs), "c-new", "s-new"))
    }

    @Test func startingOutgoingIsBusy() {
        var inputs = BeamioBusyInputs()
        let uuid = UUID()
        inputs.startingOutgoing[uuid] = now - 2
        inputs.mapped[uuid] = BeamioBusyIdentity(callId: "c-dial", sessionId: "s-dial")
        #expect(busy(BeamioBusyRule.build(from: inputs), "c-new", "s-new"))
    }

    @Test func stickyGhostBusyWithinWindowOnly() {
        var within = BeamioBusySnapshot()
        within.ghost = BeamioBusySnapshot.Ghost(ids: ["c-sticky"], since: now - 74)
        #expect(busy(within, "c-new", "s-new"))
        var beyond = BeamioBusySnapshot()
        beyond.ghost = BeamioBusySnapshot.Ghost(ids: ["c-sticky"], since: now - 76)
        #expect(!busy(beyond, "c-new", "s-new"))
    }

    @Test func orphanGhostWithoutIdentityNotBusy() {
        // A sticky with no callId or sessionId cannot be matched or excluded; it must not hold the device.
        var orphan = BeamioBusySnapshot()
        orphan.ghost = BeamioBusySnapshot.Ghost(ids: [], since: now - 5)
        #expect(!busy(orphan, "c-new", "s-new"))
        #expect(!busy(orphan, "", ""))
    }

    @Test func buildOrphanStickyWithoutIdentityNotBusy() {
        // Sticky primary set, CallKit no longer lists it, and no identity was ever recorded.
        var inputs = BeamioBusyInputs()
        inputs.stickyPrimaryUUID = UUID()
        inputs.stickyRingingSnapshot = BeamioBusyIdentity(callId: "", sessionId: "")
        inputs.stickyRingingSince = now - 5
        #expect(!busy(BeamioBusyRule.build(from: inputs), "c-new", "s-new"))
    }

    @Test func buildStickyGhostExpiresAfterSeventyFiveSeconds() {
        var inputs = BeamioBusyInputs()
        inputs.stickyPrimaryUUID = UUID()
        inputs.stickyRingingSnapshot = BeamioBusyIdentity(callId: "c-sticky", sessionId: "s-sticky")
        inputs.stickyRingingSince = now - 74
        #expect(busy(BeamioBusyRule.build(from: inputs), "c-new", "s-new"))
        inputs.stickyRingingSince = now - 76
        #expect(!busy(BeamioBusyRule.build(from: inputs), "c-new", "s-new"))
    }

    @Test func busyRejectPlaceholderDoesNotCount() {
        let uuid = UUID()
        var snapshot = liveSnapshot([], uuid: uuid)
        snapshot.ignoredLive = [uuid]
        #expect(!busy(snapshot, "c-new", "s-new"))
    }

    @Test func endedCallReleasesImmediately() {
        var inputs = BeamioBusyInputs()
        let uuid = UUID()
        inputs.cxCalls = [(uuid: uuid, hasEnded: true)]
        inputs.mapped[uuid] = BeamioBusyIdentity(callId: "c-a", sessionId: "s-a")
        #expect(!busy(BeamioBusyRule.build(from: inputs), "c-new", "s-new"))
    }

    @Test func redialAndThirdCallAfterEndNotBusy() {
        // After the first call ends, a redial from the same caller and a third call both see an empty snapshot.
        let empty = BeamioBusySnapshot()
        #expect(!busy(empty, "c-redial", "s-redial"))
        #expect(!busy(empty, "c-third", "s-third"))
    }

    @Test func sameCallerNewCallIdWhileRingingIsBusy() {
        #expect(busy(liveSnapshot(["c-a1", "s-a1"]), "c-a2", "s-a2"))
    }

    @Test func ownedIdKeepsCallAfterMapClear() {
        // The system ended the mapping, but the owned record and the live call remain.
        var inputs = BeamioBusyInputs()
        let uuid = UUID()
        inputs.cxCalls = [(uuid: uuid, hasEnded: false)]
        inputs.owned[uuid] = "c-own"
        let snapshot = BeamioBusyRule.build(from: inputs)
        #expect(!busy(snapshot, "c-own", "s-own"))
        #expect(busy(snapshot, "c-other", "s-other"))
    }

    // MARK: build

    @Test func buildDropsOrphanMappings() {
        var inputs = BeamioBusyInputs()
        inputs.mapped[UUID()] = BeamioBusyIdentity(callId: "c-orphan", sessionId: "s-orphan")
        let snapshot = BeamioBusyRule.build(from: inputs)
        #expect(snapshot.live.isEmpty)
        #expect(snapshot.inFlight.isEmpty)
        #expect(snapshot.ghost == nil)
    }

    @Test func buildKeepsInFlightWithoutLive() {
        var inputs = BeamioBusyInputs()
        inputs.pendingStartedAt[UUID()] = now - 1
        let snapshot = BeamioBusyRule.build(from: inputs)
        #expect(snapshot.live.isEmpty)
        #expect(snapshot.inFlight.count == 1)
    }

    @Test func buildResolvesIdsFromOwnedAndLastReported() {
        var inputs = BeamioBusyInputs()
        let uuid = UUID()
        inputs.cxCalls = [(uuid: uuid, hasEnded: false)]
        inputs.lastReportedUUID = uuid
        inputs.lastReportedCallId = "c-last"
        let snapshot = BeamioBusyRule.build(from: inputs)
        #expect(snapshot.live.first?.ids == ["c-last"])
    }

    @Test func buildGhostOnlyWhenStickyCallIsNotLive() {
        var inputs = BeamioBusyInputs()
        let uuid = UUID()
        inputs.stickyPrimaryUUID = uuid
        inputs.stickyRingingSnapshot = BeamioBusyIdentity(callId: "c-sticky", sessionId: "s-sticky")
        inputs.stickyRingingSince = now - 5
        #expect(BeamioBusyRule.build(from: inputs).ghost != nil)
        inputs.cxCalls = [(uuid: uuid, hasEnded: false)]
        #expect(BeamioBusyRule.build(from: inputs).ghost == nil)
    }

    // MARK: thread

    @Test func providerNeverWaitsForMain() {
        let provider = BeamioBusyLedger().providerClosure()
        let mainBlocked = DispatchSemaphore(value: 0)
        let releaseMain = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            mainBlocked.signal()
            _ = releaseMain.wait(timeout: .now() + 5)
        }
        _ = mainBlocked.wait(timeout: .now() + 5)
        let answered = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            _ = provider("c-b", "s-b")
            answered.signal()
        }
        let finished = answered.wait(timeout: .now() + 1) == .success
        releaseMain.signal()
        #expect(finished)
    }

    @Test func providerCallableOnMainThread() {
        let provider = BeamioBusyLedger().providerClosure()
        let answered = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            _ = provider("c-b", "s-b")
            answered.signal()
        }
        #expect(answered.wait(timeout: .now() + 1) == .success)
    }

    @Test func readSeesLatestPublishAcrossThreads() {
        let ledger = BeamioBusyLedger()
        let next = liveSnapshot(["c-x"])
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            ledger.publish(next)
            done.signal()
        }
        #expect(done.wait(timeout: .now() + 5) == .success)
        #expect(ledger.read() == next)
    }

    @Test func concurrentPublishReadStress() {
        let ledger = BeamioBusyLedger()
        let first = liveSnapshot(["c-1"])
        let second = liveSnapshot(["c-2"])
        let lock = NSLock()
        var torn = 0
        DispatchQueue.concurrentPerform(iterations: 2000) { index in
            if index % 2 == 0 {
                ledger.publish(index % 4 == 0 ? first : second)
            } else {
                let seen = ledger.read()
                if seen != first && seen != second && seen != BeamioBusySnapshot() {
                    lock.lock()
                    torn += 1
                    lock.unlock()
                }
            }
        }
        #expect(torn == 0)
    }

    // MARK: silent memory and the gate

    @Test func silentKeyRemembered() {
        let ledger = BeamioBusyLedger()
        ledger.publish(liveSnapshot(["c-a"]))
        #expect(ledger.ringingSilenced(callId: "c-b", sessionId: "s-b"))
        ledger.publish(BeamioBusySnapshot())
        #expect(ledger.ringingSilenced(callId: "c-b", sessionId: "s-b"))
    }

    @Test func silentSetCapsAt256FIFO() {
        let ledger = BeamioBusyLedger()
        ledger.publish(liveSnapshot(["c-a"]))
        for index in 0..<257 {
            _ = ledger.ringingSilenced(callId: "c-\(index)", sessionId: "s-\(index)")
        }
        ledger.publish(BeamioBusySnapshot())
        #expect(!ledger.ringingSilenced(callId: "c-0", sessionId: "s-0"))
        #expect(ledger.ringingSilenced(callId: "c-1", sessionId: "s-1"))
    }

    @Test func silentNotPersisted() {
        let first = BeamioBusyLedger()
        first.publish(liveSnapshot(["c-a"]))
        #expect(first.ringingSilenced(callId: "c-b", sessionId: "s-b"))
        #expect(!BeamioBusyLedger().ringingSilenced(callId: "c-b", sessionId: "s-b"))
    }

    @Test func providerAndRingingGateAgree() {
        let ledger = BeamioBusyLedger()
        ledger.publish(liveSnapshot(["c-a"]))
        #expect(ledger.answerForSDK(excludingCallId: "c-b", excludingSessionId: "s-b"))
        ledger.publish(BeamioBusySnapshot())
        #expect(ledger.ringingSilenced(callId: "c-b", sessionId: "s-b"))
    }

    @Test func ringingGateExcludesOwnCall() {
        let ledger = BeamioBusyLedger()
        ledger.publish(liveSnapshot(["c-a", "s-a"]))
        #expect(!ledger.ringingSilenced(callId: "c-a", sessionId: "s-a"))
    }

    @Test func providerRegisteredAtInstall() {
        let original = BeamioBusyProviderBinding.sink
        defer { BeamioBusyProviderBinding.sink = original }
        var captured: ((String, String) -> Bool)?
        BeamioBusyProviderBinding.sink = { captured = $0 }
        BeamioBusyProviderBinding.install()
        #expect(captured != nil)
        #expect(captured?("c-b", "s-b") == BeamioBusyLedger.shared.answerForSDK(excludingCallId: "c-b", excludingSessionId: "s-b"))
    }

    // MARK: wiring (source guards)

    @Test func ringingGateIsAfterTheAnswerableGuard() {
        let text = Self.productSource("BeamioNativeVoiceSignaling.swift")
        let gate = "guard !BeamioBusyLedger.shared.ringingSilenced(callId: offer.callId, sessionId: offer.sessionId) else { return }"
        let answerable = "guard offer.answerable, !offer.callId.isEmpty else { return }"
        guard let gateRange = text.range(of: gate), let answerableRange = text.range(of: answerable) else {
            Issue.record("sendRingingIfNeeded gate or answerable guard not found")
            return
        }
        #expect(answerableRange.upperBound <= gateRange.lowerBound)
    }

    @Test func providerRegisteredBeforeVerdictObserver() {
        let text = Self.productSource("BeamioNativeChatHooks.swift")
        guard let keep = text.range(of: "BeamioConetChatModule.keepListenWhile ="),
              let binding = text.range(of: "BeamioBusyProviderBinding.install()"),
              let verdict = text.range(of: "BeamioConetChatModule.callKeyVerdictObserver =")
        else {
            Issue.record("install() wiring not found")
            return
        }
        #expect(keep.lowerBound < binding.lowerBound)
        #expect(binding.lowerBound < verdict.lowerBound)
    }

    @Test func callChangedPublishesBeforeEndedGuard() {
        let text = Self.productSource("BeamioVoipIncomingBootstrap.swift")
        guard let function = text.range(of: "func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) {") else {
            Issue.record("callChanged not found")
            return
        }
        let rest = text[function.upperBound...]
        guard let publish = rest.range(of: "scheduleBusyPublish()"), let ended = rest.range(of: "guard call.hasEnded else") else {
            Issue.record("callChanged publish or ended guard not found")
            return
        }
        #expect(publish.lowerBound < ended.lowerBound)
    }

    @Test func callIdsSetterSchedulesPublish() {
        let text = Self.productSource("BeamioVoipIncomingBootstrap.swift")
        guard let storage = text.range(of: "callIdsStorage = newValue") else {
            Issue.record("callIds setter not found")
            return
        }
        let window = text[storage.upperBound...].prefix(200)
        #expect(window.contains("scheduleBusyPublish()"))
    }

    // MARK: host gate uses the shared rule

    /// The text from a method signature up to the marker that starts the next member.
    private static func methodBody(_ text: String, from signature: String, to next: String) -> String? {
        guard let start = text.range(of: signature), let end = text[start.upperBound...].range(of: next) else { return nil }
        return String(text[start.lowerBound..<end.lowerBound])
    }

    @Test func hostGateIsOneCallOfTheSharedRule() {
        let text = Self.productSource("BeamioVoipIncomingBootstrap.swift")
        guard let body = Self.methodBody(
            text,
            from: "func isBusyExcluding(callId: String, sessionId: String = \"\") -> Bool {",
            to: "/// Second inbound while ringing/connected"
        ) else {
            Issue.record("isBusyExcluding not found")
            return
        }
        #expect(body.contains("BeamioBusyRule.build(from: gatherBusyInputs())"))
        #expect(body.contains("BeamioBusyRule.isBusy("))
        // The gate has no loop and reads no state of its own: every busy source comes from the shared rule.
        #expect(!body.contains("for "))
        #expect(!body.contains("callObserver"))
        #expect(!body.contains("answeredCallUUIDs"))
    }

    @Test func stickyGateHasNoBranchOutsideTheSharedRule() {
        let text = Self.productSource("BeamioVoipIncomingBootstrap.swift")
        guard let body = Self.methodBody(
            text,
            from: "func isStickyOrBusyExcluding(callId: String, sessionId: String = \"\") -> Bool {",
            to: "/// v27: sticky primary UUID"
        ) else {
            Issue.record("isStickyOrBusyExcluding not found")
            return
        }
        #expect(body.contains("isBusyExcluding(callId: callId, sessionId: sessionId)"))
        // The old sticky branch (no 75 s window, no orphan exclusion) must not be reintroduced beside the rule.
        #expect(!body.contains("hasStickyPrimaryExcluding"))
        #expect(!body.contains("stickyPrimaryUUID"))
        #expect(!body.contains("stickyRingingSnapshot"))
        #expect(!text.contains("func hasStickyPrimaryExcluding"))
    }
}
