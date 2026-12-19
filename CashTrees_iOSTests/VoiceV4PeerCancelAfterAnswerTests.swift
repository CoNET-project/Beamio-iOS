@testable import ConetChatSDK
import CryptoKit
import Foundation
import Testing
@testable import CashTrees_iOS

/// A verified pre-connect cancel from the peer (`voice_end_v1` / `voice_call_timeout_v1`) ends a ringing system call and,
/// per protocol section 5A, also a call the user has answered but that is not yet connected. Connected means media
/// authentication has passed (`voiceV4MarkActive`). Each case drives the real path on a fresh host: `retainIncoming`
/// verifies the signed offer, `answered` is the CallKit answer, and `peerCancelled` is the verified cancel.
///
/// Coverage gap: the connected branch (a cancel after `active` must not end the call) needs `VoiceV4RelayTransport` to
/// emit `.active`. That transport is built inside `openTransport` and its `receive` is private, so a host-level test
/// cannot reach `active` without the whole relay stack. That branch is covered by the guard `!call.active` in review only.
@MainActor
@Suite(.serialized)
struct VoiceV4PeerCancelAfterAnswerTests {
    private final class BundleToken {}

    /// Counts `end` calls per callId. The system stand-in runs on the main queue, so the lock keeps the count exact.
    private final class EndProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var ends: [String] = []
        func note(_ callId: String) { lock.lock(); ends.append(callId); lock.unlock() }
        func count(_ callId: String) -> Int { lock.lock(); defer { lock.unlock() }; return ends.filter { $0 == callId }.count }
    }

    private struct Ids {
        let callId: String
        let sessionId: String
    }

    nonisolated private static func randomHex32() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    nonisolated private static func address(_ key: [UInt8]) -> String {
        BeamioNativeEthSigner.address(privateKey: key)!.lowercased()
    }

    /// Same construction as `freshCallerOffer` in VoiceV4ContractTests (the helper there is private). The offer is signed
    /// by the caller key, addressed to the callee, and valid for 120 s from `nowMs`.
    nonisolated private static func freshCallerOffer(to: String, nowMs: Int64, callId: String, sessionId: String,
                                                     key: [UInt8]) -> [String: Any] {
        let from = address(key)
        let expires = nowMs + 120_000
        let temp = "0x" + String(repeating: "d", count: 40)
        let armor: String = {
            if let url = Bundle(for: BundleToken.self).url(forResource: "offer-accept", withExtension: "json"),
               let root = try? JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any],
               let offer = root["offer"] as? [String: Any],
               let cv = offer["cv"] as? [String: Any],
               let a = cv["relayArmor"] as? String { return a }
            return ""
        }()
        func channel(_ role: String, sid: String) -> [String: Any] {
            var ch: [String: Any] = ["sid": sid, "key": "AAAA", "wk": "AAAA", "temp": temp, "tempPgpFpr": "",
                                     "relayArmor": armor]
            var auth: [String: Any] = ["from": from, "validUntil": expires]
            ch["auth"] = auth
            let canonical = BeamioVoiceV4.authCanonical(callId: callId, sessionId: sessionId, role: role, channel: ch)!
            auth["sig"] = BeamioNativeEthSigner.signEip191(privateKey: key, message: canonical)!
            ch["auth"] = auth
            return ch
        }
        var offer: [String: Any] = [
            "type": "voice_call_offer_v1", "proto": 4, "callId": callId, "sessionId": sessionId,
            "from": from, "to": to, "codec": "opus", "createdAt": nowMs, "expiresAt": expires,
            "timestamp": nowMs, "cv": channel("cv", sid: String(repeating: "3", count: 32)),
            "cV": channel("cV", sid: String(repeating: "4", count: 32)),
        ]
        let canonical = BeamioVoiceV4.offerCanonical(offer)!
        offer["sig"] = BeamioNativeEthSigner.signEip191(privateKey: key, message: canonical)!
        return offer
    }

    /// Runs `body` on a callee host that has retained a verified offer from the caller and answered it. The account
    /// pointer and the fixture guardian are set for the case and restored after it, as in VoiceV4ContractTests.
    private func withAnsweredCall(_ body: (VoiceV4HostCall, EndProbe, Ids, String) async throws -> Void) async throws {
        let ids = Ids(callId: Self.randomHex32(), sessionId: Self.randomHex32())
        let eoa = VoiceV4FixtureGuardian.calleeEoa
        let callerKey = [UInt8](repeating: 0x11, count: 32)
        let offer = Self.freshCallerOffer(to: eoa, nowMs: Int64(Date().timeIntervalSince1970 * 1000),
                                          callId: ids.callId, sessionId: ids.sessionId, key: callerKey)
        let probe = EndProbe()
        try await VoiceHostPointerGate.run {
            let savedAccount = BeamioNativeAccountPointer.get()
            let system = VoiceV4HostCall.SystemIO(
                hasCall: { false }, isRinging: { _, _ in false },
                report: { _, _, done in done(nil) }, start: { _, _, _ in },
                connected: { _, _, _ in }, closeSurface: { _ in }, deactivateAudio: {},
                end: { callId, _ in probe.note(callId) }, legacyEnded: { _, _ in }, mediaReceived: { _, _ in })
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
                #expect(VoiceV4FixtureGuardian.verification.verifyOffer(offer, eoa,
                    Int64(Date().timeIntervalSince1970 * 1000)))
                host.retainIncoming(offer)
                for _ in 0..<100 where !host.owns(callId: ids.callId, sessionId: ids.sessionId) {
                    try await Task.sleep(for: .milliseconds(25))
                }
                try #require(host.owns(callId: ids.callId, sessionId: ids.sessionId))
                try #require(host.answered(callId: ids.callId, sessionId: ids.sessionId))
                try await body(host, probe, ids, Self.address(callerKey))
            }
        }
    }

    // MARK: - Answered, not yet connected

    /// RED before the fix: the call is answered (`started`) but not connected, so the old guard `!call.started` ignored
    /// the caller's cancel. §5A: before connect, the cancel is accepted, so the call ends once.
    @Test @MainActor func answeredButNotConnectedIsEndedByThePeersCancel() async throws {
        try await withAnsweredCall { host, probe, ids, caller in
            host.peerCancelled(callId: ids.callId, sessionId: ids.sessionId, from: caller)
            #expect(probe.count(ids.callId) == 1)
            #expect(!host.owns(callId: ids.callId, sessionId: ids.sessionId))
        }
    }

    /// RED before the fix: a second cancel after the first has already ended the call must not end it again.
    @Test @MainActor func answeredButNotConnectedCancelEndsTheCallOnlyOnce() async throws {
        try await withAnsweredCall { host, probe, ids, caller in
            host.peerCancelled(callId: ids.callId, sessionId: ids.sessionId, from: caller)
            host.peerCancelled(callId: ids.callId, sessionId: ids.sessionId, from: caller)
            #expect(probe.count(ids.callId) == 1)
            #expect(!host.owns(callId: ids.callId, sessionId: ids.sessionId))
        }
    }

    // MARK: - Controls: a mismatched cancel never ends the answered call

    /// Control, passes before and after the fix: a cancel with another callId does not touch this call.
    @Test @MainActor func answeredCallIgnoresACancelWithAnotherCallId() async throws {
        try await withAnsweredCall { host, probe, ids, caller in
            host.peerCancelled(callId: Self.randomHex32(), sessionId: ids.sessionId, from: caller)
            #expect(probe.count(ids.callId) == 0)
            #expect(host.owns(callId: ids.callId, sessionId: ids.sessionId))
        }
    }

    /// Control, passes before and after the fix: a cancel with another sessionId does not touch this call.
    @Test @MainActor func answeredCallIgnoresACancelWithAnotherSessionId() async throws {
        try await withAnsweredCall { host, probe, ids, caller in
            host.peerCancelled(callId: ids.callId, sessionId: Self.randomHex32(), from: caller)
            #expect(probe.count(ids.callId) == 0)
            #expect(host.owns(callId: ids.callId, sessionId: ids.sessionId))
        }
    }

    /// Control, passes before and after the fix: a cancel from a sender other than this call's caller does not end it.
    @Test @MainActor func answeredCallIgnoresACancelFromAnotherSender() async throws {
        let stranger = Self.address([UInt8](repeating: 0x22, count: 32))
        try await withAnsweredCall { host, probe, ids, caller in
            #expect(stranger != caller)
            host.peerCancelled(callId: ids.callId, sessionId: ids.sessionId, from: stranger)
            #expect(probe.count(ids.callId) == 0)
            #expect(host.owns(callId: ids.callId, sessionId: ids.sessionId))
        }
    }

    // MARK: - Control: a ringing call, not yet answered

    /// Control, passes before and after the fix: a ringing call (not answered) ends on the caller's cancel.
    @Test @MainActor func ringingCallIsEndedByThePeersCancel() async throws {
        let ids = Ids(callId: Self.randomHex32(), sessionId: Self.randomHex32())
        let eoa = VoiceV4FixtureGuardian.calleeEoa
        let callerKey = [UInt8](repeating: 0x11, count: 32)
        let offer = Self.freshCallerOffer(to: eoa, nowMs: Int64(Date().timeIntervalSince1970 * 1000),
                                          callId: ids.callId, sessionId: ids.sessionId, key: callerKey)
        let probe = EndProbe()
        try await VoiceHostPointerGate.run {
            let savedAccount = BeamioNativeAccountPointer.get()
            let system = VoiceV4HostCall.SystemIO(
                hasCall: { false }, isRinging: { _, _ in false },
                report: { _, _, done in done(nil) }, start: { _, _, _ in },
                connected: { _, _, _ in }, closeSurface: { _ in }, deactivateAudio: {},
                end: { callId, _ in probe.note(callId) }, legacyEnded: { _, _ in }, mediaReceived: { _, _ in })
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
                host.retainIncoming(offer)
                for _ in 0..<100 where !host.owns(callId: ids.callId, sessionId: ids.sessionId) {
                    try await Task.sleep(for: .milliseconds(25))
                }
                try #require(host.owns(callId: ids.callId, sessionId: ids.sessionId))
                host.peerCancelled(callId: ids.callId, sessionId: ids.sessionId, from: Self.address(callerKey))
                #expect(probe.count(ids.callId) == 1)
                #expect(!host.owns(callId: ids.callId, sessionId: ids.sessionId))
            }
        }
    }
}
