import Foundation
import Testing
@testable import ConetChatSDK
@testable import CashTrees_iOS

/// Test-only gate for the account pointer. `BeamioNativeAccountPointer` holds one value for the whole process, and
/// Swift Testing runs suites in parallel. A case that sets or reads the pointer runs its whole body inside this gate,
/// so two such cases from different suites never overlap. Nothing here is linked into product code.
actor VoiceHostPointerGate {
    private static let shared = VoiceHostPointerGate()

    private var held = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    private func acquire() async {
        guard held else {
            held = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    /// Hands the gate to the next waiter in arrival order, or frees it when nobody waits.
    private func release() {
        if waiters.isEmpty {
            held = false
        } else {
            waiters.removeFirst().resume()
        }
    }

    /// Runs `body` with the gate held and releases it on return or throw. Do not nest: a body must not call `run` again.
    /// Does **not** hold FixtureGuardian exclusive — ColdRing bodies last minutes; locking Soft/Announce
    /// out for that long caused suite hangs. Soft cases install their own guardian for the brief body.
    static func run<T>(_ body: () async throws -> T) async rethrows -> T {
        await shared.acquire()
        do {
            let value = try await body()
            await shared.release()
            return value
        } catch {
            await shared.release()
            throw error
        }
    }
}

/// Test trait: the test runs inside `VoiceHostPointerGate`. With
/// `clearingPointer`, the account pointer and its key snapshot are cleared inside the gate, at the start of each test,
/// which is what the suites' former `init()` did outside any gate. Attached per `@Test`, not per suite.
struct VoiceHostPointerGated: TestTrait, TestScoping {
    let clearingPointer: Bool

    func provideScope(for test: Test, testCase: Test.Case?,
                      performing function: @concurrent @Sendable () async throws -> Void) async throws {
        try await VoiceHostPointerGate.run {
            if clearingPointer {
                BeamioNativeAccountPointer.clear()
                BeamioNativeKeySnapshot.invalidate()
            }
            try await function()
        }
    }
}

extension Trait where Self == VoiceHostPointerGated {
    static func pointerGated(clearingPointer: Bool = false) -> Self {
        VoiceHostPointerGated(clearingPointer: clearingPointer)
    }
}
