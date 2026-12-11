import Foundation
import Testing
@testable import ConetChatSDK
@testable import CashTrees_iOS

/// The CallKit end-lag window. The host reports a call ended to CallKit (`reportHostEnded`), and CallKit keeps listing
/// the call, unended, for a few tens of milliseconds. Such a call must not count as busy: a second call in that window
/// rings. A call the host has not ended, with the same CallKit listing, still counts as busy. The receiver-side cases
/// run the real SDK entry point against the ledger's provider.
@MainActor
@Suite(.serialized)
struct BeamioBusyHostEndedWindowTests {
    nonisolated private static let local = "0x" + String(repeating: "a", count: 40)
    nonisolated private static let caller = "0x" + String(repeating: "b", count: 40)
    nonisolated private static let idDigits = Array("0123456789abcdef")
    nonisolated private static let firstUUID = UUID()
    nonisolated private static let firstCallId = "c-first"
    nonisolated private static let firstSessionId = "s-first"
    nonisolated private static let now: CFAbsoluteTime = 1_000_000

    /// A random 32-digit lowercase hex id.
    private static func randomId() -> String { String((0..<32).map { _ in idDigits.randomElement()! }) }

    /// One CallKit call, still listed and not ended, mapped to the first call's identifiers. The host marks it ended when asked.
    private static func window(hostEnded: Bool) -> BeamioBusyInputs {
        var inputs = BeamioBusyInputs()
        inputs.cxCalls = [(uuid: firstUUID, hasEnded: false)]
        inputs.mapped[firstUUID] = BeamioBusyIdentity(callId: firstCallId, sessionId: firstSessionId)
        if hostEnded { inputs.hostEndedUUIDs = [firstUUID] }
        return inputs
    }

    /// Prefer live `CashTrees_iOS/` sources; fall back to bundled `.swift.src` under Simulator sandbox.
    private static func productSource(_ name: String) -> String {
        ProductSourceReader.read(name)
    }

    @Test func hostEndedCallDoesNotCountAsBusyWhileCallKitStillLists() {
        let snapshot = BeamioBusyRule.build(from: Self.window(hostEnded: true))
        #expect(!BeamioBusyRule.isBusy(snapshot, excludingCallId: "c-second", excludingSessionId: "s-second", now: Self.now))
        let ledger = BeamioBusyLedger()
        ledger.publish(snapshot)
        #expect(!ledger.ringingSilenced(callId: "c-second", sessionId: "s-second", now: Self.now))
    }

    @Test func sameCallNotEndedByHostStillCountsAsBusy() {
        let snapshot = BeamioBusyRule.build(from: Self.window(hostEnded: false))
        #expect(BeamioBusyRule.isBusy(snapshot, excludingCallId: "c-second", excludingSessionId: "s-second", now: Self.now))
        let ledger = BeamioBusyLedger()
        ledger.publish(snapshot)
        #expect(ledger.ringingSilenced(callId: "c-second", sessionId: "s-second", now: Self.now))
    }

    @Test func hostEndedMarkCoversOnlyTheCallItNames() {
        var inputs = Self.window(hostEnded: true)
        let otherUUID = UUID()
        inputs.cxCalls.append((uuid: otherUUID, hasEnded: false))
        inputs.mapped[otherUUID] = BeamioBusyIdentity(callId: "c-other", sessionId: "s-other")
        let snapshot = BeamioBusyRule.build(from: inputs)
        #expect(snapshot.live.count == 1)
        #expect(BeamioBusyRule.isBusy(snapshot, excludingCallId: "c-second", excludingSessionId: "s-second", now: Self.now))
    }

    /// Runs the real judgement entry point with the ledger's provider for `snapshot`, then reports whether the second
    /// call was marked silent at the receiver. The account pointer and the provider are restored afterwards.
    private static func receiverMarksSilent(hostEnded: Bool) async -> Bool {
        await VoiceHostPointerGate.run {
            let savedAccount = BeamioNativeAccountPointer.get()
            BeamioNativeAccountPointer.set(local)
            let ledger = BeamioBusyLedger()
            ledger.publish(BeamioBusyRule.build(from: window(hostEnded: hostEnded)))
            BeamioConetChatModule.setNativeBusyProvider(ledger.providerClosure())
            let second = randomId()
            let session = randomId()
            BeamioConetChatModule.beginIncomingCallKeyJudgement(callId: second, sessionId: session, callerEoa: caller)
            let silent = BeamioNativeBusyGate.isSilentKey(
                BeamioNativeBusyGate.silentKey(localEoa: local, callId: second, sessionId: session)
            )
            BeamioNativeBusyGate.forgetSilent()
            BeamioBusyProviderBinding.install()
            if savedAccount.isEmpty { BeamioNativeAccountPointer.clear() } else { BeamioNativeAccountPointer.set(savedAccount) }
            return silent
        }
    }

    @Test func secondCallRingsAtTheReceiverWhenTheFirstIsHostEnded() async {
        let silent = await Self.receiverMarksSilent(hostEnded: true)
        #expect(!silent)
    }

    @Test func secondCallIsSilentAtTheReceiverWhenTheFirstIsNotHostEnded() async {
        let silent = await Self.receiverMarksSilent(hostEnded: false)
        #expect(silent)
    }

    @Test func hostEndedRecordIsWrittenOnlyByTheHelperAndReadByTheGather() {
        let host = Self.productSource("BeamioVoipIncomingBootstrap.swift")
        // Every host end report goes through `reportHostEnded`, the only place that sends `endedAt:`.
        #expect(host.components(separatedBy: "endedAt: Date()").count - 1 == 1)
        #expect(host.contains("inputs.hostEndedUUIDs = hostEndedUUIDs"))
        #expect(host.contains("hostEndedUUIDs.insert(uuid)"))
        let rule = Self.productSource("BeamioNativeBusy.swift")
        #expect(rule.contains("if inputs.hostEndedUUIDs.contains(call.uuid) { continue }"))
    }
}
