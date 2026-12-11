import ConetChatSDK
import CryptoKit
import Foundation
import Testing
@testable import CashTrees_iOS

@Suite(.serialized)
struct VoiceV4MediaEntrySenderTests {
    private final class BundleToken {}
    private static let clientConstantsSHA256 = "e8a1cb3b7b07fdadfa2d330591d6bbbbed9f026e3b2e49b03132f455a73f7eb1"

    private func clientConstantsURL() -> URL? {
        if let bundled = Bundle(for: BundleToken.self).url(forResource: "client-constants", withExtension: "json") {
            return bundled
        }
        var directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        for _ in 0..<12 {
            let candidates = [
                directory.appendingPathComponent("Fixtures/voice-v4/vectors/media/client-constants.json"),
                directory.appendingPathComponent("CashTrees_iOSTests/Fixtures/voice-v4/vectors/media/client-constants.json"),
            ]
            if let found = candidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }) {
                return found
            }
            let parent = directory.deletingLastPathComponent()
            if parent.path == directory.path { break }
            directory = parent
        }
        return nil
    }

    private func relay(_ number: Int) -> BeamioVoiceV3.Relay {
        BeamioVoiceV3.Relay(domain: "ENTRY-\(number)", ip: "192.0.2.\(number)", armor: "armor-\(number)")
    }

    private func sender(_ nodes: [BeamioVoiceV3.Relay], now: Int64 = 1_000) -> VoiceV4MediaEntrySender {
        VoiceV4MediaEntrySender(eligibleEntries: { nodes }, excludedKeys: { [] }, clockMs: { now }, random: { 0 })
    }

    private func result(_ accepted: Bool = false, status: Int? = 200, gotResponse: Bool = true,
                        error: String? = nil, ms: Double = 10) -> VoiceV4MediaPostResult {
        VoiceV4MediaPostResult(accepted: accepted, httpStatus: status, gotResponse: gotResponse,
                               elapsedMs: ms, businessError: error)
    }

    @Test func a1_businessErrorSwitchesWithoutCooldown() {
        let mediaSender = sender([relay(1), relay(2)])
        var used: [String] = []
        let first = mediaSender.sendFrame { node, _ in
            used.append(node.domain)
            return used.count == 1 ? result(error: "pool_full") : result(true)
        }
        #expect(first.accepted)
        #expect(first.attempts == 2)
        #expect(used.count == 2)
        let cases: [(Int, String, String)] = [
            (200, "{\"ok\":false,\"error\":null}", ""),
            (200, "{\"ok\":false,\"error\":123}", ""),
            (200, "{\"ok\":false,\"error\":\"\"}", ""),
            (200, "", ""),
            (500, "{\"ok\":false,\"error\":\"failure\"}", ""),
            (0, "", "timed out"),
        ]
        for (status, body, transportError) in cases {
            let classified = VoiceV4MediaPostResult.classify(httpStatus: status, body: body,
                transportError: transportError, elapsedMs: 10)
            #expect(!classified.accepted)
            #expect(classified.businessError == nil)
            if status > 0 && transportError.isEmpty { #expect(classified.gotResponse) }
            else { #expect(!classified.gotResponse) }
        }
        let business = VoiceV4MediaPostResult.classify(httpStatus: 200,
            body: "{\"ok\":false,\"error\":\"pool_full\"}", transportError: "", elapsedMs: 10)
        #expect(business.businessError == "pool_full")
    }

    @Test func a1_transportFailCoolsAndDropsAfterThreeWithOtherSuccess() {
        let nodes = [relay(1), relay(2)]
        var now: Int64 = 1_000
        let mediaSender = VoiceV4MediaEntrySender(eligibleEntries: { nodes }, excludedKeys: { [] },
                                                   clockMs: { now }, random: { 0 })
        var bad: String?
        var count = 0
        for _ in 0..<40 where count < 3 {
            now += 3_001
            let outcome = mediaSender.sendFrame { node, _ in
                if bad == nil { bad = node.domain }
                if node.domain == bad {
                    count += 1
                    return result(status: 503)
                }
                return result(true)
            }
            #expect(outcome.accepted)
        }
        #expect(count == 3)
        var selectedAfterDrop: [String] = []
        for _ in 0..<20 {
            now += 3_001
            let outcome = mediaSender.sendFrame { node, _ in
                selectedAfterDrop.append(node.domain)
                return result(true)
            }
            #expect(outcome.accepted)
        }
        #expect(!selectedAfterDrop.contains(bad ?? ""))
    }

    @Test func a1_allFailsDoNotDrop() {
        var now: Int64 = 1_000
        let mediaSender = VoiceV4MediaEntrySender(eligibleEntries: { [relay(1)] }, excludedKeys: { [] },
                                                   clockMs: { now }, random: { 0 })
        for _ in 0..<3 {
            now += 3_001
            let outcome = mediaSender.sendFrame { _, _ in result(status: 503) }
            #expect(!outcome.accepted)
            #expect(outcome.attempts == 1)
        }
        now += 3_001
        let next = mediaSender.sendFrame { _, _ in result(true) }
        #expect(next.accepted)
        #expect(next.attempts == 1)
    }

    @Test func a1_notFoundStopsFrameImmediately() {
        let mediaSender = sender([relay(1), relay(2), relay(3)])
        var calls = 0
        let outcome = mediaSender.sendFrame { _, _ in
            calls += 1
            return result(error: "target_voice_session_not_found")
        }
        #expect(!outcome.accepted)
        #expect(calls == 1)
    }

    @Test func a1_ineligibleEntryDisqualifiedImmediately() {
        let node = relay(1)
        var lookups = 0
        let mediaSender = VoiceV4MediaEntrySender(eligibleEntries: {
            lookups += 1
            return lookups == 1 ? [node] : []
        }, excludedKeys: { [] }, clockMs: { 1_000 }, random: { 0 })
        var posted = false
        let outcome = mediaSender.sendFrame { _, _ in posted = true; return result(true) }
        #expect(!outcome.accepted)
        #expect(outcome.attempts == 0)
        #expect(!posted)
        #expect(lookups >= 2)
    }

    @Test func a1_callEndDiscardsPool_andThreeFailsDoNotResetPool() {
        let nodes = [relay(1), relay(2)]
        let mediaSender = sender(nodes)
        var calls = 0
        for _ in 0..<3 {
            let outcome = mediaSender.sendFrame { _, _ in
                calls += 1
                return result(status: 503)
            }
            #expect(!outcome.accepted)
        }
        #expect(calls > 0)
        mediaSender.close()
        #expect(mediaSender.isClosed)
        let afterClose = mediaSender.sendFrame { _, _ in
            Issue.record("closed sender must not post")
            return result(true)
        }
        #expect(afterClose.attempts == 0)
    }

    @Test func p52_u1DerivesTimeoutFromRemainingFrameBudget() {
        let nodes = (1...4).map(relay)
        var now: Int64 = 1_000
        let mediaSender = VoiceV4MediaEntrySender(eligibleEntries: { nodes }, excludedKeys: { [] },
                                                   clockMs: { now }, random: { 0 })
        var timeouts: [Double] = []
        let outcome = mediaSender.sendFrame { _, timeout in
            timeouts.append(timeout)
            let elapsed = timeouts.count < 3 ? 600 : Int((timeout + 0.5) * 1_000)
            now += Int64(elapsed)
            return result(status: 503, gotResponse: false, ms: Double(elapsed))
        }
        #expect(!outcome.accepted)
        #expect(outcome.attempts == 3)
        #expect(timeouts.count == 3)
        #expect(abs(timeouts[0] - 1.0) < 0.0001)
        #expect(abs(timeouts[1] - 0.9) < 0.0001)
        #expect(abs(timeouts[2] - 0.3) < 0.0001)
        #expect(now == 3_000)
    }

    @Test func p52_u2DoesNotStartWhenLessThan600msRemain() {
        var now: Int64 = 1_000
        let mediaSender = VoiceV4MediaEntrySender(eligibleEntries: { [relay(1), relay(2)] }, excludedKeys: { [] },
                                                   clockMs: { now }, random: { 0 })
        var timeouts: [Double] = []
        let outcome = mediaSender.sendFrame { _, timeout in
            timeouts.append(timeout)
            now += 1_500
            return result(status: 0, gotResponse: false, ms: 1_500)
        }
        #expect(!outcome.accepted)
        #expect(outcome.attempts == 1)
        #expect(timeouts == [1.0])
    }

    @Test func p52_u3CapsAttemptsAndElapsedFrameBudget() {
        let nodes = (1...4).map(relay)
        var now: Int64 = 1_000
        let mediaSender = VoiceV4MediaEntrySender(eligibleEntries: { nodes }, excludedKeys: { [] },
                                                   clockMs: { now }, random: { 0 })
        var attempts = 0
        let outcome = mediaSender.sendFrame { _, timeout in
            attempts += 1
            now += 100
            return result(status: 503, gotResponse: false, ms: 100)
        }
        #expect(!outcome.accepted)
        #expect(outcome.attempts == 3)
        #expect(attempts == 3)
        #expect(now - 1_000 <= 2_000)
    }

    @Test func p52_u4TruncatedTimeoutsCoolWithoutCountingTowardDrop() {
        let nodes = [relay(1), relay(2)]
        var now: Int64 = 1_000
        let mediaSender = VoiceV4MediaEntrySender(eligibleEntries: { nodes }, excludedKeys: { [] },
                                                   clockMs: { now }, random: { 0 })
        var truncatedEntries = Set<String>()
        for frameIndex in 0..<3 {
            let outcome = mediaSender.sendFrame { node, timeout in
                if timeout == 1.0 {
                    now += 600
                    return result(status: 0, gotResponse: false, ms: 600)
                }
                truncatedEntries.insert(node.domain)
                let elapsed = Int((timeout + 0.5) * 1_000)
                now += Int64(elapsed)
                return result(status: 0, gotResponse: false, ms: Double(elapsed))
            }
            #expect(!outcome.accepted)
            #expect(outcome.attempts == 2)
            if frameIndex == 0 {
                let immediate = mediaSender.sendFrame { _, _ in
                    Issue.record("cooled entries must not be selected immediately")
                    return result(true)
                }
                #expect(immediate.attempts == 0)
            }
            now += 3_001
        }
        #expect(!truncatedEntries.isEmpty)
        var continued = false
        let afterThreeFrames = mediaSender.sendFrame { _, _ in
            continued = true
            return result(true)
        }
        #expect(afterThreeFrames.accepted)
        #expect(continued)
    }

    @Test func a1_clientConstantsMatchPinnedSDKVector() throws {
        let url = try #require(clientConstantsURL())
        let data = try Data(contentsOf: url)
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        #expect(hash == Self.clientConstantsSHA256)
        let root = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let selection = try #require(root["entrySelectionA1"] as? [String: Any])
        let expected: [String: Double] = [
            "ENTRY_POOL_TARGET": 6, "ENTRY_POOL_MAX_TRIED": 12,
            "ENTRY_BAND_MIN_SAMPLES": 3, "ENTRY_BAND_RATIO": 1,
            "ENTRY_BAND_SLACK_MS": 50, "ENTRY_BAND_MIN_KEEP": 2,
            "ENTRY_BAND_WANT": 3, "ENTRY_BAND_PROBE_EVERY": 8,
            "ENTRY_TRANSPORT_COOLDOWN_MS": 3_000, "ENTRY_TRANSPORT_FAIL_LIMIT": 3,
            "ENTRY_MAX_POSTS_PER_SEC": 15, "ENTRY_FALLBACK_MIN_AVAILABLE": 2,
        ]
        let sdkConstants: [String: Double] = [
            "ENTRY_POOL_TARGET": Double(ENTRY_POOL_TARGET),
            "ENTRY_POOL_MAX_TRIED": Double(ENTRY_POOL_MAX_TRIED),
            "ENTRY_BAND_MIN_SAMPLES": Double(ENTRY_BAND_MIN_SAMPLES),
            "ENTRY_BAND_RATIO": ENTRY_BAND_RATIO,
            "ENTRY_BAND_SLACK_MS": Double(ENTRY_BAND_SLACK_MS),
            "ENTRY_BAND_MIN_KEEP": Double(ENTRY_BAND_MIN_KEEP),
            "ENTRY_BAND_WANT": Double(ENTRY_BAND_WANT),
            "ENTRY_BAND_PROBE_EVERY": Double(ENTRY_BAND_PROBE_EVERY),
            "ENTRY_TRANSPORT_COOLDOWN_MS": Double(ENTRY_TRANSPORT_COOLDOWN_MS),
            "ENTRY_TRANSPORT_FAIL_LIMIT": Double(ENTRY_TRANSPORT_FAIL_LIMIT),
            "ENTRY_MAX_POSTS_PER_SEC": Double(ENTRY_MAX_POSTS_PER_SEC),
            "ENTRY_FALLBACK_MIN_AVAILABLE": Double(ENTRY_FALLBACK_MIN_AVAILABLE),
        ]
        #expect(expected.count == 12)
        #expect(sdkConstants.count == 12)
        for (key, value) in expected {
            #expect(sdkConstants[key] == value)
            if let vectorValue = selection[key] as? NSNumber {
                #expect(vectorValue.doubleValue == value)
            }
        }
        let reorder = try #require(root["reorderBufferA2"] as? [String: Any])
        #expect((reorder["windowFramesDefault"] as? Int) == 8)
        #expect((reorder["windowFramesMax"] as? Int) == 12)
        #expect(BeamioVoiceRxReorderBuffer.defaultHoldMs == 640)
    }
}
