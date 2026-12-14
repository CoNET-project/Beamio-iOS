import Foundation
import Testing
@testable import ConetChatSDK
@testable import CashTrees_iOS

@MainActor
@Suite(.serialized)
struct VoiceV4VerifiedIdentityTests {
    private static let caller = "0x" + String(repeating: "1", count: 40)
    private static let callee = "0x" + String(repeating: "a", count: 40)
    private static let armor = "-----BEGIN PGP PUBLIC KEY BLOCK-----\nstand-in\n-----END PGP PUBLIC KEY BLOCK-----"
    private static let fingerprint = String(repeating: "b", count: 40)

    private final class Probe {
        typealias Update = (callId: String, sessionId: String, tag: String, address: String)
        var updates: [Update] = []
        var requestedAddresses: [String] = []
        var tagCompletions: [(String?) -> Void] = []
    }

    private func offer() -> [String: Any] {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        return [
            "type": "voice_call_offer_v1", "proto": 4,
            "callId": String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(32)),
            "sessionId": String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(32)),
            "from": Self.caller, "to": Self.callee,
            "createdAt": now, "expiresAt": now + 120_000, "timestamp": now,
            "cv": ["tempPgpArmor": Self.armor, "tempPgpFpr": Self.fingerprint],
        ]
    }

    private func verification(failureCode: String? = nil) -> VoiceV4VerificationDependency {
        VoiceV4VerificationDependency(
            verifyOffer: { _, _, _ in true },
            verifyAccept: { _, _, _, _ in true },
            verifyReceivedAccept: { _, _, _, _, _, _, _ in true },
            buildVerifiedAccept: { _, _, _, _, _, _, _, _ in .success([:]) },
            verifyOfferFailureCode: { _, _, _ in failureCode })
    }

    private func system() -> VoiceV4HostCall.SystemIO {
        VoiceV4HostCall.SystemIO(
            hasCall: { false }, isRinging: { _, _ in false },
            report: { _, _, completion in completion(nil) },
            start: { _, _, _ in }, connected: { _, _, _ in }, closeSurface: { _ in },
            deactivateAudio: {}, end: { _, _ in }, legacyEnded: { _, _ in }, mediaReceived: { _, _ in })
    }

    private func audio() -> VoiceV4HostCall.AudioIO {
        VoiceV4HostCall.AudioIO(start: { _ in }, stop: {}, setMuted: { _ in }, play: { _ in })
    }

    private func sender() -> VoiceV4RingingSender {
        VoiceV4RingingSender(dependencies: .init(
            nowMs: { Int64(Date().timeIntervalSince1970 * 1000) },
            localAccount: { Self.callee },
            verifyOfferFailureCode: { _, _, _ in nil },
            prepareCallerMaterial: { _, completion in completion(nil) },
            encryptInner: { _, _, _ in nil },
            sealChatMessage: { _, _, _, _, _ in nil },
            postSealedChatMessage: { _, _ in false }))
    }

    private func host(_ probe: Probe, failureCode: String? = nil) -> VoiceV4HostCall {
        VoiceV4HostCall(
            verification: verification(failureCode: failureCode), system: system(), audio: audio(), ringingSender: sender(),
            updateVerifiedIdentity: { callId, sessionId, tag, address in
                probe.updates.append((callId, sessionId, tag, address))
            },
            fetchExactTag: { address, completion in
                probe.requestedAddresses.append(address)
                probe.tagCompletions.append(completion)
            })
    }

    private func withPointer<T>(_ body: () async throws -> T) async rethrows -> T {
        try await VoiceHostPointerGate.run {
            let saved = BeamioNativeAccountPointer.get()
            _ = VoiceV4FixtureGuardian.install()
            BeamioNativeAccountPointer.set(Self.callee)
            BeamioNativeAccountPointer.acceptRun(Self.callee)
            defer {
                VoiceV4FixtureGuardian.restore()
                BeamioNativeAccountPointer.dropRun()
                if saved.isEmpty { BeamioNativeAccountPointer.clear() } else { BeamioNativeAccountPointer.set(saved) }
            }
            return try await body()
        }
    }

    private func waitFor(_ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(2)
        repeat {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        } while Date() < deadline
        return condition()
    }

    private func mainQueueFence() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    @Test func verifiedOfferRefreshesShortAddressAndExactTagOnce() async {
        await withPointer {
            let probe = Probe()
            let host = host(probe)
            let incoming = offer()
            let callId = incoming["callId"] as! String
            let sessionId = incoming["sessionId"] as! String

            host.retainIncoming(incoming)
            #expect(await waitFor { probe.updates.count == 1 && probe.tagCompletions.count == 1 })
            #expect(probe.requestedAddresses == [Self.caller])
            #expect(probe.updates[0].callId == callId)
            #expect(probe.updates[0].sessionId == sessionId)
            #expect(probe.updates[0].tag.isEmpty)
            #expect(probe.updates[0].address == BeamioIncomingAddressFormat.short(Self.caller))

            probe.tagCompletions[0]("verified-tag")
            await mainQueueFence()
            #expect(probe.updates.count == 2)
            #expect(probe.updates[1].tag == "verified-tag")
            #expect(probe.updates[1].address == BeamioIncomingAddressFormat.short(Self.caller))
            #expect(probe.requestedAddresses.count == 1)
            host.systemReset()
        }
    }

    @Test func delayedTagForReplacedCallIsDropped() async {
        await withPointer {
            let probe = Probe()
            let host = host(probe)
            let first = offer()
            let second = offer()

            host.retainIncoming(first)
            #expect(await waitFor { probe.tagCompletions.count == 1 })
            host.systemReset()
            host.retainIncoming(second)
            #expect(await waitFor { probe.updates.count == 2 && probe.tagCompletions.count == 2 })

            probe.tagCompletions[0]("stale-tag")
            await mainQueueFence()
            #expect(probe.updates.count == 2)
            #expect(host.callScreenIdentity(callId: second["callId"] as! String,
                                            sessionId: second["sessionId"] as! String).tag.isEmpty)
            host.systemReset()
        }
    }

    @Test func delayedTagAfterFinishIsDropped() async {
        await withPointer {
            let probe = Probe()
            let host = host(probe)
            let incoming = offer()
            let callId = incoming["callId"] as! String
            let sessionId = incoming["sessionId"] as! String

            host.retainIncoming(incoming)
            #expect(await waitFor { probe.tagCompletions.count == 1 })
            host.systemReset()
            probe.tagCompletions[0]("too-late")
            await mainQueueFence()
            #expect(probe.updates.count == 1)
            #expect(host.callScreenIdentity(callId: callId, sessionId: sessionId) == .init(tag: "", address: ""))
        }
    }

    @Test func unverifiedOfferDoesNotRefreshIdentity() async {
        await withPointer {
            let probe = Probe()
            let host = host(probe, failureCode: "signature_invalid")
            host.retainIncoming(offer())
            try? await Task.sleep(for: .milliseconds(100))
            #expect(probe.updates.isEmpty)
            #expect(probe.requestedAddresses.isEmpty)
            #expect(probe.tagCompletions.isEmpty)
            host.systemReset()
        }
    }

    @Test func missingExactTagKeepsEmptyTagAndVerifiedShortAddress() async {
        await withPointer {
            let probe = Probe()
            let host = host(probe)
            let incoming = offer()
            let callId = incoming["callId"] as! String
            let sessionId = incoming["sessionId"] as! String

            host.retainIncoming(incoming)
            #expect(await waitFor { probe.tagCompletions.count == 1 })
            let display = host.callScreenIdentity(callId: callId, sessionId: sessionId)
            #expect(display == .init(tag: "", address: BeamioIncomingAddressFormat.short(Self.caller)))
            probe.tagCompletions[0](nil)
            await mainQueueFence()
            #expect(host.callScreenIdentity(callId: callId, sessionId: sessionId) == display)
            host.systemReset()
        }
    }
}
