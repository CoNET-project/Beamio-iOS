@testable import ConetChatSDK
import CryptoKit
import Foundation
import Testing
@testable import CashTrees_iOS

/// The web `endSystemCall` on this device's own outgoing call that has not connected (ring-back still playing). The local
/// end ends the system call and the ring-back, once. Each case runs on a fresh host: `pageReady` makes the caller runtime
/// ready, `retainOutgoing` keeps the caller call, and `cancelOutgoingBeforeSetup` is the path the shell's `endSystemCall`
/// branch takes. A callee's ringing call is not reached by this path.
@MainActor
@Suite(.serialized)
struct VoiceV4OutgoingEndSystemCallTests {
    /// Counts `end` calls per callId. The system stand-in runs on the main queue, so the lock keeps the count exact.
    private final class EndProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var ends: [String] = []
        func note(_ callId: String) { lock.lock(); ends.append(callId); lock.unlock() }
        func count(_ callId: String) -> Int { lock.lock(); defer { lock.unlock() }; return ends.filter { $0 == callId }.count }
    }

    nonisolated private static func randomHex32() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    nonisolated private static func address(_ key: [UInt8]) -> String {
        BeamioNativeEthSigner.address(privateKey: key)!.lowercased()
    }

    /// Runs `body` on a fresh host holding one outgoing call from the fixture caller to a peer, not yet connected.
    private func withOutgoingRing(_ body: (VoiceV4HostCall, EndProbe, String, String) async throws -> Void) async throws {
        let callId = Self.randomHex32()
        let sessionId = Self.randomHex32()
        let eoa = VoiceV4FixtureGuardian.callerEoa
        let peer = Self.address([UInt8](repeating: 0x33, count: 32))
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let offer: [String: Any] = [
            "type": "voice_call_offer_v1", "proto": 4, "callId": callId, "sessionId": sessionId,
            "from": eoa, "to": peer, "codec": "opus", "createdAt": nowMs, "expiresAt": nowMs + 120_000,
            "timestamp": nowMs,
        ]
        let probe = EndProbe()
        try await VoiceHostPointerGate.run {
            let savedAccount = BeamioNativeAccountPointer.get()
            let system = VoiceV4HostCall.SystemIO(
                hasCall: { false }, isRinging: { _, _ in false },
                report: { _, _, done in done(nil) }, start: { _, _, _ in },
                connected: { _, _, _ in }, closeSurface: { _ in }, deactivateAudio: {},
                end: { id, _ in probe.note(id) }, legacyEnded: { _, _ in }, mediaReceived: { _, _ in })
            let audio = VoiceV4HostCall.AudioIO(start: { _ in }, stop: {}, setMuted: { _ in }, play: { _ in })
            let host = VoiceV4HostCall(verification: VoiceV4FixtureGuardian.verification, system: system, audio: audio)
            try await VoiceV4FixtureGuardian.withInstalledAsync {
                BeamioNativeAccountPointer.set(eoa)
                BeamioNativeAccountPointer.acceptRun(eoa)
                defer {
                    host.systemReset()
                    BeamioNativeAccountPointer.dropRun()
                    if savedAccount.isEmpty { BeamioNativeAccountPointer.clear() }
                    else { BeamioNativeAccountPointer.set(savedAccount) }
                }
                host.pageReady(eoa: eoa, emit: { _, _ in })
                #expect(host.retainOutgoing(["generation": Self.randomHex32(), "result": ["offer": offer]], reset: {}))
                try #require(host.owns(callId: callId, sessionId: sessionId))
                try await body(host, probe, callId, sessionId)
            }
        }
    }

    /// RED before the fix: the web end ends our unconnected outgoing call once, and that ends the system call.
    @Test @MainActor func unconnectedOutgoingRingIsEndedByTheWebEnd() async throws {
        try await withOutgoingRing { host, probe, callId, sessionId in
            // H43 B2: the native-answer rule is for callee calls only.
            #expect(!host.keepsNativeAnswerFromPage(callId: callId, sessionId: sessionId))
            #expect(host.cancelOutgoingBeforeSetup(callId: callId, sessionId: sessionId))
            #expect(probe.count(callId) == 1)
            #expect(!host.owns(callId: callId, sessionId: sessionId))
        }
    }

    /// RED before the fix: a second web end, after the call has already ended, must not end anything again.
    @Test @MainActor func webEndOfAnOutgoingRingEndsItOnlyOnce() async throws {
        try await withOutgoingRing { host, probe, callId, sessionId in
            #expect(host.cancelOutgoingBeforeSetup(callId: callId, sessionId: sessionId))
            #expect(!host.cancelOutgoingBeforeSetup(callId: callId, sessionId: sessionId))
            #expect(probe.count(callId) == 1)
        }
    }

    /// Control, passes before and after the fix: an end with another callId or another sessionId does nothing.
    @Test @MainActor func webEndWithAnotherIdentityDoesNothing() async throws {
        try await withOutgoingRing { host, probe, callId, sessionId in
            #expect(!host.cancelOutgoingBeforeSetup(callId: Self.randomHex32(), sessionId: sessionId))
            #expect(!host.cancelOutgoingBeforeSetup(callId: callId, sessionId: Self.randomHex32()))
            #expect(probe.count(callId) == 0)
            #expect(host.owns(callId: callId, sessionId: sessionId))
        }
    }
}
