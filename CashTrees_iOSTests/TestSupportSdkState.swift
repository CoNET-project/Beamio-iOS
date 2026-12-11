import Foundation
import Testing
@testable import ConetChatSDK

/// Test support for suites that run against the chat SDK's current behaviour.
enum TestSupportSdkState {
    /// The SDK's verification host (a hidden WKWebView with ethers/openpgp) must be ready before a test verifies a signature with it.
    /// In a full parallel run each simulator clone boots its own host and can miss a short first-call timeout, so this waits for
    /// readiness through the SDK's product call `ensureReady`, retrying until the deadline, and records the failure if the host
    /// never becomes ready. The host's own diagnostic lines are collected from the first call on (HostDiagnostics), for the intermittent-failure evidence.
    @MainActor
    static func requireVerificationHost(timeoutSeconds: TimeInterval = 90) async -> Bool {
        HostDiagnostics.shared.startIfNeeded()
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        var attempts = 0
        var ready = false
        while Date() < deadline {
            attempts += 1
            ready = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                BeamioOpenPgpHost.shared.ensureReady { cont.resume(returning: $0) }
            }
            if ready { break }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        if !ready {
            Issue.record(Comment(rawValue: "SDK verification host not ready after \(attempts) attempt(s) within \(Int(timeoutSeconds)) s\n" + HostDiagnostics.shared.issueText(nil)))
        }
        return ready
    }

    /// A positive host-dependent check failed (nil or false where the sample must verify). Records one Issue with the error of the
    /// failed call when the caller has it, otherwise with the error of one direct probe verification of a known public vector made now,
    /// and the last 40 host diagnostic lines (times and states only; no content, keys, signatures or addresses).
    @MainActor
    static func recordHostFailure(_ context: String, error: Error? = nil) async {
        var err = error
        if err == nil { err = await probeVerification() }
        Issue.record(Comment(rawValue: "[\(context)] " + HostDiagnostics.shared.issueText(err)))
    }

    /// Public test vector (voice_call_offer_v1 rev2, VoiceCallOfferVectorTests): only its error, if any, is kept.
    private static let probeText = "CoNET voice_call_offer_v3\ncallId:vt-call-0001\nsessionId:vt-session-0001\nto:0x000000000000000000000000000000000000dead\ncreatedAt:1795217195851\nexpiresAt:1795218095851\ntimestamp:1795217195851\ncodec:audio/pcm;rate=16000\ncallerPgp:VEVTVC1GSVhUVVJFLVBHUC1BUk1PUi1OT1QtQS1SRUFMLUtFWQ==\ncallerRoute:VEVTVC1GSVhUVVJFLVJPVVRFLU5PVC1BLVJFQUwtS0VZ"
    private static let probeSignature = "0xf814f04f44d3342c013041364877442c7f0de864e092ca16c72dd30a4531422328b05dc310274b8e05c23e247c3437d912db10eb2af05a11c1b2899375a51d8c1c"

    @MainActor
    private static func probeVerification() async -> Error? {
        await withCheckedContinuation { (cont: CheckedContinuation<Error?, Never>) in
            BeamioOpenPgpHost.shared.verifyMessage(text: probeText, signature: probeSignature) { result in
                if case .failure(let e) = result { cont.resume(returning: e) } else { cont.resume(returning: nil) }
            }
        }
    }
}

/// Collects BeamioOpenPgpHost.diagnostics lines (boot start, host ready, boot timeout, boot retry, watchdog, host reset, torn down, call gave up)
/// with a relative time, and forwards each line to the sink that was set before. Small copy of the SDK test target's
/// OpenPgpHostDiagnosticsRecorder (chat SDK), which the shell test target cannot import.
/// Product-path helpers for the tests that need a session in G2 without a test seam: the shell's `init` through `handleCommand`, and the
/// product logout that ends the session again.
enum PublicInitPath {
    /// Collects what `handleCommand` emits. The outputs are delivered on the main queue, as the shell receives them.
    final class EventSink {
        private var outputs: [[String: Any]] = []
        func emit(_ payload: [String: Any]) { outputs.append(payload) }
        private func event(_ out: [String: Any]) -> [String: Any]? { out["event"] as? [String: Any] }
        /// The ok flag of the ack of `reqId`, nil while no ack has arrived.
        func ack(_ reqId: Int) -> Bool? {
            for out in outputs {
                guard let e = event(out), e["type"] as? String == "ack", e["reqId"] as? Int == reqId else { continue }
                return e["ok"] as? Bool
            }
            return nil
        }
        func hasReady(_ reqId: Int) -> Bool {
            outputs.contains { out in
                guard let e = event(out) else { return false }
                return e["type"] as? String == "ready" && e["reqId"] as? Int == reqId
            }
        }
    }

    /// The `init` the shell sends: with the account's key in the native store, the init reads it back, starts the session and answers `ready`.
    /// Returns the ok flag of the ack of `reqId` (nil when no ack arrived: a successful init has none) and whether the `ready` event followed it.
    @MainActor
    static func initAccount(eoa: String, reqId: Int, nodes: [[String: Any]]) async throws -> (ackOk: Bool?, ready: Bool) {
        let sink = EventSink()
        let previousObserver = BeamioConetChatModule.nativeObserver
        BeamioConetChatModule.nativeObserver = sink.emit
        defer { BeamioConetChatModule.nativeObserver = previousObserver }
        BeamioConetChatModule.handleCommand(
            ["type": "init", "reqId": reqId,
             "payload": ["identity": ["eoaAddress": eoa] as [String: Any], "nodes": nodes] as [String: Any]] as [String: Any],
            emit: sink.emit)
        for _ in 0..<100 {
            // a successful init is answered by the `ready` event alone (no ok ack); a refusal is a failed ack
            if sink.hasReady(reqId) || sink.ack(reqId) != nil { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        return (sink.ack(reqId), sink.hasReady(reqId))
    }

    /// Ends the session of the test through the product logout path (the keys are wiped, the session ends) and clears the account pointer.
    @MainActor
    static func endAccountSession() {
        BeamioPasscodeSession.shared.lockAll(reason: .logout)
        BeamioNativeAccountPointer.clear()
    }
}

final class HostDiagnostics: @unchecked Sendable {
    static let shared = HostDiagnostics()
    private let lock = NSLock()
    private var storage: [String] = []
    private var started = Date()
    private var running = false

    func startIfNeeded() {
        lock.lock(); defer { lock.unlock() }
        guard !running else { return }
        running = true
        started = Date()
        let previous = BeamioOpenPgpHost.diagnostics
        BeamioOpenPgpHost.diagnostics = { [weak self] line in
            if let self {
                self.lock.lock()
                self.storage.append(String(format: "+%6.2fs ", Date().timeIntervalSince(self.started)) + line)
                if self.storage.count > 400 { self.storage.removeFirst(self.storage.count - 400) }
                self.lock.unlock()
            }
            previous?(line)
        }
    }

    var lines: [String] { lock.lock(); defer { lock.unlock() }; return storage }

    /// The failure class of a host call error, from its code (-1 boot timeout, -7 watchdog, -8 torn down, -3 not ready).
    static func describe(_ error: Error) -> String {
        let ns = error as NSError
        guard ns.domain == "BeamioOpenPgp" else { return "other(\(ns.domain) \(ns.code))" }
        let unavailable = BeamioOpenPgpHost.isHostUnavailable(error) ? " unavailable" : ""
        switch ns.code {
        case -1: return "BeamioOpenPgp -1 boot timeout\(unavailable)"
        case -2: return "BeamioOpenPgp -2 scripts missing"
        case -3: return "BeamioOpenPgp -3 not ready"
        case -7: return "BeamioOpenPgp -7 call stuck (watchdog)\(unavailable)"
        case -8: return "BeamioOpenPgp -8 torn down (lock, logout or account switch)"
        default: return "BeamioOpenPgp \(ns.code)"
        }
    }

    func issueText(_ error: Error?, limit: Int = 40) -> String {
        let head = error.map { Self.describe($0) } ?? "no host error (probe verified)"
        let tail = lines.suffix(limit)
        return "host: \(head); diag lines \(tail.count):\n" + tail.joined(separator: "\n")
    }
}
