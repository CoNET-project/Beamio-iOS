import ConetChatSDK
import CoreFoundation
import Foundation

struct VoiceV4ShellEntryNode: VoiceEntryNode {
    let relay: BeamioVoiceV3.Relay
    func domain() -> String { relay.domain.uppercased() }
}

struct VoiceV4MediaPostResult {
    let accepted: Bool
    let httpStatus: Int?
    let gotResponse: Bool
    let elapsedMs: Double
    let businessError: String?

    static func classify(httpStatus: Int, body: String, transportError: String, elapsedMs: Int) -> Self {
        let gotResponse = transportError.isEmpty && httpStatus > 0
        var accepted = false
        var businessError: String?
        if gotResponse, httpStatus == 200,
           let data = body.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let rawOK = object["ok"] as? NSNumber, CFGetTypeID(rawOK) == CFBooleanGetTypeID() {
            if rawOK.boolValue {
                accepted = true
            } else if let error = object["error"] as? String {
                let trimmed = error.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { businessError = trimmed }
            }
        }
        return Self(accepted: accepted, httpStatus: httpStatus > 0 ? httpStatus : nil,
                    gotResponse: gotResponse, elapsedMs: Double(max(0, elapsedMs)),
                    businessError: businessError)
    }

}

final class VoiceV4MediaEntrySender {
    struct FrameResult {
        let accepted: Bool
        let terminal: Bool
        let attempts: Int
        let error: String?
    }

    private let lock = NSLock()
    private var closed = false
    private let pool: VoiceEntryPool<VoiceV4ShellEntryNode>
    private let eligibleEntries: () -> [BeamioVoiceV3.Relay]
    private let excludedKeys: () -> Set<String>
    private let clockMs: () -> Int64

    init(eligibleEntries: @escaping () -> [BeamioVoiceV3.Relay],
         excludedKeys: @escaping () -> Set<String>,
         clockMs: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) },
         random: @escaping () -> Double = { Double.random(in: 0..<1) }) {
        self.eligibleEntries = eligibleEntries
        self.excludedKeys = excludedKeys
        self.clockMs = clockMs
        pool = VoiceEntryPool<VoiceV4ShellEntryNode>(pickCandidates: { count, exclude in
            let blocked = Set(exclude.map { $0.uppercased() }).union(excludedKeys().map { $0.uppercased() })
            var seen = Set<String>()
            return eligibleEntries().filter { relay in
                let domain = relay.domain.uppercased()
                return !blocked.contains(domain) && !blocked.contains(relay.ip.uppercased()) && seen.insert(domain).inserted
            }.shuffled().prefix(count).map { VoiceV4ShellEntryNode(relay: $0) }
        }, random: random)
    }

    func close() {
        lock.lock()
        closed = true
        lock.unlock()
    }

    var isClosed: Bool {
        lock.lock(); defer { lock.unlock() }
        return closed
    }

    /// Makes at most three serial POSTs for one frame. The supplied post closure runs off the main queue.
    func sendFrame(post: (BeamioVoiceV3.Relay, Double) -> VoiceV4MediaPostResult) -> FrameResult {
        let frameDeadlineMs = clockMs() + 2_000
        var tried = Set<String>()
        var pendingTransportFailures: [(String, VoiceV4MediaPostResult)] = []
        var attempts = 0
        var invalidSkips = 0
        var succeeded = false
        var terminal = false
        var finalError: String?

        while attempts < 3 && invalidSkips < 6 && !isClosed {
            let blocked = excludedKeys().reduce(into: Set<String>()) { $0.insert($1.uppercased()) }
                .union(tried)
            guard let candidate = pool.next(exclude: blocked, nowMs: clockMs()) else { break }
            let domain = candidate.domain()
            tried.insert(domain)
            let excluded = Set(excludedKeys().map { $0.uppercased() })
            let current = eligibleEntries().first {
                $0.domain.caseInsensitiveCompare(candidate.relay.domain) == .orderedSame &&
                    $0.ip == candidate.relay.ip
            }
            guard let current, !excluded.contains(current.domain.uppercased()),
                  !excluded.contains(current.ip.uppercased()) else {
                pool.disqualify(domain: domain)
                invalidSkips += 1
                continue
            }

            let remainingMs = frameDeadlineMs - clockMs()
            guard remainingMs >= 600 else { break }
            let timeout = min(1.0, Double(remainingMs) / 1_000 - 0.5)
            attempts += 1
            let result = post(current, timeout)
            guard !isClosed else { break }
            finalError = result.businessError
            if result.accepted {
                succeeded = true
                pool.record(domain: domain, ms: result.elapsedMs, ok: true, httpStatus: 200,
                            gotResponse: true, nowMs: clockMs())
                break
            }
            if result.gotResponse, result.httpStatus == 200,
               let code = result.businessError?.trimmingCharacters(in: .whitespacesAndNewlines), !code.isEmpty {
                pool.record(domain: domain, ms: 0, ok: false, httpStatus: 200, gotResponse: true,
                            businessError: code, nowMs: clockMs())
                switch code {
                case "target_voice_session_not_found":
                    break
                case "voice_temp_reused":
                    terminal = true
                case "target_voice_session_closed", "session_conflict", "pool_full", "no_route", "unavailable":
                    continue
                default:
                    break
                }
                break
            }
            pendingTransportFailures.append((domain, result))
        }

        guard !isClosed else { return FrameResult(accepted: false, terminal: false, attempts: attempts, error: finalError) }
        for (domain, result) in pendingTransportFailures {
            guard !isClosed else { break }
            pool.record(domain: domain, ms: 0, ok: false, httpStatus: result.httpStatus,
                        gotResponse: result.gotResponse, frameHadOtherSuccess: succeeded, nowMs: clockMs())
        }
        return FrameResult(accepted: succeeded, terminal: terminal, attempts: attempts, error: finalError)
    }
}
