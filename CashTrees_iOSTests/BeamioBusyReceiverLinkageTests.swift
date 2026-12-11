import Foundation
import Testing
@testable import ConetChatSDK
@testable import CashTrees_iOS

/// Receiver-side linkage of the busy gate (contract G1). A second inbound offer that the SDK judges busy must change the
/// receiver's state (its silent key is remembered for this account) and must not reach the verdict observer. The positive
/// control runs the same entry point with no account, where the observer is reached at once, so the negative result is not vacuous.
@MainActor
@Suite(.serialized)
struct BeamioBusyReceiverLinkageTests {
    nonisolated private static let local = "0x" + String(repeating: "a", count: 40)
    nonisolated private static let caller = "0x" + String(repeating: "b", count: 40)
    nonisolated private static let idDigits = Array("0123456789abcdef")

    /// A random 32-digit lowercase hex id.
    private static func randomId() -> String { String((0..<32).map { _ in idDigits.randomElement()! }) }

    /// The callIds the verdict observer received.
    private final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var ids: [String] = []

        func add(_ id: String) {
            lock.lock()
            defer { lock.unlock() }
            ids.append(id)
        }

        func contains(_ id: String) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return ids.contains(id)
        }
    }

    /// Sets the account pointer, the busy answer and the verdict observer for one case, then restores them.
    private static func withReceiver(account: String, busy: Bool, _ body: (Seen) async -> Void) async {
        await VoiceHostPointerGate.run {
            BeamioNativeChatHooks.install()
            let savedAccount = BeamioNativeAccountPointer.get()
            let savedObserver = BeamioConetChatModule.callKeyVerdictObserver
            if account.isEmpty { BeamioNativeAccountPointer.clear() } else { BeamioNativeAccountPointer.set(account) }
            BeamioConetChatModule.setNativeBusyProvider { _, _ in busy }
            let seen = Seen()
            BeamioConetChatModule.callKeyVerdictObserver = { callId, _, _, _ in seen.add(callId) }
            await body(seen)
            BeamioConetChatModule.callKeyVerdictObserver = savedObserver
            BeamioBusyProviderBinding.install()
            if savedAccount.isEmpty { BeamioNativeAccountPointer.clear() } else { BeamioNativeAccountPointer.set(savedAccount) }
        }
    }

    @Test func positiveControlTheObserverIsReachedOnThisEntryPoint() async {
        await Self.withReceiver(account: "", busy: false) { seen in
            let id = Self.randomId()
            BeamioConetChatModule.beginIncomingCallKeyJudgement(callId: id, sessionId: Self.randomId(), callerEoa: Self.caller)
            let deadline = Date().addingTimeInterval(2)
            while !seen.contains(id), Date() < deadline {
                try? await Task.sleep(for: .milliseconds(50))
            }
            #expect(seen.contains(id))
        }
    }

    @Test func busyIncomingIsSilentAndNeverReachesTheObserver() async {
        await Self.withReceiver(account: Self.local, busy: true) { seen in
            let id = Self.randomId()
            let session = Self.randomId()
            BeamioConetChatModule.beginIncomingCallKeyJudgement(callId: id, sessionId: session, callerEoa: Self.caller)
            // Receiver-side transfer: this call is now remembered as silent for this account.
            #expect(BeamioNativeBusyGate.isSilentKey(
                BeamioNativeBusyGate.silentKey(localEoa: Self.local, callId: id, sessionId: session)
            ))
            // Silent: no verdict reaches the observer, even after a judgement would have had time to answer.
            try? await Task.sleep(for: .milliseconds(500))
            #expect(!seen.contains(id))
            BeamioNativeBusyGate.forgetSilent()
        }
    }
}
