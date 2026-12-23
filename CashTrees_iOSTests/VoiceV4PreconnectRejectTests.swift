import Foundation
import Testing
@testable import ConetChatSDK
@testable import CashTrees_iOS

/// Reject before connecting, sent by the native host: a user decline on the system surface or lock screen, a decline
/// after the app was killed, and the busy reply to a second call. Each case drives the real ring path
/// (`retainIncoming` verifies the offer) on a fresh host with a stand-in system. The reject binding and the post are
/// replaced by stand-ins, so nothing leaves the process. A local deadline or a CallKit end at the ring time sends nothing.
@MainActor
@Suite(.serialized)
struct VoiceV4PreconnectRejectTests {
    private final class BundleToken {}

    /// The cases use fixed call ids, and the persisted voice markers outlive a run on a reused simulator. Clear them before
    /// each case (Swift Testing builds a new suite instance per case), so a leftover end marker cannot silence a ring.
    init() {
        for key in ["beamio.voice.strictEnded", "beamio.voice.locallyEnded", "beamio.voice.remoteEnded", "beamio.voice.busyRejected"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    nonisolated private static let callee = "0x" + String(repeating: "a", count: 40)
    nonisolated private static let tempAddress = "0x" + String(repeating: "d", count: 40)
    nonisolated private static let sessionId = String(repeating: "9", count: 16) + String(repeating: "4", count: 16)

    nonisolated private static func hex(_ digit: Character) -> String { String(repeating: String(digit), count: 32) }

    nonisolated private static func nowMs() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    /// B6: every offer channel needs `relayArmor` for `offerCanonical`. Use the wire fixture armor (same as ContractTests).
    nonisolated private static func fixtureRelayArmor() -> String {
        if let url = Bundle(for: BundleToken.self).url(forResource: "offer-accept", withExtension: "json"),
           let root = try? JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any],
           let offer = root["offer"] as? [String: Any],
           let cv = offer["cv"] as? [String: Any],
           let armor = cv["relayArmor"] as? String, !armor.isEmpty {
            return armor
        }
        return ""
    }

    /// Non-guardian OpenPGP public armor from `offer-accept.json` (`cv.tempPgpArmor`): valid armor format,
    /// not in `infra-node-table.json`, so production `verifyOfferFailureCode` returns `relay_key_check_failed`.
    nonisolated private static func fixtureTempArmor() -> String {
        if let url = Bundle(for: BundleToken.self).url(forResource: "offer-accept", withExtension: "json"),
           let root = try? JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any],
           let offer = root["offer"] as? [String: Any],
           let cv = offer["cv"] as? [String: Any],
           let armor = cv["tempPgpArmor"] as? String, !armor.isEmpty {
            return armor
        }
        return ""
    }

    /// The account pointer is shared by every suite in the process. Set it for one case and restore it after.
    /// The whole case runs inside `VoiceHostPointerGate`, so it never overlaps a case of another gated suite.
    private func withPointer<T>(_ eoa: String, _ body: () async throws -> T) async rethrows -> T {
        try await VoiceHostPointerGate.run {
            let saved = BeamioNativeAccountPointer.get()
            let seeded = VoiceV4FixtureGuardian.install()
            #expect(seeded > 0, "VoiceV4FixtureGuardian.install produced 0 SiNodes")
            BeamioNativeAccountPointer.set(eoa)
            BeamioNativeAccountPointer.acceptRun(eoa)
            defer {
                VoiceV4FixtureGuardian.restore()
                BeamioNativeAccountPointer.dropRun()
                if saved.isEmpty { BeamioNativeAccountPointer.clear() } else { BeamioNativeAccountPointer.set(saved) }
            }
            return try await body()
        }
    }

    nonisolated private static func freshKey() -> [UInt8] {
        while true {
            let bytes = (0..<32).map { _ in UInt8.random(in: 0...255) }
            if BeamioNativeEthSigner.isValidKey(bytes) { return bytes }
        }
    }

    nonisolated private static func address(of key: [UInt8]) -> String {
        guard let addr = BeamioNativeEthSigner.address(privateKey: key)?.lowercased() else {
            Issue.record("VoiceV4PreconnectRejectTests: address(privateKey:) returned nil")
            return ""
        }
        return addr
    }

    /// An offer from `key` to `to` whose channel and offer signatures pass `BeamioVoiceV4.verifyOffer` now.
    nonisolated private static func signedOffer(callId: String, sessionId: String, key: [UInt8], to: String,
                                                createdAt: Int64, relayArmor: String? = nil) -> [String: Any] {
        let from = address(of: key)
        let expires = createdAt + 120_000
        let armor = relayArmor ?? fixtureRelayArmor()
        func channel(_ role: String, sid: String) -> [String: Any] {
            var ch: [String: Any] = ["sid": sid, "key": "AAAA", "wk": "AAAA", "temp": tempAddress, "tempPgpFpr": "",
                                     "relayArmor": armor]
            var auth: [String: Any] = ["from": from, "validUntil": expires]
            ch["auth"] = auth
            guard let canonical = BeamioVoiceV4.authCanonical(callId: callId, sessionId: sessionId, role: role, channel: ch),
                  let sig = BeamioNativeEthSigner.signEip191(privateKey: key, message: canonical) else {
                Issue.record("VoiceV4PreconnectRejectTests: authCanonical/signEip191 failed")
                return ch
            }
            auth["sig"] = sig
            ch["auth"] = auth
            return ch
        }
        var offer: [String: Any] = [
            "type": "voice_call_offer_v1", "proto": 4, "callId": callId, "sessionId": sessionId,
            "from": from, "to": to, "codec": "opus", "createdAt": createdAt, "expiresAt": expires,
            "timestamp": createdAt, "cv": channel("cv", sid: hex("3")), "cV": channel("cV", sid: hex("4")),
        ]
        guard let canonical = BeamioVoiceV4.offerCanonical(offer),
              let sig = BeamioNativeEthSigner.signEip191(privateKey: key, message: canonical) else {
            Issue.record("VoiceV4PreconnectRejectTests: offerCanonical/signEip191 failed")
            return offer
        }
        offer["sig"] = sig
        return offer
    }

    /// The mailbox line for an offer: an envelope whose signed text is the offer, signed by `key`.
    nonisolated private static func envelopeLine(_ offer: [String: Any], key: [UInt8]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: offer, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8),
              let sig = BeamioNativeEthSigner.signEip191(privateKey: key, message: text) else {
            Issue.record("VoiceV4PreconnectRejectTests: envelope serialization failed")
            return ""
        }
        let envelope: [String: Any] = ["text": text, "signMessage": sig, "from": address(of: key)]
        guard let line = try? JSONSerialization.data(withJSONObject: envelope, options: [.sortedKeys]),
              let result = String(data: line, encoding: .utf8) else {
            Issue.record("VoiceV4PreconnectRejectTests: outer envelope serialization failed")
            return ""
        }
        return result
    }

    /// Counts the stand-in system calls. The host reports from the main queue; the lock keeps the reads simple.
    nonisolated private final class SystemProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var counts: [String: Int] = [:]
        private var hasCall = false

        func setHasCall(_ value: Bool) { lock.lock(); hasCall = value; lock.unlock() }
        func hasCallNow() -> Bool { lock.lock(); defer { lock.unlock() }; return hasCall }
        func bump(_ key: String) { lock.lock(); counts[key, default: 0] += 1; lock.unlock() }
        func count(_ key: String) -> Int { lock.lock(); defer { lock.unlock() }; return counts[key] ?? 0 }
    }

    /// Records each reject the helper prepares or posts, as "callId|reason". Posts run off the main queue.
    nonisolated private final class RejectProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var prepared: [String] = []
        private var posted: [String] = []
        private var succeeds = true

        func setPostSucceeds(_ value: Bool) { lock.lock(); succeeds = value; lock.unlock() }
        func notePrepared(_ id: String) { lock.lock(); prepared.append(id); lock.unlock() }
        func notePosted(_ id: String) -> Bool {
            lock.lock(); defer { lock.unlock() }
            posted.append(id)
            return succeeds
        }
        func postedCount(callId: String, reason: String) -> Int {
            lock.lock(); defer { lock.unlock() }
            return posted.filter { $0 == "\(callId)|\(reason)" }.count
        }
        func preparedCount(callId: String, reason: String) -> Int {
            lock.lock(); defer { lock.unlock() }
            return prepared.filter { $0 == "\(callId)|\(reason)" }.count
        }
    }

    /// Replaces the reject binding and the post for one case, then restores them. The reject text is "callId|reason",
    /// so every post can be matched to the call and the reason it was prepared for.
    private func withRejectStandIns<T>(_ probe: RejectProbe, _ body: () async throws -> T) async rethrows -> T {
        let savedBinding = VoiceV4PreconnectRejectSeam.binding
        let savedPost = VoiceV4PreconnectRejectSender.postPrepared
        VoiceV4PreconnectRejectSeam.binding = { offer, reason, completion in
            let callId = offer["callId"] as? String ?? ""
            probe.notePrepared("\(callId)|\(reason)")
            completion(CashTrees_iOS.VoiceV4PreparedReject(text: "\(callId)|\(reason)", localEoa: Self.callee,
                                             callerUserPgp: "stand-in-user-pgp", callerRoute: "stand-in-route"))
        }
        VoiceV4PreconnectRejectSender.postPrepared = { prepared in probe.notePosted(prepared.text) }
        defer {
            VoiceV4PreconnectRejectSeam.binding = savedBinding
            VoiceV4PreconnectRejectSender.postPrepared = savedPost
        }
        return try await body()
    }

    nonisolated private static func stubSystem(_ probe: SystemProbe, ringing: Bool = false) -> VoiceV4HostCall.SystemIO {
        VoiceV4HostCall.SystemIO(
            hasCall: { probe.hasCallNow() },
            isRinging: { _, _ in ringing },
            report: { _, _, done in probe.bump("report"); done(nil) },
            start: { _, _, _ in probe.bump("start") },
            connected: { _, _, _ in },
            closeSurface: { _ in },
            deactivateAudio: {},
            end: { _, _ in probe.bump("end") },
            legacyEnded: { _, _ in },
            mediaReceived: { _, _ in })
    }

    nonisolated private static func stubAudio() -> VoiceV4HostCall.AudioIO {
        VoiceV4HostCall.AudioIO(start: { _ in }, stop: {}, setMuted: { _ in }, play: { _ in })
    }

    private static func waitFor(_ seconds: Double = 2, until condition: () -> Bool) async -> Bool {
        let until = Date().addingTimeInterval(seconds)
        repeat {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        } while Date() < until
        return condition()
    }

    // MARK: - User decline before connecting

    @Test func userDeclineOfARingingCallSendsOneDeclinedRejectAndEndsTheRing() async {
        let key = Self.freshKey()
        let callId = Self.hex("6")
        let rejects = RejectProbe()
        await withPointer(Self.callee) {
            await withRejectStandIns(rejects) {
                let system = SystemProbe()
                let host = VoiceV4HostCall(verification: VoiceV4FixtureGuardian.verification, system: Self.stubSystem(system), audio: Self.stubAudio())
                host.retainIncoming(Self.signedOffer(callId: callId, sessionId: Self.sessionId, key: key,
                                                     to: Self.callee, createdAt: Self.nowMs()))
                #expect(await Self.waitFor { system.count("report") == 1 })
                host.systemEnded(callId: callId, sessionId: Self.sessionId, userDeclined: true)
                #expect(await Self.waitFor { rejects.postedCount(callId: callId, reason: "declined") == 1 })
                // CallKit has already ended this call, so the host does not end it again.
                #expect(system.count("end") == 0)
                // A second end of the same call finds no owned call, so it sends nothing more.
                host.systemEnded(callId: callId, sessionId: Self.sessionId, userDeclined: true)
                try? await Task.sleep(for: .milliseconds(200))
                #expect(rejects.postedCount(callId: callId, reason: "declined") == 1)
            }
        }
    }

    @Test func aSilentLocalEndOrACallKitEndAtRingTimeSendsNothing() async {
        let key = Self.freshKey()
        let callId = Self.hex("7")
        let rejects = RejectProbe()
        await withPointer(Self.callee) {
            await withRejectStandIns(rejects) {
                let system = SystemProbe()
                let host = VoiceV4HostCall(verification: VoiceV4FixtureGuardian.verification, system: Self.stubSystem(system), audio: Self.stubAudio())
                host.retainIncoming(Self.signedOffer(callId: callId, sessionId: Self.sessionId, key: key,
                                                     to: Self.callee, createdAt: Self.nowMs()))
                #expect(await Self.waitFor { system.count("report") == 1 })
                host.systemEnded(callId: callId, sessionId: Self.sessionId, userDeclined: false)
                try? await Task.sleep(for: .milliseconds(300))
                #expect(rejects.postedCount(callId: callId, reason: "declined") == 0)
                // The system end already happened on the CallKit side, so the host does not end it again.
                #expect(system.count("end") == 0)
            }
        }
    }

    @Test func aRingPastItsLocalDeadlineIsATimeoutAndSendsNothing() async {
        let key = Self.freshKey()
        let callId = Self.hex("8")
        let rejects = RejectProbe()
        await withPointer(Self.callee) {
            await withRejectStandIns(rejects) {
                let system = SystemProbe()
                let host = VoiceV4HostCall(verification: VoiceV4FixtureGuardian.verification, system: Self.stubSystem(system), audio: Self.stubAudio())
                // The deadline is min(expiresAt, createdAt + 60 s): about 500 ms from now, before the 1 s timer fires.
                host.retainIncoming(Self.signedOffer(callId: callId, sessionId: Self.sessionId, key: key,
                                                     to: Self.callee, createdAt: Self.nowMs() - 59_500))
                #expect(await Self.waitFor { system.count("report") == 1 })
                try? await Task.sleep(for: .milliseconds(700))
                host.systemEnded(callId: callId, sessionId: Self.sessionId, userDeclined: true)
                try? await Task.sleep(for: .milliseconds(200))
                #expect(rejects.postedCount(callId: callId, reason: "declined") == 0)
            }
        }
    }

    @Test func aCallerCancelBeforeConnectSendsNothing() async {
        let key = Self.freshKey()
        let callId = Self.hex("9")
        let rejects = RejectProbe()
        await withPointer(Self.callee) {
            await withRejectStandIns(rejects) {
                let system = SystemProbe()
                let host = VoiceV4HostCall(verification: VoiceV4FixtureGuardian.verification, system: Self.stubSystem(system), audio: Self.stubAudio())
                host.retainIncoming(Self.signedOffer(callId: callId, sessionId: Self.sessionId, key: key,
                                                     to: Self.callee, createdAt: Self.nowMs()))
                #expect(await Self.waitFor { system.count("report") == 1 })
                host.peerCancelled(callId: callId, sessionId: Self.sessionId, from: Self.address(of: key))
                #expect(system.count("end") == 1)
                try? await Task.sleep(for: .milliseconds(300))
                #expect(rejects.postedCount(callId: callId, reason: "declined") == 0)
            }
        }
    }

    // MARK: - Decline after the app was killed

    @Test func killedProcessDeclineRejectsTheVerifiedOfferOnceAndNeverRings() async {
        let key = Self.freshKey()
        let callId = Self.hex("a")
        let rejects = RejectProbe()
        await withPointer(Self.callee) {
            await withRejectStandIns(rejects) {
                let system = SystemProbe()
                let host = VoiceV4HostCall(verification: VoiceV4FixtureGuardian.verification, system: Self.stubSystem(system), audio: Self.stubAudio())
                let offer = Self.signedOffer(callId: callId, sessionId: Self.sessionId, key: key, to: Self.callee,
                                             createdAt: Self.nowMs())
                VoiceV4PreconnectRejectSender.registerKillPathDecline(callId: callId, sessionId: Self.sessionId,
                                                                      endedBefore: false, nowMs: Self.nowMs())
                host.receiveFetchedOffer(line: Self.envelopeLine(offer, key: key), armor: "stand-in",
                                         callId: callId, sessionId: Self.sessionId, decryptEoa: Self.callee)
                #expect(await Self.waitFor { rejects.postedCount(callId: callId, reason: "declined") == 1 })
                #expect(system.count("report") == 0)
            }
        }
    }

    @Test func killedProcessDeclineAfterThePeerEndedSendsNothingAndDoesNotRing() async {
        let key = Self.freshKey()
        let callId = Self.hex("b")
        let rejects = RejectProbe()
        await withPointer(Self.callee) {
            await withRejectStandIns(rejects) {
                let system = SystemProbe()
                let host = VoiceV4HostCall(verification: VoiceV4FixtureGuardian.verification, system: Self.stubSystem(system), audio: Self.stubAudio())
                let offer = Self.signedOffer(callId: callId, sessionId: Self.sessionId, key: key, to: Self.callee,
                                             createdAt: Self.nowMs())
                // The call ended first (for example a caller cancel). The end is read before the local end mark.
                BeamioNativeVoiceSignaling.markStrictEnded(callId: callId, sessionId: Self.sessionId)
                VoiceV4PreconnectRejectSender.registerKillPathDecline(callId: callId, sessionId: Self.sessionId,
                    endedBefore: VoiceV4HostCall.hasEnded(callId: callId, sessionId: Self.sessionId),
                    nowMs: Self.nowMs())
                host.receiveFetchedOffer(line: Self.envelopeLine(offer, key: key), armor: "stand-in",
                                         callId: callId, sessionId: Self.sessionId, decryptEoa: Self.callee)
                try? await Task.sleep(for: .milliseconds(300))
                #expect(rejects.postedCount(callId: callId, reason: "declined") == 0)
                #expect(system.count("report") == 0)
            }
        }
    }

    // MARK: - Busy reply

    @Test func aSecondCallWhileTheFirstRingsIsRejectedBusyAndDoesNotRing() async {
        let key = Self.freshKey()
        let first = Self.hex("c")
        let second = Self.hex("d")
        let rejects = RejectProbe()
        await withPointer(Self.callee) {
            await withRejectStandIns(rejects) {
                let system = SystemProbe()
                let host = VoiceV4HostCall(verification: VoiceV4FixtureGuardian.verification, system: Self.stubSystem(system), audio: Self.stubAudio())
                host.retainIncoming(Self.signedOffer(callId: first, sessionId: Self.sessionId, key: key,
                                                     to: Self.callee, createdAt: Self.nowMs()))
                #expect(await Self.waitFor { system.count("report") == 1 })
                let laterOffer = Self.signedOffer(callId: second, sessionId: Self.sessionId, key: key,
                                                  to: Self.callee, createdAt: Self.nowMs())
                host.retainIncoming(laterOffer)
                #expect(await Self.waitFor { rejects.postedCount(callId: second, reason: "busy") == 1 })
                #expect(system.count("report") == 1)
                // The same second call delivered again is answered once.
                host.retainIncoming(laterOffer)
                try? await Task.sleep(for: .milliseconds(200))
                #expect(rejects.postedCount(callId: second, reason: "busy") == 1)
                // The first ring is untouched: its own redelivery neither rings again nor draws a busy reply.
                host.retainIncoming(Self.signedOffer(callId: first, sessionId: Self.sessionId, key: key,
                                                     to: Self.callee, createdAt: Self.nowMs()))
                try? await Task.sleep(for: .milliseconds(200))
                #expect(system.count("report") == 1)
                #expect(rejects.postedCount(callId: first, reason: "busy") == 0)
            }
        }
    }

    @Test func aCallThatArrivesWhileTheSystemHasAnotherCallIsRejectedBusy() async {
        let key = Self.freshKey()
        let callId = Self.hex("e")
        let rejects = RejectProbe()
        await withPointer(Self.callee) {
            await withRejectStandIns(rejects) {
                let system = SystemProbe()
                system.setHasCall(true)
                let host = VoiceV4HostCall(verification: VoiceV4FixtureGuardian.verification, system: Self.stubSystem(system), audio: Self.stubAudio())
                host.retainIncoming(Self.signedOffer(callId: callId, sessionId: Self.sessionId, key: key,
                                                     to: Self.callee, createdAt: Self.nowMs()))
                #expect(await Self.waitFor { rejects.postedCount(callId: callId, reason: "busy") == 1 })
                #expect(system.count("report") == 0)
            }
        }
    }

    @Test func aSecondCallWhoseCallerCancelledFirstGetsNoBusyReply() async {
        let key = Self.freshKey()
        let first = Self.hex("f")
        let second = Self.hex("1")
        let rejects = RejectProbe()
        await withPointer(Self.callee) {
            await withRejectStandIns(rejects) {
                let system = SystemProbe()
                let host = VoiceV4HostCall(verification: VoiceV4FixtureGuardian.verification, system: Self.stubSystem(system), audio: Self.stubAudio())
                host.retainIncoming(Self.signedOffer(callId: first, sessionId: Self.sessionId, key: key,
                                                     to: Self.callee, createdAt: Self.nowMs()))
                #expect(await Self.waitFor { system.count("report") == 1 })
                // The caller cancels the second call before its offer arrives, so the cancel is held.
                host.peerCancelled(callId: second, sessionId: Self.sessionId, from: Self.address(of: key))
                host.retainIncoming(Self.signedOffer(callId: second, sessionId: Self.sessionId, key: key,
                                                     to: Self.callee, createdAt: Self.nowMs()))
                try? await Task.sleep(for: .milliseconds(300))
                #expect(rejects.postedCount(callId: second, reason: "busy") == 0)
                #expect(system.count("report") == 1)
            }
        }
    }

    // MARK: - A1-1 relay-key check fail (non-VoIP soft path)

    /// Soft path: `relay_key_check_failed` → one declined (I-6), no CallKit report, call locally ended.
    @Test func relayKeyCheckFailedDeclinesOnceAndDoesNotRing() async {
        let key = Self.freshKey()
        let callId = Self.hex("5")
        let rejects = RejectProbe()
        let rogueArmor = Self.fixtureTempArmor()
        #expect(!rogueArmor.isEmpty, "offer-accept.json cv.tempPgpArmor must be readable")
        await withPointer(Self.callee) {
            await withRejectStandIns(rejects) {
                let system = SystemProbe()
                let host = VoiceV4HostCall(verification: VoiceV4FixtureGuardian.verification, system: Self.stubSystem(system), audio: Self.stubAudio())
                host.retainIncoming(Self.signedOffer(callId: callId, sessionId: Self.sessionId, key: key,
                                                     to: Self.callee, createdAt: Self.nowMs(), relayArmor: rogueArmor))
                #expect(await Self.waitFor(10) { rejects.postedCount(callId: callId, reason: "declined") == 1 })
                #expect(system.count("report") == 0)
                #expect(BeamioNativeVoiceSignaling.wasLocallyEnded(callId: callId, sessionId: Self.sessionId))
                // Same offer again: reservation holds — no second declined, still no ring.
                host.retainIncoming(Self.signedOffer(callId: callId, sessionId: Self.sessionId, key: key,
                                                     to: Self.callee, createdAt: Self.nowMs(), relayArmor: rogueArmor))
                try? await Task.sleep(for: .milliseconds(200))
                #expect(rejects.postedCount(callId: callId, reason: "declined") == 1)
                #expect(system.count("report") == 0)
            }
        }
    }

    // MARK: - The single send helper

    @Test func sendOnceReleasesTheReservationOnlyAfterAFailedPost() async {
        let callId = Self.hex("2")
        let rejects = RejectProbe()
        await withPointer(Self.callee) {
            await withRejectStandIns(rejects) {
                let prepared = CashTrees_iOS.VoiceV4PreparedReject(text: "\(callId)|declined", localEoa: Self.callee,
                                                     callerUserPgp: "stand-in-user-pgp", callerRoute: "stand-in-route")
                let offer: [String: Any] = ["callId": callId, "sessionId": Self.sessionId, "to": Self.callee]
                rejects.setPostSucceeds(false)
                VoiceV4PreconnectRejectSender.sendOnce(offer: offer, reason: "declined", prepared: prepared)
                #expect(await Self.waitFor { rejects.postedCount(callId: callId, reason: "declined") == 1 })
                // The failed post released the reservation, so a later attempt posts again.
                rejects.setPostSucceeds(true)
                VoiceV4PreconnectRejectSender.sendOnce(offer: offer, reason: "declined", prepared: prepared)
                #expect(await Self.waitFor { rejects.postedCount(callId: callId, reason: "declined") == 2 })
                // A successful post holds the reservation: no further post for this call.
                VoiceV4PreconnectRejectSender.sendOnce(offer: offer, reason: "declined", prepared: prepared)
                try? await Task.sleep(for: .milliseconds(200))
                #expect(rejects.postedCount(callId: callId, reason: "declined") == 2)
            }
        }
    }

    /// Case 1: the call ended before its decline was registered. The registration reads the end first, so the
    /// fetched offer is neither rejected nor rung.
    @Test func registeredAfterAnEarlierEndSendsNothing() async {
        let key = Self.freshKey()
        let callId = Self.hex("0")
        let rejects = RejectProbe()
        await withPointer(Self.callee) {
            await withRejectStandIns(rejects) {
                let system = SystemProbe()
                let host = VoiceV4HostCall(verification: VoiceV4FixtureGuardian.verification, system: Self.stubSystem(system), audio: Self.stubAudio())
                let offer = Self.signedOffer(callId: callId, sessionId: Self.sessionId, key: key, to: Self.callee,
                                             createdAt: Self.nowMs())
                BeamioNativeVoiceSignaling.markStrictEnded(callId: callId, sessionId: Self.sessionId)
                let ended = VoiceV4HostCall.hasEnded(callId: callId, sessionId: Self.sessionId)
                #expect(ended)
                VoiceV4PreconnectRejectSender.registerKillPathDecline(callId: callId, sessionId: Self.sessionId,
                                                                      endedBefore: ended, nowMs: Self.nowMs())
                host.receiveFetchedOffer(line: Self.envelopeLine(offer, key: key), armor: "stand-in",
                                         callId: callId, sessionId: Self.sessionId, decryptEoa: Self.callee)
                try? await Task.sleep(for: .milliseconds(300))
                #expect(rejects.postedCount(callId: callId, reason: "declined") == 0)
                #expect(system.count("report") == 0)
            }
        }
    }

    /// Case 2: the call is live when its decline is registered. The fetched offer is rejected exactly once and
    /// is not rung.
    @Test func registeredForALiveCallIsRejectedOnce() async {
        let key = Self.freshKey()
        let callId = String(repeating: "f", count: 16) + String(repeating: "5", count: 16)
        let rejects = RejectProbe()
        await withPointer(Self.callee) {
            await withRejectStandIns(rejects) {
                let system = SystemProbe()
                let host = VoiceV4HostCall(verification: VoiceV4FixtureGuardian.verification, system: Self.stubSystem(system), audio: Self.stubAudio())
                let offer = Self.signedOffer(callId: callId, sessionId: Self.sessionId, key: key, to: Self.callee,
                                             createdAt: Self.nowMs())
                let ended = VoiceV4HostCall.hasEnded(callId: callId, sessionId: Self.sessionId)
                #expect(!ended)
                VoiceV4PreconnectRejectSender.registerKillPathDecline(callId: callId, sessionId: Self.sessionId,
                                                                      endedBefore: ended, nowMs: Self.nowMs())
                host.receiveFetchedOffer(line: Self.envelopeLine(offer, key: key), armor: "stand-in",
                                         callId: callId, sessionId: Self.sessionId, decryptEoa: Self.callee)
                #expect(await Self.waitFor { rejects.postedCount(callId: callId, reason: "declined") == 1 })
                #expect(system.count("report") == 0)
            }
        }
    }

    /// The ring-end threshold is 55 seconds. The classifier is pure: it reads no CallKit state.
    @Test func ringEndThresholdIsFiftyFiveSeconds() {
        #expect(!VoiceV4RingEndClassifier.isRingTimeout(ringSeconds: 54))
        #expect(VoiceV4RingEndClassifier.isRingTimeout(ringSeconds: 55))
        #expect(VoiceV4RingEndClassifier.isUserDecline(silentLocalEnd: false, ringSeconds: 54))
        #expect(!VoiceV4RingEndClassifier.isUserDecline(silentLocalEnd: false, ringSeconds: 55))
        #expect(!VoiceV4RingEndClassifier.isUserDecline(silentLocalEnd: true, ringSeconds: 10))
    }

    /// The classifier's result feeds systemEnded: a CallKit end at 54 seconds is a user decline and sends one reject;
    /// an end at 55 seconds is a ring timeout and sends nothing.
    @Test func ringEndAtFiftyFourAndFiftyFiveSecondsDrivesSystemEnded() async {
        let key = Self.freshKey()
        let session = String(repeating: "a", count: 16) + String(repeating: "b", count: 16)
        let declinedId = String(repeating: "c", count: 16) + String(repeating: "1", count: 16)
        let timedOutId = String(repeating: "d", count: 16) + String(repeating: "2", count: 16)
        let rejects = RejectProbe()
        await withPointer(Self.callee) {
            await withRejectStandIns(rejects) {
                let system = SystemProbe()
                let host = VoiceV4HostCall(verification: VoiceV4FixtureGuardian.verification, system: Self.stubSystem(system), audio: Self.stubAudio())
                host.retainIncoming(Self.signedOffer(callId: declinedId, sessionId: session, key: key,
                                                     to: Self.callee, createdAt: Self.nowMs()))
                #expect(await Self.waitFor { system.count("report") == 1 })
                host.systemEnded(callId: declinedId, sessionId: session,
                                 userDeclined: VoiceV4RingEndClassifier.isUserDecline(silentLocalEnd: false,
                                                                                      ringSeconds: 54))
                #expect(await Self.waitFor { rejects.postedCount(callId: declinedId, reason: "declined") == 1 })

                host.retainIncoming(Self.signedOffer(callId: timedOutId, sessionId: session, key: key,
                                                     to: Self.callee, createdAt: Self.nowMs()))
                #expect(await Self.waitFor { system.count("report") == 2 })
                host.systemEnded(callId: timedOutId, sessionId: session,
                                 userDeclined: VoiceV4RingEndClassifier.isUserDecline(silentLocalEnd: false,
                                                                                      ringSeconds: 55))
                try? await Task.sleep(for: .milliseconds(300))
                #expect(rejects.postedCount(callId: timedOutId, reason: "declined") == 0)
            }
        }
    }

    @Test func sendOnceRefusesAReasonOutsideTheClosedSetAndAnotherAccount() async {
        let rejects = RejectProbe()
        await withPointer(Self.callee) {
            await withRejectStandIns(rejects) {
                let callId = Self.hex("3")
                let offer: [String: Any] = ["callId": callId, "sessionId": Self.sessionId, "to": Self.callee]
                VoiceV4PreconnectRejectSender.sendOnce(offer: offer, reason: "timeout")
                try? await Task.sleep(for: .milliseconds(200))
                #expect(rejects.preparedCount(callId: callId, reason: "timeout") == 0)
                #expect(rejects.postedCount(callId: callId, reason: "timeout") == 0)

                let otherCall = Self.hex("4")
                let other: [String: Any] = ["callId": otherCall, "sessionId": Self.sessionId,
                                            "to": "0x" + String(repeating: "b", count: 40)]
                VoiceV4PreconnectRejectSender.sendOnce(offer: other, reason: "declined")
                try? await Task.sleep(for: .milliseconds(200))
                #expect(rejects.preparedCount(callId: otherCall, reason: "declined") == 0)
            }
        }
    }

    // MARK: - Production SDK binding

    private func withProductionBinding<T>(_ probe: RejectProbe,
                                          sdkPrepare: @escaping VoiceV4PreconnectRejectSeam.SDKPrepare,
                                          _ body: () async throws -> T) async rethrows -> T {
        let savedBinding = VoiceV4PreconnectRejectSeam.binding
        let savedPrepare = VoiceV4PreconnectRejectSeam.sdkPrepare
        let savedPost = VoiceV4PreconnectRejectSender.postPrepared
        VoiceV4PreconnectRejectSeam.binding = VoiceV4PreconnectRejectSeam.productionBinding
        VoiceV4PreconnectRejectSeam.sdkPrepare = sdkPrepare
        VoiceV4PreconnectRejectSender.postPrepared = { prepared in
            probe.notePosted(prepared.text)
            return true
        }
        defer {
            VoiceV4PreconnectRejectSeam.binding = savedBinding
            VoiceV4PreconnectRejectSeam.sdkPrepare = savedPrepare
            VoiceV4PreconnectRejectSender.postPrepared = savedPost
        }
        return try await body()
    }

    private static func preparedReject(_ reason: String, callId: String = "binding-test") -> ConetChatSDK.VoiceV4PreparedReject {
        ConetChatSDK.VoiceV4PreparedReject(text: "\(callId)|\(reason)", localEoa: callee,
                                           callerUserPgp: "caller-user-pgp", callerRoute: "caller-route")
    }

    @Test func productionBindingInvokesSdkPrepareAndReturnsPreparedReject() async {
        let probe = RejectProbe()
        var observedOffer: [String: Any] = [:]
        var observedReason = ""
        var result: CashTrees_iOS.VoiceV4PreparedReject?
        await withProductionBinding(probe, sdkPrepare: { offer, reason, completion in
            observedOffer = offer
            observedReason = reason
            probe.notePrepared("binding-test|declined")
            completion(Self.preparedReject(reason))
        }) {
            VoiceV4PreconnectRejectSeam.voiceV4PreparePreconnectReject(
                offer: ["callId": "binding-test"], reason: "declined") { result = $0 }
        }
        #expect(probe.preparedCount(callId: "binding-test", reason: "declined") == 1)
        #expect(observedOffer["callId"] as? String == "binding-test")
        #expect(observedReason == "declined")
        #expect(result?.text == "binding-test|declined")
    }

    @Test func productionBindingMapsAllFourSdkFields() async {
        let probe = RejectProbe()
        var result: CashTrees_iOS.VoiceV4PreparedReject?
        let sdkResult = ConetChatSDK.VoiceV4PreparedReject(
            text: "distinct-ciphertext", localEoa: "distinct-local-eoa",
            callerUserPgp: "distinct-caller-user-pgp", callerRoute: "distinct-caller-route")
        await withProductionBinding(probe, sdkPrepare: { _, _, completion in completion(sdkResult) }) {
            VoiceV4PreconnectRejectSeam.voiceV4PreparePreconnectReject(
                offer: [:], reason: "busy") { result = $0 }
        }
        #expect(result?.text == "distinct-ciphertext")
        #expect(result?.localEoa == "distinct-local-eoa")
        #expect(result?.callerUserPgp == "distinct-caller-user-pgp")
        #expect(result?.callerRoute == "distinct-caller-route")
    }

    @Test func senderSilentAndReleasesDedupeWhenSdkReturnsNil() async {
        let probe = RejectProbe()
        let callId = Self.hex("b")
        let offer: [String: Any] = ["callId": callId, "sessionId": Self.sessionId, "to": Self.callee]
        let lock = NSLock()
        var attempts = 0
        await withPointer(Self.callee) {
            await withProductionBinding(probe, sdkPrepare: { _, reason, completion in
                lock.lock()
                attempts += 1
                let current = attempts
                lock.unlock()
                completion(current == 1 ? nil : Self.preparedReject(reason, callId: callId))
            }) {
                VoiceV4PreconnectRejectSender.sendOnce(offer: offer, reason: "declined")
                #expect(await Self.waitFor { lock.lock(); defer { lock.unlock() }; return attempts == 1 })
                try? await Task.sleep(for: .milliseconds(200))
                #expect(probe.postedCount(callId: callId, reason: "declined") == 0)
                VoiceV4PreconnectRejectSender.sendOnce(offer: offer, reason: "declined")
                #expect(await Self.waitFor { probe.postedCount(callId: callId, reason: "declined") == 1 })
            }
        }
    }

    @Test func reasonOutsideClosedSetDoesNotCallSdkPrepare() async {
        let probe = RejectProbe()
        var prepareCount = 0
        await withProductionBinding(probe, sdkPrepare: { _, _, completion in
            prepareCount += 1
            completion(Self.preparedReject("declined"))
        }) {
            for reason in ["timeout", "", "relay"] {
                VoiceV4PreconnectRejectSeam.voiceV4PreparePreconnectReject(offer: [:], reason: reason) { value in
                    if let value { Issue.record("Unexpected prepared reject for reason: \(reason): \(value.text)") }
                }
            }
        }
        #expect(prepareCount == 0)
    }

    @Test func busyHostCallSitePassesBusyThroughProductionBinding() async {
        let probe = RejectProbe()
        let firstId = String(repeating: "c", count: 16) + String(repeating: "1", count: 16)
        let busyId = String(repeating: "c", count: 16) + String(repeating: "2", count: 16)
        let key = Self.freshKey()
        await withPointer(Self.callee) {
            await withProductionBinding(probe, sdkPrepare: { _, reason, completion in
                probe.notePrepared("sdk|\(reason)")
                completion(Self.preparedReject(reason, callId: "busy-host"))
            }) {
                let system = SystemProbe()
                let host = VoiceV4HostCall(verification: VoiceV4FixtureGuardian.verification,
                                           system: Self.stubSystem(system), audio: Self.stubAudio())
                host.retainIncoming(Self.signedOffer(callId: firstId, sessionId: Self.sessionId,
                    key: key, to: Self.callee, createdAt: Self.nowMs()))
                #expect(await Self.waitFor { system.count("report") == 1 })
                host.retainIncoming(Self.signedOffer(callId: busyId, sessionId: Self.sessionId,
                    key: key, to: Self.callee, createdAt: Self.nowMs()))
                #expect(await Self.waitFor { probe.postedCount(callId: "busy-host", reason: "busy") == 1 })
                #expect(probe.preparedCount(callId: "sdk", reason: "busy") == 1)
                #expect(system.count("report") == 1)
            }
        }
    }

    @Test func relayKeyFailureHostCallSitePassesDeclinedThroughProductionBinding() async {
        let probe = RejectProbe()
        let rogueArmor = Self.fixtureTempArmor()
        let callId = String(repeating: "d", count: 16) + String(repeating: "1", count: 16)
        #expect(!rogueArmor.isEmpty)
        await withPointer(Self.callee) {
            await withProductionBinding(probe, sdkPrepare: { _, reason, completion in
                probe.notePrepared("sdk|\(reason)")
                completion(Self.preparedReject(reason, callId: "a1-1-host"))
            }) {
                let system = SystemProbe()
                let host = VoiceV4HostCall(verification: VoiceV4FixtureGuardian.verification,
                                           system: Self.stubSystem(system), audio: Self.stubAudio())
                host.retainIncoming(Self.signedOffer(callId: callId, sessionId: Self.sessionId,
                    key: Self.freshKey(), to: Self.callee, createdAt: Self.nowMs(), relayArmor: rogueArmor))
                #expect(await Self.waitFor(10) { probe.postedCount(callId: "a1-1-host", reason: "declined") == 1 })
                #expect(probe.preparedCount(callId: "sdk", reason: "declined") == 1)
                #expect(system.count("report") == 0)
            }
        }
    }

    @Test func userDeclineHostCallSitePassesDeclinedThroughProductionBinding() async {
        let probe = RejectProbe()
        let callId = String(repeating: "d", count: 16) + String(repeating: "2", count: 16)
        await withPointer(Self.callee) {
            await withProductionBinding(probe, sdkPrepare: { _, reason, completion in
                probe.notePrepared("sdk|\(reason)")
                completion(Self.preparedReject(reason, callId: "user-decline-host"))
            }) {
                let system = SystemProbe()
                let host = VoiceV4HostCall(verification: VoiceV4FixtureGuardian.verification,
                                           system: Self.stubSystem(system), audio: Self.stubAudio())
                host.retainIncoming(Self.signedOffer(callId: callId, sessionId: Self.sessionId,
                    key: Self.freshKey(), to: Self.callee, createdAt: Self.nowMs()))
                #expect(await Self.waitFor { system.count("report") == 1 })
                host.systemEnded(callId: callId, sessionId: Self.sessionId, userDeclined: true)
                #expect(await Self.waitFor { probe.postedCount(callId: "user-decline-host", reason: "declined") == 1 })
                #expect(probe.preparedCount(callId: "sdk", reason: "declined") == 1)
            }
        }
    }

    @Test func killedProcessDeclineHostCallSitePassesDeclinedThroughProductionBinding() async {
        let probe = RejectProbe()
        let callId = String(repeating: "d", count: 16) + String(repeating: "3", count: 16)
        await withPointer(Self.callee) {
            await withProductionBinding(probe, sdkPrepare: { _, reason, completion in
                probe.notePrepared("sdk|\(reason)")
                completion(Self.preparedReject(reason, callId: "kill-path-host"))
            }) {
                let system = SystemProbe()
                let host = VoiceV4HostCall(verification: VoiceV4FixtureGuardian.verification,
                                           system: Self.stubSystem(system), audio: Self.stubAudio())
                let key = Self.freshKey()
                let offer = Self.signedOffer(callId: callId, sessionId: Self.sessionId, key: key,
                                             to: Self.callee, createdAt: Self.nowMs())
                VoiceV4PreconnectRejectSender.registerKillPathDecline(callId: callId, sessionId: Self.sessionId,
                    endedBefore: false, nowMs: Self.nowMs())
                host.receiveFetchedOffer(line: Self.envelopeLine(offer, key: key), armor: "stand-in",
                    callId: callId, sessionId: Self.sessionId, decryptEoa: Self.callee)
                #expect(await Self.waitFor { probe.postedCount(callId: "kill-path-host", reason: "declined") == 1 })
                #expect(probe.preparedCount(callId: "sdk", reason: "declined") == 1)
                #expect(system.count("report") == 0)
            }
        }
    }

    /// The production seal of a pre-connect reject is `noPush: true`. The cases above replace the post,
    /// so the seal literal is checked in the product source of the sender, the same way as the S2 guard.
    @Test func theProductSealOfAPreconnectRejectIsNoPush() {
        let src = Self.productSource("VoiceV4PreconnectRejectSender.swift")
        #expect(!src.isEmpty, "product source must be readable (host FS or bundled .swift.src)")
        #expect(src.contains("peerRoute: prepared.callerRoute, noPush: true)"))
        #expect(!src.contains("noPush: false"))
    }

    /// Prefer live product sources under `CashTrees_iOS/`; fall back to a bundled `.swift.src`
    /// snapshot when the Simulator sandbox blocks `#filePath` host FS reads.
    private static func productSource(_ name: String) -> String {
        ProductSourceReader.read(name)
    }
    // MARK: - H38 S2: local end on busy and kill-path rejects; cold-path gate; pre-media label

    @Test func busyRejectMarksOnlyTheBusyCallLocallyEnded() async {
        let key = Self.freshKey()
        let first = String(repeating: "1", count: 16) + String(repeating: "f", count: 16)
        let second = String(repeating: "2", count: 16) + String(repeating: "e", count: 16)
        let rejects = RejectProbe()
        await withPointer(Self.callee) {
            await withRejectStandIns(rejects) {
                let system = SystemProbe()
                let host = VoiceV4HostCall(verification: VoiceV4FixtureGuardian.verification, system: Self.stubSystem(system), audio: Self.stubAudio())
                host.retainIncoming(Self.signedOffer(callId: first, sessionId: Self.sessionId, key: key,
                                                     to: Self.callee, createdAt: Self.nowMs()))
                #expect(await Self.waitFor { system.count("report") == 1 })
                // Negative control: the ringing call itself is not marked ended.
                #expect(BeamioNativeVoiceSignaling.wasLocallyEnded(callId: first, sessionId: Self.sessionId, owner: Self.callee) == false)
                host.retainIncoming(Self.signedOffer(callId: second, sessionId: Self.sessionId, key: key,
                                                     to: Self.callee, createdAt: Self.nowMs()))
                #expect(await Self.waitFor { rejects.postedCount(callId: second, reason: "busy") == 1 })
                #expect(BeamioNativeVoiceSignaling.wasLocallyEnded(callId: second, sessionId: Self.sessionId, owner: Self.callee))
                #expect(system.count("report") == 1)
            }
        }
    }

    @Test func killedProcessDeclineMarksTheCallLocallyEnded() async {
        let key = Self.freshKey()
        let callId = String(repeating: "3", count: 16) + String(repeating: "d", count: 16)
        let rejects = RejectProbe()
        await withPointer(Self.callee) {
            await withRejectStandIns(rejects) {
                let system = SystemProbe()
                let host = VoiceV4HostCall(verification: VoiceV4FixtureGuardian.verification, system: Self.stubSystem(system), audio: Self.stubAudio())
                let offer = Self.signedOffer(callId: callId, sessionId: Self.sessionId, key: key, to: Self.callee,
                                             createdAt: Self.nowMs())
                VoiceV4PreconnectRejectSender.registerKillPathDecline(callId: callId, sessionId: Self.sessionId,
                                                                      endedBefore: false, nowMs: Self.nowMs())
                host.receiveFetchedOffer(line: Self.envelopeLine(offer, key: key), armor: "stand-in",
                                         callId: callId, sessionId: Self.sessionId, decryptEoa: Self.callee)
                #expect(await Self.waitFor { rejects.postedCount(callId: callId, reason: "declined") == 1 })
                #expect(BeamioNativeVoiceSignaling.wasLocallyEnded(callId: callId, sessionId: Self.sessionId, owner: Self.callee))
                #expect(system.count("report") == 0)
            }
        }
    }

    /// The app passcode locks the UI only: every passcode state opens the path when native can use the key, and none opens
    /// it without the key. The key and the standing are read by the SDK's production passcode store over a memory item store.
    @Test func everyPasscodeStateWithAUsableKeyOpensTheNativePathAndNoKeyNeverDoes() async throws {
        typealias Gate = VoiceV4ColdAccept
        let phrase = String(repeating: "abandon ", count: 11) + "about"
        let account = try #require(BeamioPwaWalletSync.derivedAccountUnchecked(phrase: phrase))
        let eoa = account.eoa
        try await VoiceHostPointerGate.run {
            let savedGate = Gate.gate
            let savedActive = Gate.appIsActive
            let savedUplink = Gate.uplink
            let savedStore = BeamioNativeWallet.keyStore
            let savedAccount = BeamioNativeAccountPointer.get()
            defer {
                Gate.gate = savedGate
                Gate.appIsActive = savedActive
                Gate.uplink = savedUplink
                BeamioCipherUnlock.clear()
                BeamioNativeWallet.keyStore = savedStore
                if savedAccount.isEmpty { BeamioNativeAccountPointer.clear() }
                else { BeamioNativeAccountPointer.set(savedAccount) }
            }
            Gate.gate = { .g2 }
            Gate.appIsActive = { false }
            Gate.uplink = { _, _ in }
            BeamioNativeAccountPointer.set(eoa)
            func seat(_ items: MemoryItemStore, unlocked: Bool) {
                BeamioCipherUnlock.clear()
                BeamioNativeWallet.keyStore = Self.passcodeStore(over: items)
                if unlocked { BeamioCipherUnlock.hold(eoa: eoa, key: [UInt8](account.key)) }
            }
            func standing() -> BeamioPasscodeStanding { BeamioPasscodeSession.shared.persistedStanding(eoa: eoa) }

            // No passcode: the plaintext set of this account.
            let plain = MemoryItemStore()
            #expect(BeamioMnemonicSets.save(phrase: phrase, store: plain, utc: "2026-12-21T00:00:00Z") == .updated)
            seat(plain, unlocked: false)
            #expect(standing() == .confirmedNoPasscode)
            #expect(Gate.pathOpen(eoa: eoa), "state=no_passcode")
            // A passcode account whose key this process holds (the page unlocked it earlier).
            let envelope = MemoryItemStore()
            try envelope.writePasscodeRecord(for: eoa)
            seat(envelope, unlocked: true)
            #expect(standing() == .locked)
            #expect(Gate.pathOpen(eoa: eoa), "state=passcode_unlocked_in_process")
            // Unknown standing, key held.
            seat(MemoryItemStore(), unlocked: true)
            #expect(standing() == .unknown)
            #expect(Gate.pathOpen(eoa: eoa), "state=unknown")
            // Cold passcode account: no key in this process.
            seat(envelope, unlocked: false)
            #expect(standing() == .locked)
            #expect(Gate.pathOpen(eoa: eoa) == false)
            // No record and no key.
            seat(MemoryItemStore(), unlocked: false)
            #expect(Gate.pathOpen(eoa: eoa) == false)

            // With the key there, each of the other conditions still closes the path.
            seat(plain, unlocked: false)
            #expect(Gate.pathOpen(eoa: eoa))
            for closed in [BeamioConetChatModule.NativeGate.g0, BeamioConetChatModule.NativeGate.g1] {
                Gate.gate = { closed }
                #expect(Gate.pathOpen(eoa: eoa) == false, "gate closed")
            }
            Gate.gate = { .g2 }
            Gate.appIsActive = { true }
            #expect(Gate.pathOpen(eoa: eoa) == false)
            Gate.appIsActive = { false }
            Gate.uplink = nil
            #expect(Gate.pathOpen(eoa: eoa) == false)
            Gate.uplink = { _, _ in }
            // Another account on the device pointer.
            BeamioNativeAccountPointer.set(Self.callee)
            #expect(Gate.keyUsable(eoa: eoa) == false)
        }
    }

    @Test func answerBeforeMediaShowsThePendingLabelAndStartsNoTimer() {
        let model = BeamioInCallScreenModel.shared
        let id = String(repeating: "4", count: 16) + String(repeating: "c", count: 16)
        model.begin(callId: id, sessionId: Self.sessionId, tag: "", address: Self.callee, awaitingMedia: true)
        #expect(model.connected == false)
        #expect(model.pendingLabel.isEmpty == false)
        model.markConnected(callId: id)
        #expect(model.connected)
        model.end(callId: id)
        // Negative control: without awaitingMedia the screen is connected at once, as before.
        model.begin(callId: id, sessionId: Self.sessionId, tag: "", address: Self.callee)
        #expect(model.connected)
        model.end(callId: id)
    }
    // MARK: - H38 GAP item 2: native accept uplink (fake seams, nothing leaves the process)

    /// Records what the uplink seals, encrypts and posts. Calls may come from background queues.
    nonisolated private final class UplinkProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var encrypted: [String] = []
        private var sealed: [(text: String, noPush: Bool)] = []
        private var posts: [String] = []
        func noteEncrypt(_ plaintext: String) { lock.lock(); encrypted.append(plaintext); lock.unlock() }
        func noteSeal(_ text: String, noPush: Bool) { lock.lock(); sealed.append((text, noPush)); lock.unlock() }
        func notePost(_ route: String) -> Bool { lock.lock(); posts.append(route); lock.unlock(); return true }
        var postCount: Int { lock.lock(); defer { lock.unlock() }; return posts.count }
        var encryptCount: Int { lock.lock(); defer { lock.unlock() }; return encrypted.count }
        var firstEncrypted: String? { lock.lock(); defer { lock.unlock() }; return encrypted.first }
        var firstSealNoPush: Bool? { lock.lock(); defer { lock.unlock() }; return sealed.first?.noPush }
        var postRoutes: [String] { lock.lock(); defer { lock.unlock() }; return posts }
    }

    nonisolated private static let callerArmor = "-----STAND-IN-CALLER-TEMP-ARMOR-----"
    nonisolated private static let callerFingerprint = String(repeating: "a", count: 40)

    /// A minimal offer for the uplink: the caller's temporary key is what the accept is encrypted to.
    nonisolated private static func uplinkOffer(callId: String, sessionId: String, fingerprint: String = callerFingerprint) -> [String: Any] {
        ["type": "voice_call_offer_v1", "proto": 4, "callId": callId, "sessionId": sessionId,
         "from": "0x" + String(repeating: "b", count: 40), "to": callee,
         "cv": ["tempPgpArmor": callerArmor, "tempPgpFpr": fingerprint]]
    }

    nonisolated private static func uplinkAccept(callId: String, sessionId: String) -> [String: Any] {
        ["type": "voice_call_accept_v1", "proto": 4, "callId": callId, "sessionId": sessionId,
         "from": callee, "to": "0x" + String(repeating: "b", count: 40), "sig": "stand-in-sig"]
    }

    private func uplinkDependencies(_ probe: UplinkProbe, localEoa: String = Self.callee,
                                    route: String = "stand-in-caller-route") -> VoiceV4ColdAcceptUplink.Dependencies {
        VoiceV4ColdAcceptUplink.Dependencies(
            prepareCallerMaterial: { _, done in
                done(VoiceV4RingingSender.CallerMaterial(localEoa: localEoa, callerUserPgp: "stand-in-caller-pgp",
                                                         callerRoute: route))
            },
            encryptInner: { plaintext, _, _ in probe.noteEncrypt(plaintext); return "inner-armor" },
            sealChatMessage: { text, _, _, _, noPush in probe.noteSeal(text, noPush: noPush); return "sealed-armor" },
            postSealedChatMessage: { _, routeArmor in probe.notePost(routeArmor) })
    }

    @Test func coldAcceptUplinkPostsOneSealedAcceptToThePinnedCallerRouteAndOnlyOnce() async {
        let callId = String(repeating: "3", count: 16) + String(repeating: "e", count: 16)
        let probe = UplinkProbe()
        let uplink = VoiceV4ColdAcceptUplink(dependencies: uplinkDependencies(probe))
        let offer = Self.uplinkOffer(callId: callId, sessionId: Self.sessionId)
        let accept = Self.uplinkAccept(callId: callId, sessionId: Self.sessionId)
        uplink.send(offer: offer, accept: accept)
        #expect(await Self.waitFor { probe.postCount == 1 })
        #expect(probe.postRoutes == ["stand-in-caller-route"])
        #expect(probe.firstSealNoPush == true)
        // The accept is the plaintext of the inner layer: the existing voice_call_accept_v1 type, nothing added.
        #expect(probe.firstEncrypted?.contains("\"type\":\"voice_call_accept_v1\"") == true)
        // A second send for the same call (the page or a retry) posts nothing more.
        uplink.send(offer: offer, accept: accept)
        try? await Task.sleep(for: .milliseconds(200))
        #expect(probe.postCount == 1)
        #expect(probe.encryptCount == 1)
    }

    @Test func coldAcceptUplinkSendsNothingWhenTheCallerKeyOrRouteDoNotMatch() async {
        let callId = String(repeating: "4", count: 16) + String(repeating: "d", count: 16)
        let offer = Self.uplinkOffer(callId: callId, sessionId: Self.sessionId)
        let accept = Self.uplinkAccept(callId: callId, sessionId: Self.sessionId)
        // Negative: the SDK material names another account.
        let otherAccount = UplinkProbe()
        VoiceV4ColdAcceptUplink(dependencies: uplinkDependencies(otherAccount, localEoa: "0x" + String(repeating: "f", count: 40)))
            .send(offer: offer, accept: accept)
        try? await Task.sleep(for: .milliseconds(200))
        #expect(otherAccount.postCount == 0)
        #expect(otherAccount.encryptCount == 0)
        // Negative: the caller's route is empty.
        let noRoute = UplinkProbe()
        VoiceV4ColdAcceptUplink(dependencies: uplinkDependencies(noRoute, route: ""))
            .send(offer: offer, accept: accept)
        try? await Task.sleep(for: .milliseconds(200))
        #expect(noRoute.postCount == 0)
        // Negative: the offer's temporary key fingerprint is malformed, so nothing is encrypted at all.
        let badFingerprint = UplinkProbe()
        VoiceV4ColdAcceptUplink(dependencies: uplinkDependencies(badFingerprint))
            .send(offer: Self.uplinkOffer(callId: callId, sessionId: Self.sessionId, fingerprint: "not-hex"), accept: accept)
        try? await Task.sleep(for: .milliseconds(200))
        #expect(badFingerprint.encryptCount == 0)
        #expect(badFingerprint.postCount == 0)
    }
    // MARK: - H38 r3: caller ringback stops only on a verified accept

    nonisolated private final class RingStopProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var stops = 0
        func bump() { lock.lock(); stops += 1; lock.unlock() }
        var count: Int { lock.lock(); defer { lock.unlock() }; return stops }
    }

    /// The verifier's answer to the accept signature. `false` models a forged accept.
    nonisolated private final class AcceptVerdict: @unchecked Sendable {
        private let lock = NSLock()
        private var valid = true
        func set(_ value: Bool) { lock.lock(); valid = value; lock.unlock() }
        var isValid: Bool { lock.lock(); defer { lock.unlock() }; return valid }
    }

    /// A fresh host with stand-in IO: no CallKit, no audio device, no relay network. Only the accept check is switchable.
    nonisolated private static func ringStopHost(_ verdict: AcceptVerdict) -> VoiceV4HostCall {
        let verification = VoiceV4VerificationDependency(
            verifyOffer: { _, _, _ in true },
            verifyAccept: { _, _, _, _ in verdict.isValid },
            verifyReceivedAccept: { _, _, _, _, _, _, _ in true },
            buildVerifiedAccept: { _, _, _, _, _, _, _, _ in .success([:]) },
            verifyOfferFailureCode: { _, _, _ in nil })
        let system = VoiceV4HostCall.SystemIO(
            hasCall: { false }, isRinging: { _, _ in false }, report: { _, _, done in done(nil) },
            start: { _, _, _ in }, connected: { _, _, _ in }, closeSurface: { _ in }, deactivateAudio: {},
            end: { _, _ in }, legacyEnded: { _, _ in }, mediaReceived: { _, _ in })
        let audio = VoiceV4HostCall.AudioIO(start: { _ in }, stop: {}, setMuted: { _ in }, play: { _ in })
        return VoiceV4HostCall(verification: verification, system: system, audio: audio, relayIO: { _, _ in
            VoiceV4RelayTransport.IO(routes: { $0([]) }, listen: { _, _, _, _, _ in }, post: { _, _, done in done(true) })
        })
    }

    struct CallerRing {
        let host: VoiceV4HostCall
        let callId: String
        let sessionId: String
        let generation: String
        let local: String
        let peer: String
        let now: Int64
    }

    /// Retains and starts one outgoing ring as the caller. The account pointer must already be the caller.
    nonisolated private static func startedCallerRing(_ verdict: AcceptVerdict) -> CallerRing? {
        let callId = String(repeating: "5", count: 16) + String(repeating: "a", count: 16)
        let sessionId = String(repeating: "6", count: 16) + String(repeating: "b", count: 16)
        let generation = String(repeating: "7", count: 16) + String(repeating: "c", count: 16)
        let local = callee
        let peer = "0x" + String(repeating: "d", count: 40)
        guard let relay = BeamioVoiceV3.RelayNodes.all().first else { return nil }
        let now = nowMs()
        let offer: [String: Any] = [
            "type": "voice_call_offer_v1", "proto": 4, "callId": callId, "sessionId": sessionId,
            "from": local, "to": peer, "codec": "opus", "createdAt": now, "expiresAt": now + 120_000, "timestamp": now,
            "cv": ["sid": String(repeating: "c", count: 32), "key": "a2V5LWN2", "relayArmor": relay.armor],
            "cV": ["sid": String(repeating: "d", count: 32), "key": "a2V5LWNW", "relayArmor": relay.armor],
        ]
        let host = ringStopHost(verdict)
        host.pageReady(eoa: local, emit: { _, _ in })
        guard host.retainOutgoing(["generation": generation, "result": ["offer": offer]], reset: {}) else { return nil }
        let payload: [String: Any] = [
            "dialerProto": 4, "prepareId": "prepare-" + callId, "dialId": "dial-" + callId, "offer": offer,
            "peerAddress": peer, "callId": callId, "sessionId": sessionId, "offerCreatedAt": now,
        ]
        guard host.startOutgoing(payload) else { return nil }
        return CallerRing(host: host, callId: callId, sessionId: sessionId, generation: generation,
                          local: local, peer: peer, now: now)
    }

    nonisolated private static func acceptBody(_ ring: CallerRing, callId: String? = nil, sessionId: String? = nil) -> [String: Any] {
        [
            "callId": callId ?? ring.callId, "sessionId": sessionId ?? ring.sessionId,
            "eoa": ring.local, "generation": ring.generation,
            "accept": [
                "type": "voice_call_accept_v1", "proto": 4, "callId": ring.callId, "sessionId": ring.sessionId,
                "from": ring.peer, "to": ring.local, "sig": "sig-stand-in",
                "createdAt": ring.now, "expiresAt": ring.now + 120_000, "timestamp": ring.now,
            ],
        ]
    }

    /// Runs `body` with the caller account set, as the outgoing ring tests do.
    private func asCaller(_ body: () -> Void) async {
        await VoiceHostPointerGate.run {
            let saved = BeamioNativeAccountPointer.get()
            BeamioNativeAccountPointer.set(Self.callee)
            BeamioNativeAccountPointer.acceptRun(Self.callee)
            defer {
                BeamioNativeAccountPointer.dropRun()
                if saved.isEmpty { BeamioNativeAccountPointer.clear() } else { BeamioNativeAccountPointer.set(saved) }
            }
            body()
        }
    }

    @Test func aVerifiedAcceptStopsTheCallerRingbackOnceAndAgainOnRepeat() async {
        let probe = RingStopProbe()
        let saved = VoiceV4HostCall.stopCallerRingback
        VoiceV4HostCall.stopCallerRingback = { probe.bump() }
        defer { VoiceV4HostCall.stopCallerRingback = saved }
        await asCaller {
            guard let ring = Self.startedCallerRing(AcceptVerdict()) else {
                Issue.record("the caller ring could not be started on the stand-in host")
                return
            }
            #expect(ring.host.accept(Self.acceptBody(ring)))
            #expect(probe.count == 1)
            #expect(ring.host.accept(Self.acceptBody(ring)))
            #expect(probe.count == 1)
        }
    }

    @Test func aForgedAcceptDoesNotStopTheCallerRingback() async {
        let probe = RingStopProbe()
        let saved = VoiceV4HostCall.stopCallerRingback
        VoiceV4HostCall.stopCallerRingback = { probe.bump() }
        defer { VoiceV4HostCall.stopCallerRingback = saved }
        await asCaller {
            let verdict = AcceptVerdict()
            guard let ring = Self.startedCallerRing(verdict) else {
                Issue.record("the caller ring could not be started on the stand-in host")
                return
            }
            verdict.set(false)
            #expect(ring.host.accept(Self.acceptBody(ring)) == false)
            #expect(probe.count == 0)
        }
    }

    @Test func aCrossCallAcceptDoesNotStopTheCallerRingback() async {
        let probe = RingStopProbe()
        let saved = VoiceV4HostCall.stopCallerRingback
        VoiceV4HostCall.stopCallerRingback = { probe.bump() }
        defer { VoiceV4HostCall.stopCallerRingback = saved }
        await asCaller {
            guard let ring = Self.startedCallerRing(AcceptVerdict()) else {
                Issue.record("the caller ring could not be started on the stand-in host")
                return
            }
            let otherCall = String(repeating: "e", count: 16) + String(repeating: "f", count: 16)
            #expect(ring.host.accept(Self.acceptBody(ring, callId: otherCall)) == false)
            let otherSession = String(repeating: "9", count: 16) + String(repeating: "0", count: 16)
            #expect(ring.host.accept(Self.acceptBody(ring, sessionId: otherSession)) == false)
            #expect(probe.count == 0)
        }
    }

    @Test func theColdUplinkPostsExactlyOneAcceptForNativeAndLatePage() async {
        typealias Gate = VoiceV4ColdAccept
        let savedUplink = Gate.uplink
        defer { Gate.uplink = savedUplink }
        let probe = UplinkProbe()
        let uplink = VoiceV4ColdAcceptUplink(dependencies: uplinkDependencies(probe))
        Gate.uplink = { offer, pending in
            guard let accept = pending["accept"] as? [String: Any] else { return }
            uplink.send(offer: offer, accept: accept)
        }
        // Native cold accept, then the late page mounts and tries to send the same accept again.
        let callId = String(repeating: "1", count: 16) + String(repeating: "2", count: 16)
        let sessionId = String(repeating: "3", count: 16) + String(repeating: "4", count: 16)
        let offer = Self.uplinkOffer(callId: callId, sessionId: sessionId)
        let accept = Self.uplinkAccept(callId: callId, sessionId: sessionId)
        Gate.uplink?(offer, ["accept": accept])
        uplink.send(offer: offer, accept: accept)
        // Restore before suspending: the seams are global and other suites answer calls on mounted pages.
        Gate.uplink = savedUplink
        #expect(await Self.waitFor { probe.postCount == 1 })
        try? await Task.sleep(for: .milliseconds(200))
        #expect(probe.postCount == 1)
        #expect(probe.encryptCount == 1)
    }
    // MARK: - H38 r4: cold native accept and a late page mount, end to end (callee path)

    private final class LateMountToken {}

    /// Test-only memory item store (synthetic data, no Keychain): the raw items the SDK's standing and passcode store read.
    nonisolated private final class MemoryItemStore: BeamioChatRawItemStoring {
        private var items: [String: Data] = [:]
        private var keys: [String: Data] = [:]

        /// A structurally valid v3 passcode record with the current pointer naming it; nothing here is decrypted.
        func writePasscodeRecord(for eoa: String) throws {
            let item = BeamioMnemonicSets.setName(eoa) + ".c.1"
            let envelope: [String: Any] = [
                "v": 3, "mode": "passcode", "eoa": eoa, "kdf": "argon2id/m=32768/t=3/p=1/dkLen=32",
                "salt": Data(repeating: 1, count: 16).base64EncodedString(),
                "iv": Data(repeating: 2, count: 12).base64EncodedString(),
                "alg": "AES-256-GCM", "ct": Data(repeating: 3, count: 32).base64EncodedString(),
            ]
            let record: [String: Any] = ["v": 1, "mode": "cipher", "eoa": eoa, "envelope": envelope]
            let pointer: [String: Any] = ["v": 1, "eoa": eoa, "kind": "cipher", "item": item]
            _ = rawWrite(account: item, bytes: try JSONSerialization.data(withJSONObject: record))
            _ = rawWrite(account: BeamioMnemonicSets.currentName, bytes: try JSONSerialization.data(withJSONObject: pointer))
        }

        func write(eoa: String, key: Data) -> Bool { keys[eoa.lowercased()] = key; return true }
        func read(eoa: String) -> Data? { keys[eoa.lowercased()] }
        func delete(eoa: String) { keys[eoa.lowercased()] = nil }
        func migrationMarkerExists(eoa: String) -> Bool { false }
        func setMigrationMarker(eoa: String) -> Bool { true }
        func hasAnyKeyRecord() -> Bool { !keys.isEmpty }
        func enumerateKeyOwners() -> [String]? { Array(keys.keys) }
        func itemState(_ kind: BeamioChatWalletItemKind, eoa: String) -> BeamioChatItemState { .absent }
        func writeItem(_ kind: BeamioChatWalletItemKind, eoa: String, value: Data) -> Bool { false }
        func readItem(_ kind: BeamioChatWalletItemKind, eoa: String) -> Data? { nil }
        func deleteItem(_ kind: BeamioChatWalletItemKind, eoa: String) -> Bool { false }
        func intentOwners() -> [String]? { [] }
        func accountName(_ kind: BeamioChatWalletItemKind, eoa: String) -> String { "\(kind):\(eoa.lowercased())" }
        func rawRead(account: String) -> BeamioChatRawItem { items[account].map { .present($0) } ?? .absent }
        func rawWrite(account: String, bytes: Data) -> Bool { items[account] = bytes; return true }
        func rawDelete(account: String) -> Bool { items[account] = nil; return true }
    }

    nonisolated private static func passcodeStore(over items: MemoryItemStore) -> BeamioPasscodeWalletStore {
        BeamioPasscodeWalletStore(records: BeamioPasscodeKeychainRecords.standard,
                                  hardware: BeamioPasscodeKeychainHardware.standard,
                                  legacy: items, session: BeamioPasscodeSession.shared)
    }

    nonisolated private final class LateMountProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var uplinks: [String] = []
        private var pageAccepts = 0
        private var pageUnlocks = 0
        private var listens: [String: ([String: Any]) -> Void] = [:]
        private var committed: [String: String] = [:]
        private var ends = 0
        private var connects = 0
        private var ringSession = ""
        func noteRing(_ sessionId: String) { lock.lock(); ringSession = sessionId; lock.unlock() }
        var ringSessionId: String { lock.lock(); defer { lock.unlock() }; return ringSession }
        func noteUplink(_ callId: String) { lock.lock(); uplinks.append(callId); lock.unlock() }
        func noteCommitted(_ identity: [String: String]) { lock.lock(); committed = identity; lock.unlock() }
        func noteEnd() { lock.lock(); ends += 1; lock.unlock() }
        func noteConnected() { lock.lock(); connects += 1; lock.unlock() }
        var committedIdentity: [String: String] { lock.lock(); defer { lock.unlock() }; return committed }
        var endCount: Int { lock.lock(); defer { lock.unlock() }; return ends }
        var connectedCount: Int { lock.lock(); defer { lock.unlock() }; return connects }
        func notePageAccept() { lock.lock(); pageAccepts += 1; lock.unlock() }
        func notePageUnlock() { lock.lock(); pageUnlocks += 1; lock.unlock() }
        private var closes: [String: () -> Void] = [:]
        private var opens: [String: Int] = [:]
        private var lookups = 0
        private var peerEnds: [String] = []
        private var offerSent: [String: Any] = [:]
        private var acceptSent: [String: Any] = [:]
        func noteListen(sid: String, onMessage: @escaping ([String: Any]) -> Void, onClose: @escaping () -> Void) {
            lock.lock(); listens[sid] = onMessage; closes[sid] = onClose; opens[sid, default: 0] += 1; lock.unlock()
        }
        func noteLookup() { lock.lock(); lookups += 1; lock.unlock() }
        var lookupCount: Int { lock.lock(); defer { lock.unlock() }; return lookups }
        func notePeerEnd(_ callId: String, _ sessionId: String) { lock.lock(); peerEnds.append(callId + ":" + sessionId); lock.unlock() }
        var peerEndList: [String] { lock.lock(); defer { lock.unlock() }; return peerEnds }
        var peerEndCount: Int { peerEndList.count }
        func noteOffer(_ offer: [String: Any]) { lock.lock(); offerSent = offer; lock.unlock() }
        func noteAccept(_ accept: [String: Any]) { lock.lock(); acceptSent = accept; lock.unlock() }
        var offer: [String: Any] { lock.lock(); defer { lock.unlock() }; return offerSent }
        var accept: [String: Any] { lock.lock(); defer { lock.unlock() }; return acceptSent }
        func deliver(sid: String, _ frame: [String: Any]) {
            lock.lock(); let onMessage = listens[sid]; lock.unlock()
            onMessage?(frame)
        }
        func closeListen(sid: String) {
            lock.lock(); let onClose = closes[sid]; lock.unlock()
            onClose?()
        }
        func openCount(sid: String) -> Int { lock.lock(); defer { lock.unlock() }; return opens[sid] ?? 0 }
        func fireReady() {
            lock.lock(); let all = Array(listens); lock.unlock()
            for (sid, onMessage) in all {
                onMessage(["ok": true, "type": "voice_ready", "listen": 3, "v": 2, "sessionId": sid])
            }
        }
        var listenCount: Int { lock.lock(); defer { lock.unlock() }; return listens.count }
        var uplinkCount: Int { lock.lock(); defer { lock.unlock() }; return uplinks.count }
        var pageAcceptCount: Int { lock.lock(); defer { lock.unlock() }; return pageAccepts }
        var pageUnlockCount: Int { lock.lock(); defer { lock.unlock() }; return pageUnlocks }
        private var failedEnds = 0
        private var legacyEnds = 0
        private var builds = 0
        private var heldRoutes: (([BeamioVoiceV3.Relay]) -> Void)?
        func noteFailedEnd() { lock.lock(); failedEnds += 1; lock.unlock() }
        func noteLegacyEnd() { lock.lock(); legacyEnds += 1; lock.unlock() }
        func noteBuild() { lock.lock(); builds += 1; lock.unlock() }
        var failedEndCount: Int { lock.lock(); defer { lock.unlock() }; return failedEnds }
        var legacyEndCount: Int { lock.lock(); defer { lock.unlock() }; return legacyEnds }
        var buildCount: Int { lock.lock(); defer { lock.unlock() }; return builds }
        /// Keeps the route lookup pending: the callback is taken here and run by releaseRoutes.
        func holdRoutes(_ done: @escaping ([BeamioVoiceV3.Relay]) -> Void) { lock.lock(); heldRoutes = done; lock.unlock() }
        func releaseRoutes(_ table: [BeamioVoiceV3.Relay]) {
            lock.lock(); let done = heldRoutes; heldRoutes = nil; lock.unlock()
            done?(table)
        }
    }

    nonisolated private static func lateMountHex32() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// The caller's signed offer to the fixture callee, as in VoiceV4PeerCancelAfterAnswerTests (its helper is private there).
    nonisolated private static func lateMountOffer(to: String, nowMs: Int64, callId: String, sessionId: String,
                                                   key: [UInt8], ttlMs: Int64 = 120_000) -> [String: Any] {
        let from = BeamioNativeEthSigner.address(privateKey: key)!.lowercased()
        let expires = nowMs + ttlMs
        // Real 32-byte channel keys, so the callee can seal its own ready to the caller's channels.
        let channelKey = Data(repeating: 0x33, count: 32).base64EncodedString()
        let temp = "0x" + String(repeating: "d", count: 40)
        let armor: String = {
            if let url = Bundle(for: LateMountToken.self).url(forResource: "offer-accept", withExtension: "json"),
               let root = try? JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any],
               let offer = root["offer"] as? [String: Any],
               let cv = offer["cv"] as? [String: Any],
               let a = cv["relayArmor"] as? String { return a }
            return ""
        }()
        func channel(_ role: String, sid: String) -> [String: Any] {
            var ch: [String: Any] = ["sid": sid, "key": channelKey, "wk": channelKey, "temp": temp, "tempPgpFpr": "",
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

    /// The key the device holds for the callee when the call is answered.
    private enum CalleeKeys {
        /// The fixture's own key record; no passcode record, so the SDK's standing is unknown.
        case keyRecord
        /// A passcode record, and the key held in this process (the page unlocked it earlier).
        case passcodeUnlocked
        /// A passcode record and no key in this process (cold passcode account).
        case passcodeCold
    }

    /// Answers one verified incoming call on a fresh host, with the gate, app state and uplink seams set for the case.
    /// `gate` nil leaves the SDK's production gate in place.
    /// The relay IO is stand-in: the production relay table, recorded listens, no network.
    private func withLateMountCall(keys: CalleeKeys = .keyRecord, gate: BeamioConetChatModule.NativeGate? = .g2,
                                   mountBeforeAnswer: Bool = false, appActive: Bool = false,
                                   answer: Bool = true, ttlMs: Int64 = 120_000, nodeTable: Bool = false,
                                   preVerdict: String? = nil, holdRoutes: Bool = false, denyDuringBuild: Bool = false,
                                   deliverJudgedVerdict: Bool = false,
                                   _ body: (VoiceV4HostCall, LateMountProbe, String, () -> Void) async throws -> Void) async throws {
        typealias Gate = VoiceV4ColdAccept
        let probe = LateMountProbe()
        let callId = Self.lateMountHex32()
        let sessionId = Self.lateMountHex32()
        let eoa = VoiceV4FixtureGuardian.calleeEoa
        let offer = Self.lateMountOffer(to: eoa, nowMs: Int64(Date().timeIntervalSince1970 * 1000),
                                        callId: callId, sessionId: sessionId,
                                        key: [UInt8](repeating: 0x11, count: 32), ttlMs: ttlMs)
        probe.noteOffer(offer)
        let system = VoiceV4HostCall.SystemIO(
            hasCall: { false }, isRinging: { _, _ in false },
            report: { _, _, done in done(nil) }, start: { _, _, _ in },
            connected: { _, _, _ in probe.noteConnected() }, closeSurface: { _ in }, deactivateAudio: {},
            end: { _, _ in probe.noteEnd() }, endFailed: { _, _ in probe.noteFailedEnd() },
            legacyEnded: { _, _ in probe.noteLegacyEnd(); probe.noteEnd() }, mediaReceived: { _, _ in })
        let audio = VoiceV4HostCall.AudioIO(start: { _ in }, stop: {}, setMuted: { _ in }, play: { _ in })
        try await VoiceHostPointerGate.run {
            let savedGate = Gate.gate
            let savedActive = Gate.appIsActive
            let savedUplink = Gate.uplink
            defer {
                Gate.gate = savedGate
                Gate.appIsActive = savedActive
                Gate.uplink = savedUplink
            }
            if let gate { Gate.gate = { gate } }
            Gate.appIsActive = { appActive }
            Gate.uplink = { _, pending in
                probe.noteUplink(pending["callId"] as? String ?? "")
                probe.noteCommitted(pending.compactMapValues { $0 as? String })
                probe.noteAccept(pending["accept"] as? [String: Any] ?? [:])
            }
            let savedAccount = BeamioNativeAccountPointer.get()
            // Counts the accept builds; denyDuringBuild records a deny inside the create's own window, before the real build.
            let base = VoiceV4FixtureGuardian.verification
            let counted = VoiceV4VerificationDependency(
                verifyOffer: base.verifyOffer, verifyAccept: base.verifyAccept,
                verifyReceivedAccept: base.verifyReceivedAccept,
                buildVerifiedAccept: { offer, ev, eV, callee, generation, current, createdAt, nowMs in
                    probe.noteBuild()
                    if denyDuringBuild {
                        BeamioCallKeyVerdictClose.observe(callId: callId, sessionId: sessionId, verdict: "deny_mismatch")
                    }
                    return base.buildVerifiedAccept(offer, ev, eV, callee, generation, current, createdAt, nowMs)
                },
                verifyOfferFailureCode: base.verifyOfferFailureCode)
            let host = VoiceV4HostCall(verification: counted, system: system, audio: audio,
                relayIO: { _, _ in Self.lateMountIO(probe, hold: holdRoutes) })
            try await VoiceV4FixtureGuardian.withInstalledAsync {
                BeamioNativeAccountPointer.set(eoa)
                BeamioNativeAccountPointer.acceptRun(eoa)
                let fixtureStore = BeamioNativeWallet.keyStore
                // The device node table is shared by every case; a `nodeTable` case puts it back.
                let savedRoster = BeamioChatPgpKeychain.loadSiNodes()
                defer {
                    BeamioCipherUnlock.clear()
                    BeamioNativeWallet.keyStore = fixtureStore
                }
                if keys != .keyRecord {
                    let items = MemoryItemStore()
                    try items.writePasscodeRecord(for: eoa)
                    BeamioNativeWallet.keyStore = Self.passcodeStore(over: items)
                    if keys == .passcodeUnlocked {
                        BeamioCipherUnlock.hold(eoa: eoa, key: [UInt8](repeating: 0x22, count: 32))
                    }
                }
            // The accept is built only for a caller whose key verdict passed: seed it through the same chain mock the contract test uses.
            let (chainArmor, chainSubkeyFp) = try VoiceV4RelayAnnounceTests.syntheticCallerKey()
            let savedTransport = AddressPGPChain.transport
            let offerRelayArmor = ((offer["cv"] as? [String: Any])?["relayArmor"] as? String) ?? ""
            AddressPGPChain.transport = VoiceV4RelayAnnounceTests.mockChainTransport(
                keyID: String(chainSubkeyFp.suffix(16)).uppercased(), armor: chainArmor, routeArmor: offerRelayArmor)
            BeamioCallerKeyJudge.forgetVerdicts()
            defer {
                AddressPGPChain.transport = savedTransport
                BeamioCallerKeyJudge.forgetVerdicts()
            }
            let verdict = BeamioCallerKeyJudge.judge(callerEoa: BeamioNativeEthSigner.address(privateKey: [UInt8](repeating: 0x11, count: 32))!.lowercased(),
                                                     localEoa: eoa, callId: callId, sessionId: sessionId, now: Date())
            try #require(verdict.passes)
            if deliverJudgedVerdict {
                // The judged verdict goes to the shell the way the SDK announces it: through the shell observer when the app
                // registered one (it dispatches to the main queue), otherwise straight to the close record.
                let rawVerdict = verdict.rawValue
                let judgedCaller = BeamioNativeEthSigner.address(privateKey: [UInt8](repeating: 0x11, count: 32))!.lowercased()
                if let observer = BeamioConetChatModule.callKeyVerdictObserver {
                    observer(callId, sessionId, judgedCaller, rawVerdict)
                    #expect(await Self.waitFor { BeamioCallKeyVerdictClose.latestVerdict(callId: callId, sessionId: sessionId) == rawVerdict },
                            "the registered shell observer recorded the judged verdict")
                } else {
                    BeamioCallKeyVerdictClose.observe(callId: callId, sessionId: sessionId, verdict: rawVerdict)
                }
            }
                defer {
                    host.systemReset()
                    if nodeTable { Self.endNodeTableSession(eoa: eoa, restoring: savedRoster) }
                    BeamioNativeAccountPointer.dropRun()
                    if savedAccount.isEmpty { BeamioNativeAccountPointer.clear() }
                    else { BeamioNativeAccountPointer.set(savedAccount) }
                }
                let mount: () -> Void = {
                    host.pageReady(eoa: eoa, emit: { payload, _ in
                        let action = payload["action"] as? String
                        if action == "voiceV4AcceptReady" { probe.notePageAccept() }
                        if action == "incomingCallUnlockRequest" { probe.notePageUnlock() }
                    })
                }
                // The callee seals its own ready only for relays the SDK node table knows (keyID of each accept relayArmor),
                // so a case that has to reach active loads the fixture relay rows first.
                if nodeTable {
                    let sdkReady = await TestSupportSdkState.requireVerificationHost()
                    try #require(sdkReady, "SDK verification host must be ready for init")
                    let rows: [[String: Any]] = Self.fixtureRelayTable().map {
                        ["ip": $0.ip, "domain": $0.domain, "region": "us", "armoredPublicKey": $0.armor]
                    }
                    let initialised = try await PublicInitPath.initAccount(eoa: eoa, reqId: 9041, nodes: rows)
                    try #require(initialised.ready, "init must reach ready")
                    BeamioVoiceV3.RelayNodes.invalidate()
                }
                // H43 resident page: mounted while the call rings, before the system answer.
                if mountBeforeAnswer { mount() }
                host.retainIncoming(offer)
                for _ in 0..<100 where !host.owns(callId: callId, sessionId: sessionId) {
                    try await Task.sleep(for: .milliseconds(25))
                }
                try #require(host.owns(callId: callId, sessionId: sessionId))
                probe.noteRing(sessionId)
                if let preVerdict { BeamioCallKeyVerdictClose.observe(callId: callId, sessionId: sessionId, verdict: preVerdict) }
                if answer { try #require(host.answered(callId: callId, sessionId: sessionId)) }
                try await body(host, probe, callId, mount)
            }
        }
    }

    /// Undoes `initAccount`: the module session it made ready (left alone, later cases read the production gate as G2),
    /// the passcode session and account pointer, the device node table and the relay cache.
    private static func endNodeTableSession(eoa: String, restoring roster: [BeamioChatPgpKeychain.SiNode]) {
        BeamioConetChatModule.destroy()
        PublicInitPath.endAccountSession()
        if roster.isEmpty, let folder = BeamioInboxFile.folder {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent("si_roster_v1.json"))
        }
        // With no rows this stores nothing and only drops the SDK's cached table.
        BeamioChatPgpKeychain.storeChainRoster(nodes: roster, mailboxIp: nil)
        BeamioVoiceV3.RelayNodes.invalidate()
        #expect(BeamioChatPgpKeychain.loadSiNodes() == roster, "the node table is back")
        BeamioNativeAccountPointer.set(eoa)
        BeamioNativeAccountPointer.acceptRun(eoa)
        #expect(BeamioConetChatModule.nativeGate() == .g1, "no ready session is left for later cases")
    }

    /// The fixture's own relay rows (test-only synthetic nodes), read the way the fixture guardian reads them.
    nonisolated private static func fixtureRelayTable() -> [BeamioVoiceV3.Relay] {
        guard let url = Bundle(for: LateMountToken.self).url(forResource: "infra-node-table", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = root["rows"] as? [[String: Any]] else { return [] }
        return rows.compactMap { entry in
            guard let row = entry["row"] as? [String: Any],
                  let domain = row["PGPKey"] as? String, !domain.isEmpty,
                  let ip = row["ip_addr"] as? String, !ip.isEmpty,
                  let pgpB64 = row["PGP"] as? String,
                  let pgpData = Data(base64Encoded: pgpB64),
                  let armor = String(data: pgpData, encoding: .utf8),
                  armor.contains("BEGIN PGP PUBLIC KEY BLOCK") else { return nil }
            return BeamioVoiceV3.Relay(domain: domain, ip: ip, armor: armor)
        }
    }

    nonisolated private static func lateMountIO(_ probe: LateMountProbe, hold: Bool = false) -> VoiceV4RelayTransport.IO {
        VoiceV4RelayTransport.IO(
            routes: { done in
                probe.noteLookup()
                if hold { probe.holdRoutes(done) } else { done(Self.fixtureRelayTable()) }
            },
            listen: { _, body, onMessage, onClose, _ in
                probe.noteListen(sid: body["sessionId"] as? String ?? "", onMessage: onMessage, onClose: onClose)
            },
            post: { _, _, done in done(true) },
            sendPeerEnd: { callId, sessionId, _, _ in probe.notePeerEnd(callId, sessionId) })
    }

    /// The caller's signed voice_channel_ready_v3 on the callee's channel `name`, sealed with that channel's keys from
    /// the native accept. Same construction as VoiceV4RelayAnnounceTests.readyEvent; the caller key is 0x11 here.
    private static func callerReady(_ name: String, offer: [String: Any], accept: [String: Any],
                                                voiceRelay: String, videoRelay: String) throws -> [String: Any] {
        func hexData(_ hex: String) -> Data {
            Data(stride(from: 0, to: hex.count, by: 2).map { offset in
                let start = hex.index(hex.startIndex, offsetBy: offset)
                return UInt8(hex[start..<hex.index(start, offsetBy: 2)], radix: 16)!
            })
        }
        let material = try #require(accept[name] as? [String: Any])
        let sid = try #require(material["sid"] as? String)
        let keyText = try #require(material["key"] as? String)
        let wkText = try #require(material["wk"] as? String)
        let key = try #require(Data(base64Encoded: keyText))
        let wk = try #require(Data(base64Encoded: wkText))
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        var frame: [String: Any] = ["type": "voice_channel_ready_v3", "callId": try #require(offer["callId"] as? String),
            "sessionId": try #require(offer["sessionId"] as? String), "from": try #require(offer["from"] as? String),
            "at": nowMs, "seq": Int64(1), "voiceRelay": voiceRelay, "videoRelay": videoRelay]
        let canonical = try #require(BeamioVoiceV4.frameCanonical(frame))
        let sig: String = try #require(BeamioNativeEthSigner.signEip191(
            privateKeyHex: String(repeating: "11", count: 32), message: canonical))
        frame["sig"] = sig
        let opened = BeamioVoiceV4Chunk.Opened(kind: 2, role: 0, flags: 0, seq: 0, captureMs: UInt64(nowMs),
            frameId: 0, fragIdx: 0, fragCnt: 1, data: try JSONSerialization.data(withJSONObject: frame))
        let literal = try BeamioVoiceV4Chunk.seal(locator: hexData(sid), key: key, wk: wk, frame: opened)
        return ["t": "c", "d": literal.dropFirst(36).base64EncodedString()]
    }

    /// The caller's relays reach the callee's running transport (B6 §5.4). Waits for the probe that adopting them starts.
    private func announceCaller(_ probe: LateMountProbe, channels: [String] = ["ev"]) async throws {
        let table = Self.fixtureRelayTable()
        try #require(table.count >= 2)
        let before = probe.lookupCount
        for name in channels {
            let sid = try #require((probe.accept[name] as? [String: Any])?["sid"] as? String)
            probe.deliver(sid: sid, try Self.callerReady(name, offer: probe.offer, accept: probe.accept,
                voiceRelay: table[0].domain, videoRelay: table[1].domain))
        }
        #expect(await Self.waitFor { probe.lookupCount > before }, "the caller's ready was adopted")
        try? await Task.sleep(for: .milliseconds(200))
    }

    /// Native answer up to the point where the accept has left.
    private func acceptNatively(_ probe: LateMountProbe) async {
        #expect(await Self.waitFor(10) { probe.listenCount == 2 }, "native accept path")
        probe.fireReady()
        #expect(await Self.waitFor(10) { probe.uplinkCount == 1 }, "one native accept")
    }

    // MARK: H43 B1 — a natively accepted call that ends before active tells the caller once

    /// The window "accept sent, caller's ready not yet in" sends too: the end goes to the caller's main mailbox.
    @Test func nativeHangUpBeforeActiveTellsTheCallerOnce() async throws {
        for announced in [false, true] {
            try await withLateMountCall { host, probe, callId, _ in
                await acceptNatively(probe)
                if announced { try await announceCaller(probe) }
                let sessionId = probe.ringSessionId
                #expect(probe.peerEndCount == 0)
                #expect(host.hangUpFromCallScreen(callId: callId, sessionId: sessionId))
                #expect(probe.peerEndList == [callId + ":" + sessionId])
                #expect(host.hangUpFromCallScreen(callId: callId, sessionId: sessionId) == false)
                #expect(probe.peerEndCount == 1)
            }
        }
    }

    @Test func systemEndBeforeActiveTellsTheCallerOnce() async throws {
        for userDeclined in [false, true] {
            try await withLateMountCall { host, probe, callId, _ in
                await acceptNatively(probe)
                let sessionId = probe.ringSessionId
                host.systemEnded(callId: callId, sessionId: sessionId, userDeclined: userDeclined)
                #expect(probe.peerEndList == [callId + ":" + sessionId])
                host.systemEnded(callId: callId, sessionId: sessionId, userDeclined: userDeclined)
                #expect(probe.peerEndCount == 1)
            }
        }
    }

    @Test func lostConnectionBeforeActiveTellsTheCallerOnce() async throws {
        try await withLateMountCall { host, probe, callId, _ in
            await acceptNatively(probe)
            let sessionId = probe.ringSessionId
            let sid = try #require((probe.accept["ev"] as? [String: Any])?["sid"] as? String)
            for _ in 0..<2 {
                let before = probe.openCount(sid: sid)
                probe.closeListen(sid: sid)
                #expect(await Self.waitFor(20) { probe.openCount(sid: sid) == before + 1 }, "listen reopened")
            }
            #expect(probe.peerEndCount == 0)
            probe.closeListen(sid: sid)
            #expect(await Self.waitFor(20) { !host.owns(callId: callId, sessionId: sessionId) }, "connection lost")
            #expect(probe.peerEndList == [callId + ":" + sessionId])
        }
    }

    @Test func setupDeadlineBeforeActiveTellsTheCallerOnce() async throws {
        try await withLateMountCall(ttlMs: 10_000) { host, probe, callId, _ in
            await acceptNatively(probe)
            let sessionId = probe.ringSessionId
            #expect(host.owns(callId: callId, sessionId: sessionId))
            #expect(await Self.waitFor(20) { !host.owns(callId: callId, sessionId: sessionId) }, "deadline reached")
            #expect(probe.peerEndList == [callId + ":" + sessionId])
        }
    }

    /// Before the accept leaves nothing is sent.
    @Test func endBeforeTheAcceptLeavesSendsNothing() async throws {
        try await withLateMountCall { host, probe, callId, _ in
            #expect(await Self.waitFor(10) { probe.listenCount == 2 })
            #expect(host.hangUpFromCallScreen(callId: callId, sessionId: probe.ringSessionId))
            try? await Task.sleep(for: .milliseconds(200))
            #expect(probe.uplinkCount == 0)
            #expect(probe.peerEndCount == 0)
        }
    }

    @Test func peerEndFirstAccountChangeAndSignOutSendNothing() async throws {
        // The caller ends first; a native end that follows finds no call and sends nothing back.
        try await withLateMountCall { host, probe, callId, _ in
            await acceptNatively(probe)
            let sessionId = probe.ringSessionId
            host.peerCancelled(callId: callId, sessionId: sessionId,
                               from: try #require(probe.offer["from"] as? String))
            #expect(!host.owns(callId: callId, sessionId: sessionId))
            #expect(host.hangUpFromCallScreen(callId: callId, sessionId: sessionId) == false)
            host.systemEnded(callId: callId, sessionId: sessionId)
            #expect(probe.peerEndCount == 0)
        }
        // Account switch: the new account's page reports ready.
        try await withLateMountCall { host, probe, callId, _ in
            await acceptNatively(probe)
            let other = "0x" + String(repeating: "e", count: 40)
            BeamioNativeAccountPointer.set(other)
            BeamioNativeAccountPointer.acceptRun(other)
            #expect(BeamioNativeAccountPointer.get() == other, "the switch took effect")
            host.pageReady(eoa: other, emit: { _, _ in })
            #expect(!host.owns(callId: callId, sessionId: probe.ringSessionId))
            #expect(probe.peerEndCount == 0)
        }
        // Sign-out: no current account, then an end from the call screen.
        try await withLateMountCall { host, probe, callId, _ in
            await acceptNatively(probe)
            BeamioNativeAccountPointer.clear()
            #expect(host.hangUpFromCallScreen(callId: callId, sessionId: probe.ringSessionId))
            #expect(probe.peerEndCount == 0)
        }
    }

    @Test func activeNativeCallDoesNotSendThePreConnectCancel() async throws {
        try await withLateMountCall(nodeTable: true) { host, probe, callId, _ in
            await acceptNatively(probe)
            try await announceCaller(probe, channels: ["ev", "eV"])
            #expect(await Self.waitFor(10) { probe.connectedCount == 1 }, "active")
            #expect(host.hangUpFromCallScreen(callId: callId, sessionId: probe.ringSessionId))
            try? await Task.sleep(for: .milliseconds(200))
            #expect(probe.peerEndCount == 0)
        }
    }

    /// The page path sends its own cancel, so the host sends none.
    @Test func pageAnsweredCallEndedNativelySendsNothing() async throws {
        try await withLateMountCall(mountBeforeAnswer: true, appActive: true) { host, probe, callId, _ in
            #expect(await Self.waitFor { probe.pageUnlockCount >= 1 }, "page path")
            host.systemEnded(callId: callId, sessionId: probe.ringSessionId)
            #expect(probe.uplinkCount == 0)
            #expect(probe.peerEndCount == 0)
        }
    }

    // MARK: H43 B2 — the page's endSystemCall does not end a natively answered call

    @Test func pageEndSystemCallLeavesANativelyAnsweredCallRunning() async throws {
        try await withLateMountCall(mountBeforeAnswer: true, nodeTable: true) { host, probe, callId, _ in
            let sessionId = probe.ringSessionId
            // Answered, accept not sent yet.
            #expect(host.keepsNativeAnswerFromPage(callId: callId, sessionId: sessionId))
            await acceptNatively(probe)
            #expect(host.keepsNativeAnswerFromPage(callId: callId, sessionId: sessionId))
            // Connected.
            try await announceCaller(probe, channels: ["ev", "eV"])
            #expect(await Self.waitFor(10) { probe.connectedCount == 1 }, "active")
            #expect(host.keepsNativeAnswerFromPage(callId: callId, sessionId: sessionId))
            #expect(probe.endCount == 0)
            #expect(host.owns(callId: callId, sessionId: sessionId))
            // Another call is not covered.
            #expect(!host.keepsNativeAnswerFromPage(callId: Self.lateMountHex32(), sessionId: sessionId))
            #expect(!host.keepsNativeAnswerFromPage(callId: callId, sessionId: Self.lateMountHex32()))
            // The native hang-up still ends it.
            #expect(host.hangUpFromCallScreen(callId: callId, sessionId: sessionId))
            #expect(probe.endCount == 1)
            #expect(!host.keepsNativeAnswerFromPage(callId: callId, sessionId: sessionId))
        }
    }

    /// Sign-out and account switch do not go through `endSystemCall`, and a call whose account is no longer current is
    /// not kept from it either. Ringing and page-answered calls behave as before.
    @Test func pageEndSystemCallIsNotHeldBackForOtherCalls() async throws {
        try await withLateMountCall { host, probe, callId, _ in
            let sessionId = probe.ringSessionId
            BeamioNativeAccountPointer.clear()
            #expect(!host.keepsNativeAnswerFromPage(callId: callId, sessionId: sessionId))
            BeamioNativeAccountPointer.set("0x" + String(repeating: "e", count: 40))
            #expect(!host.keepsNativeAnswerFromPage(callId: callId, sessionId: sessionId))
        }
        try await withLateMountCall(answer: false) { host, probe, callId, _ in
            #expect(!host.keepsNativeAnswerFromPage(callId: callId, sessionId: probe.ringSessionId))
        }
        try await withLateMountCall(mountBeforeAnswer: true, appActive: true) { host, probe, callId, _ in
            #expect(await Self.waitFor { probe.pageUnlockCount >= 1 }, "page path")
            #expect(!host.keepsNativeAnswerFromPage(callId: callId, sessionId: probe.ringSessionId))
        }
    }

    /// A cold passcode account: the gate is stubbed open so that only the missing key closes the path. The page unlocks as
    /// before; nothing goes up and the call is not ended.
    @Test func coldPasscodeAccountWithoutAKeyStaysOnThePageAndEndsNothing() async throws {
        try await withLateMountCall(keys: .passcodeCold) { host, probe, callId, mount in
            #expect(BeamioPasscodeSession.shared.persistedStanding(eoa: VoiceV4FixtureGuardian.calleeEoa) == .locked)
            mount()
            #expect(await Self.waitFor { probe.pageUnlockCount >= 1 })
            try? await Task.sleep(for: .milliseconds(300))
            #expect(probe.uplinkCount == 0)
            #expect(probe.listenCount == 0)
            #expect(probe.pageAcceptCount == 0)
            #expect(probe.endCount == 0)
            #expect(host.owns(callId: callId, sessionId: probe.ringSessionId))
        }
    }

    /// H38 r5 positive: a confirmed cold call with no page. The native accept goes up once when the listens are ready; the late page
    /// mounts afterwards, and a repeated ready from the same listens posts nothing more (one valid accept in total).
    // MARK: H46 M1 — the cold accept's deny and create-window paths, at the real call site

    /// A deny recorded while the routes are still pending ends the call failed at once; no accept is built, and the late
    /// routes start no listen.
    @Test func aDenyBeforeTheRoutesReturnEndsTheCallWithoutBuildingAnAccept() async throws {
        try await withLateMountCall(answer: false, holdRoutes: true) { host, probe, callId, _ in
            let sessionId = probe.ringSessionId
            BeamioCallKeyVerdictClose.observe(callId: callId, sessionId: sessionId, verdict: "deny_mismatch")
            try #require(host.answered(callId: callId, sessionId: sessionId))
            #expect(await Self.waitFor(10) { probe.failedEndCount == 1 }, "the deny ends the call failed before the routes return")
            #expect(probe.legacyEndCount == 1, "the page is told the call ended, once")
            #expect(probe.buildCount == 0, "no accept is built")
            probe.releaseRoutes(Self.fixtureRelayTable())
            try? await Task.sleep(for: .milliseconds(300))
            #expect(probe.listenCount == 0, "the late routes start no listen")
            #expect(probe.uplinkCount == 0)
            #expect(probe.buildCount == 0)
            #expect(probe.failedEndCount == 1)
            #expect(probe.legacyEndCount == 1)
        }
    }

    /// A deny that arrives while the accept is being built drops the result: nothing listens, and the call ends failed once.
    @Test func aDenyWhileTheAcceptIsBuiltEndsTheCallWithoutListening() async throws {
        try await withLateMountCall(preVerdict: "pass_same", denyDuringBuild: true) { _, probe, _, _ in
            #expect(await Self.waitFor(10) { probe.failedEndCount == 1 }, "the call ends failed")
            #expect(await Self.waitFor(10) { probe.buildCount == 1 }, "the accept was built once")
            try? await Task.sleep(for: .milliseconds(300))
            #expect(probe.listenCount == 0, "no listen starts for a call denied while it is built")
            #expect(probe.uplinkCount == 0)
            #expect(probe.failedEndCount == 1)
            #expect(probe.legacyEndCount == 1)
        }
    }

    @Test func confirmedColdCallPostsExactlyOneNativeAcceptAndTheLatePageAddsNone() async throws {
        try await withLateMountCall(deliverJudgedVerdict: true) { _, probe, _, mount in
            #expect(await Self.waitFor { probe.listenCount == 2 })
            probe.fireReady()
            #expect(await Self.waitFor { probe.uplinkCount == 1 })
            mount()
            probe.fireReady()
            try? await Task.sleep(for: .milliseconds(300))
            #expect(probe.uplinkCount == 1)
            #expect(probe.pageAcceptCount == 0)
        }
    }

    // MARK: - H43: the app is not active and the page is already mounted

    @Test func lockedScreenAnswerWithAResidentPageGoesUpNativelyOnce() async throws {
        try await withLateMountCall(mountBeforeAnswer: true, deliverJudgedVerdict: true) { host, probe, callId, _ in
            #expect(await Self.waitFor { probe.listenCount == 2 })
            probe.fireReady()
            #expect(await Self.waitFor { probe.uplinkCount == 1 })
            // Past the first unlock retry delay of the page path.
            try? await Task.sleep(for: .milliseconds(1300))
            probe.fireReady()
            try? await Task.sleep(for: .milliseconds(200))
            #expect(probe.uplinkCount == 1)
            #expect(probe.listenCount == 2)
            #expect(probe.pageUnlockCount == 0)
            #expect(probe.pageAcceptCount == 0)
            #expect(probe.endCount == 0)
            #expect(host.owns(callId: callId, sessionId: probe.committedIdentity["sessionId"] ?? ""))
            // No media yet: the call is not connected, so no call timer has started.
            #expect(probe.connectedCount == 0)
        }
    }

    @Test func foregroundActiveAnswerStaysOnThePageEvenWithAUsableKey() async throws {
        try await withLateMountCall(mountBeforeAnswer: true, appActive: true) { _, probe, _, _ in
            #expect(await Self.waitFor { probe.pageUnlockCount >= 1 })
            try? await Task.sleep(for: .milliseconds(300))
            #expect(probe.uplinkCount == 0)
            #expect(probe.listenCount == 0)
            #expect(probe.pageAcceptCount == 0)
        }
    }

    /// Locked and unknown standings with a usable key go up natively, once, and the page is never asked to unlock. The
    /// accept is built past `currentlyAuthorized`, which reads the same key rule.
    @Test func passcodeStatesWithAUsableKeyGoUpNativelyOnceFromAResidentPage() async throws {
        for keys in [CalleeKeys.keyRecord, CalleeKeys.passcodeUnlocked] {
            try await withLateMountCall(keys: keys, mountBeforeAnswer: true, deliverJudgedVerdict: true) { _, probe, _, _ in
                let standing = BeamioPasscodeSession.shared.persistedStanding(eoa: VoiceV4FixtureGuardian.calleeEoa)
                #expect(standing == (keys == .passcodeUnlocked ? .locked : .unknown))
                #expect(await Self.waitFor { probe.listenCount == 2 }, "native accept path")
                probe.fireReady()
                #expect(await Self.waitFor { probe.uplinkCount == 1 }, "one native accept")
                try? await Task.sleep(for: .milliseconds(300))
                #expect(probe.uplinkCount == 1)
                #expect(probe.pageUnlockCount == 0)
                #expect(probe.pageAcceptCount == 0)
                #expect(probe.endCount == 0)
            }
        }
    }

    /// Cold start: the VoIP wake opens a no-page session, so the SDK's production gate is G1 and it would refuse to sign.
    /// The gate is not stubbed here. With the page mounted before or after the answer, the page unlocks as before; nothing
    /// is sent natively and the call is not ended.
    @Test func coldStartWithTheProductionGateAtG1StaysOnThePageAndEndsNothing() async throws {
        for resident in [true, false] {
            try await withLateMountCall(gate: nil, mountBeforeAnswer: resident) { host, probe, callId, mount in
                #expect(BeamioConetChatModule.nativeGate() == .g1)
                #expect(BeamioNativeWallet.hasKey(eoa: VoiceV4FixtureGuardian.calleeEoa))
                if !resident { mount() }
                #expect(await Self.waitFor { probe.pageUnlockCount >= 1 }, "page unlock path")
                try? await Task.sleep(for: .milliseconds(300))
                #expect(probe.uplinkCount == 0)
                #expect(probe.listenCount == 0)
                #expect(probe.pageAcceptCount == 0)
                #expect(probe.endCount == 0)
                #expect(host.owns(callId: callId, sessionId: probe.ringSessionId))
            }
        }
    }

    @Test func repeatedAnswerAndLatePageCommandsAfterTheNativeCommitDoNothing() async throws {
        try await withLateMountCall(mountBeforeAnswer: true, deliverJudgedVerdict: true) { host, probe, callId, _ in
            #expect(await Self.waitFor { probe.listenCount == 2 })
            probe.fireReady()
            #expect(await Self.waitFor { probe.uplinkCount == 1 })
            // The exact identity of the committed call, so the refusals below are not caused by a stale generation.
            let identity = probe.committedIdentity
            let sessionId = try #require(identity["sessionId"])
            let generation = try #require(identity["generation"])
            var body: [String: Any] = ["callId": callId, "sessionId": sessionId, "generation": generation,
                                       "eoa": try #require(identity["eoa"])]

            #expect(host.answered(callId: callId, sessionId: sessionId) == false)

            body["reqId"] = 71
            var resumeAcks: [[String: Any]] = []
            var resumeContinued = false
            host.resume(body) { ack, next in
                resumeAcks.append(ack)
                if next != nil { resumeContinued = true }
                next?()
            }
            #expect(resumeAcks.count == 1)
            #expect(resumeAcks.first?["ok"] as? Bool == false)
            #expect(resumeContinued == false)

            var unlock = body
            unlock["reqId"] = 72
            unlock["type"] = "nativeIdentityCheck"
            var unlockAcks: [[String: Any]] = []
            host.unlock(unlock) { unlockAcks.append($0) }
            #expect(unlockAcks.count == 1)
            #expect(unlockAcks.first?["ok"] as? Bool == false)
            #expect(host.shown(body) == false)

            probe.fireReady()
            try? await Task.sleep(for: .milliseconds(300))
            #expect(probe.uplinkCount == 1)
            #expect(probe.listenCount == 2)
            #expect(probe.pageAcceptCount == 0)
            #expect(probe.endCount == 0)
            #expect(host.owns(callId: callId, sessionId: sessionId))
        }
    }

    /// The web content process can be killed or reloaded while the phone is locked, and again on return to the
    /// foreground. A natively accepted call is neither ended nor accepted a second time, whether the page was
    /// resident before the answer or only mounts afterwards.
    @Test func pageLossAndForegroundRecoveryNeitherEndNorResendTheNativeCall() async throws {
        typealias Gate = VoiceV4ColdAccept
        for resident in [true, false] {
            try await withLateMountCall(mountBeforeAnswer: resident, deliverJudgedVerdict: true) { host, probe, callId, mount in
                #expect(await Self.waitFor { probe.listenCount == 2 })
                // Page lost while the call is still being set up.
                host.pageGone()
                #expect(probe.endCount == 0)
                // Unlocked and back in the foreground: the page mounts again.
                Gate.appIsActive = { true }
                mount()
                probe.fireReady()
                #expect(await Self.waitFor { probe.uplinkCount == 1 })
                host.pageGone()
                mount()
                probe.fireReady()
                try? await Task.sleep(for: .milliseconds(300))
                #expect(probe.uplinkCount == 1)
                #expect(probe.listenCount == 2)
                #expect(probe.pageUnlockCount == 0)
                #expect(probe.pageAcceptCount == 0)
                #expect(probe.endCount == 0)
                #expect(host.owns(callId: callId, sessionId: probe.committedIdentity["sessionId"] ?? ""))
            }
        }
    }

    /// H38 r5 negative controls for the builder the cold path calls: a tampered offer and an expired offer are each refused as `invalidOffer`.
    @Test func buildVerifiedAcceptRefusesATamperedOfferAsInvalidOffer() {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        var offer = Self.lateMountOffer(to: VoiceV4FixtureGuardian.calleeEoa, nowMs: now,
                                        callId: Self.lateMountHex32(), sessionId: Self.lateMountHex32(),
                                        key: [UInt8](repeating: 0x11, count: 32))
        offer["codec"] = "tampered"
        let result = VoiceV4FixtureGuardian.verification.buildVerifiedAccept(offer, [:], [:],
            VoiceV4FixtureGuardian.calleeEoa, String(repeating: "7", count: 32), { String(repeating: "7", count: 32) }, now, now)
        var refused = false
        if case .failure(.invalidOffer) = result { refused = true }
        #expect(refused)
    }

    @Test func buildVerifiedAcceptRefusesAnExpiredOfferAsInvalidOffer() {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let offer = Self.lateMountOffer(to: VoiceV4FixtureGuardian.calleeEoa, nowMs: now - 300_000,
                                        callId: Self.lateMountHex32(), sessionId: Self.lateMountHex32(),
                                        key: [UInt8](repeating: 0x11, count: 32))
        let result = VoiceV4FixtureGuardian.verification.buildVerifiedAccept(offer, [:], [:],
            VoiceV4FixtureGuardian.calleeEoa, String(repeating: "7", count: 32), { String(repeating: "7", count: 32) }, now, now)
        var refused = false
        if case .failure(.invalidOffer) = result { refused = true }
        #expect(refused)
    }
}
