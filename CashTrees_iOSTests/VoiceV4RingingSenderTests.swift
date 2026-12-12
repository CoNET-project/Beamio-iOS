import Foundation
import Testing
@testable import ConetChatSDK
@testable import CashTrees_iOS

@MainActor
@Suite(.serialized)
struct VoiceV4RingingSenderTests {
    private static let caller = "0x" + String(repeating: "1", count: 40)
    private static let callee = "0x" + String(repeating: "a", count: 40)
    private static let armor = "-----BEGIN PGP PUBLIC KEY BLOCK-----\nstand-in\n-----END PGP PUBLIC KEY BLOCK-----"
    private static let fingerprint = String(repeating: "b", count: 40)

    private final class Probe: @unchecked Sendable {
        private let lock = NSLock()
        var now = Int64(Date().timeIntervalSince1970 * 1000)
        var verifyCode: String?
        var materialAvailable = true
        var live = true
        var holdNextPrepare = false
        var postResults: [Bool] = []
        var posted = 0
        var prepareCount = 0
        var verifyCount = 0
        private var pendingPrepare: (((VoiceV4RingingSender.CallerMaterial?) -> Void), VoiceV4RingingSender.CallerMaterial?)?
        private var liveChecksAfterFirstPostCount = 0
        var innerJSON: [String: Any]?
        var encryptedArmor = ""
        var usedTempArmor = ""
        var usedFingerprint = ""
        var recipient = ""
        var peerRoute = ""
        var noPush = false
        var offMain: [String: Bool] = [:]

        func note(_ key: String) {
            lock.lock(); defer { lock.unlock() }
            offMain[key] = !Thread.isMainThread
        }
        func verify() -> String? {
            lock.lock(); defer { lock.unlock() }
            verifyCount += 1
            offMain["verify"] = !Thread.isMainThread
            return verifyCode
        }
        func prepare(_ completion: @escaping (VoiceV4RingingSender.CallerMaterial?) -> Void) {
            lock.lock()
            prepareCount += 1
            offMain["prepare"] = !Thread.isMainThread
            let available = materialAvailable
            let value = VoiceV4RingingSender.CallerMaterial(localEoa: VoiceV4RingingSenderTests.callee,
                callerUserPgp: "verified-caller-pgp", callerRoute: "verified-caller-route")
            if holdNextPrepare {
                pendingPrepare = (completion, available ? value : nil)
                lock.unlock()
                return
            }
            lock.unlock()
            completion(available ? value : nil)
        }
        func hasPendingPrepare() -> Bool { lock.lock(); defer { lock.unlock() }; return pendingPrepare != nil }
        func releasePendingPrepare() {
            lock.lock()
            let pending = pendingPrepare
            pendingPrepare = nil
            lock.unlock()
            if let pending { pending.0(pending.1) }
        }
        func recordInner(_ plaintext: String, armor: String, fingerprint: String) -> String? {
            lock.lock(); defer { lock.unlock() }
            offMain["encrypt"] = !Thread.isMainThread
            usedTempArmor = armor
            usedFingerprint = fingerprint
            guard let data = plaintext.data(using: .utf8),
                  let inner = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            innerJSON = inner
            encryptedArmor = "-----BEGIN PGP MESSAGE-----\nprotected\n-----END PGP MESSAGE-----"
            return encryptedArmor
        }
        func seal(_ text: String, local: String, peerPgp: String, route: String, noPush: Bool) -> String? {
            lock.lock(); defer { lock.unlock() }
            offMain["seal"] = !Thread.isMainThread
            recipient = local + "|" + peerPgp
            peerRoute = route
            self.noPush = noPush
            return text.contains("BEGIN PGP MESSAGE") ? "sealed-chat-envelope" : nil
        }
        func post(_ armor: String, route: String) -> Bool {
            lock.lock(); defer { lock.unlock() }
            offMain["post"] = !Thread.isMainThread
            posted += 1
            peerRoute = route
            return postResults.isEmpty ? true : postResults.removeFirst()
        }
        func counts() -> (posted: Int, prepared: Int, verifies: Int) {
            lock.lock(); defer { lock.unlock() }
            return (posted, prepareCount, verifyCount)
        }
        func getLive() -> Bool {
            lock.lock(); defer { lock.unlock() }
            if posted > 0 { liveChecksAfterFirstPostCount += 1 }
            return live
        }
        func liveChecksAfterFirstPost() -> Int { lock.lock(); defer { lock.unlock() }; return liveChecksAfterFirstPostCount }
        func setLive(_ value: Bool) { lock.lock(); live = value; lock.unlock() }
        func currentNow() -> Int64 { lock.lock(); defer { lock.unlock() }; return now }
        func threadFlags() -> [String: Bool] { lock.lock(); defer { lock.unlock() }; return offMain }
    }

    private func offer(nowMs: Int64? = nil, callId: String? = nil, sessionId: String? = nil) -> [String: Any] {
        let now = nowMs ?? Int64(Date().timeIntervalSince1970 * 1000)
        let randomCall = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(32))
        let randomSession = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(32))
        return [
            "type": "voice_call_offer_v1", "proto": 4,
            "callId": callId ?? randomCall,
            "sessionId": sessionId ?? randomSession,
            "from": Self.caller, "to": Self.callee,
            "createdAt": now, "expiresAt": now + 120_000, "timestamp": now,
            "cv": ["tempPgpArmor": Self.armor, "tempPgpFpr": Self.fingerprint],
        ]
    }

    private func sender(_ probe: Probe) -> VoiceV4RingingSender {
        VoiceV4RingingSender(dependencies: .init(
            nowMs: { probe.currentNow() },
            localAccount: { Self.callee },
            verifyOfferFailureCode: { _, _, _ in probe.verify() },
            prepareCallerMaterial: { _, completion in probe.prepare(completion) },
            encryptInner: { plaintext, armor, fingerprint in probe.recordInner(plaintext, armor: armor, fingerprint: fingerprint) },
            sealChatMessage: { text, local, pgp, route, noPush in probe.seal(text, local: local, peerPgp: pgp, route: route, noPush: noPush) },
            postSealedChatMessage: { armor, route in probe.post(armor, route: route) }))
    }

    private func waitFor(_ seconds: Double = 2, until condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        repeat {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        } while Date() < deadline
        return condition()
    }

    private func verification(_ probe: Probe) -> VoiceV4VerificationDependency {
        VoiceV4VerificationDependency(
            verifyOffer: { _, _, _ in true },
            verifyAccept: { _, _, _, _ in true },
            verifyReceivedAccept: { _, _, _, _, _, _, _ in true },
            buildVerifiedAccept: { _, _, _, _, _, _, _, _ in .success([:]) },
            verifyOfferFailureCode: { _, _, _ in probe.verify() })
    }

    private func system(ringing: Bool = false, reportError: Error? = nil) -> VoiceV4HostCall.SystemIO {
        VoiceV4HostCall.SystemIO(
            hasCall: { false }, isRinging: { _, _ in ringing },
            report: { _, _, completion in completion(reportError) },
            start: { _, _, _ in }, connected: { _, _, _ in }, closeSurface: { _ in },
            deactivateAudio: {}, end: { _, _ in }, legacyEnded: { _, _ in }, mediaReceived: { _, _ in })
    }

    private func heldReportSystem(_ hold: @escaping (@escaping (Error?) -> Void) -> Void) -> VoiceV4HostCall.SystemIO {
        VoiceV4HostCall.SystemIO(
            hasCall: { false }, isRinging: { _, _ in false },
            report: { _, _, completion in hold(completion) },
            start: { _, _, _ in }, connected: { _, _, _ in }, closeSurface: { _ in },
            deactivateAudio: {}, end: { _, _ in }, legacyEnded: { _, _ in }, mediaReceived: { _, _ in })
    }

    private func audio() -> VoiceV4HostCall.AudioIO {
        VoiceV4HostCall.AudioIO(start: { _ in }, stop: {}, setMuted: { _ in }, play: { _ in })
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

    private func mainQueueFence() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private func assertNoSendAfterFence(_ probe: Probe, verifiesBefore: Int) async {
        await mainQueueFence()
        let observedSendWork = await waitFor(0.3) {
            let counts = probe.counts()
            return counts.verifies > verifiesBefore || counts.posted > 0
        }
        #expect(!observedSendWork)
        #expect(probe.counts().posted == 0)
    }

    private func restoreDefault(_ value: Any?, key: String) {
        if let value { UserDefaults.standard.set(value, forKey: key) }
        else { UserDefaults.standard.removeObject(forKey: key) }
    }

    private func defaultsMatch(_ current: Any?, _ saved: Any?) -> Bool {
        guard let saved else { return current == nil }
        guard let current else { return false }
        if let currentDictionary = current as? NSDictionary { return currentDictionary.isEqual(saved) }
        return (current as? NSObject)?.isEqual(saved) ?? false
    }

    @Test func testV4AdmitRinging_softReportSuccess_sendsProtected9KeyRingingOnce() async {
        await withPointer {
            let probe = Probe()
            let host = VoiceV4HostCall(verification: verification(probe), system: system(), audio: audio(),
                                       ringingSender: sender(probe))
            let incoming = offer()
            host.retainIncoming(incoming)
            #expect(await waitFor { host.owns(callId: incoming["callId"] as! String,
                                               sessionId: incoming["sessionId"] as! String) })
            #expect(await waitFor { probe.counts().posted == 1 }, "send counts: \(probe.counts())")
            let inner = probe.innerJSON ?? [:]
            #expect(Set(inner.keys) == OfferV4Verifier.controlKeys)
            #expect(inner["type"] as? String == "voice_call_ringing_v1")
            #expect(OfferV4Verifier.integer(inner["proto"]) == 4)
            #expect(inner["to"] as? String == Self.caller)
            #expect(OfferV4Verifier.integer(inner["expiresAt"]) == OfferV4Verifier.integer(incoming["expiresAt"]))
            #expect(OfferV4Verifier.validPreconnectControl(inner, nowMs: Int64(Date().timeIntervalSince1970 * 1000)))
            #expect(probe.encryptedArmor.contains("BEGIN PGP MESSAGE"))
            #expect(probe.usedTempArmor == Self.armor)
            #expect(probe.usedFingerprint == Self.fingerprint)
            #expect(probe.noPush)
            #expect(probe.recipient == Self.callee + "|verified-caller-pgp")
            #expect(probe.peerRoute == "verified-caller-route")
            #expect(probe.counts().posted == 1)
            host.systemReset()
        }
    }

    @Test func testV4AdmitRinging_softReportError_doesNotSendRinging() async {
        await withPointer {
            let probe = Probe()
            let host = VoiceV4HostCall(verification: verification(probe), system: system(reportError: NSError(domain: "test", code: 1)),
                                       audio: audio(), ringingSender: sender(probe))
            host.retainIncoming(offer())
            try? await Task.sleep(for: .milliseconds(100))
            #expect(probe.counts().posted == 0)
            #expect(probe.counts().prepared == 0)
            host.systemReset()
        }
    }

    @Test func testV4AdmitRinging_alreadyRingingPushKit_verifiesOfferAndSendsOnce() async {
        await withPointer {
            let probe = Probe()
            let host = VoiceV4HostCall(verification: verification(probe), system: system(ringing: true), audio: audio(),
                                       ringingSender: sender(probe))
            let incoming = offer()
            host.retainIncoming(incoming)
            #expect(host.owns(callId: incoming["callId"] as! String, sessionId: incoming["sessionId"] as! String))
            #expect(await waitFor { probe.counts().posted == 1 }, "send counts: \(probe.counts())")
            #expect(probe.counts().verifies >= 1)
            host.systemReset()
        }
    }

    @Test func testV4Ringing_busySilenced_doesNotSend() async {
        await withPointer {
            let ledger = BeamioBusyLedger.shared
            let savedSnapshot = ledger.read()
            let probe = Probe()
            let incoming = offer()
            let cid = incoming["callId"] as! String
            let sid = incoming["sessionId"] as! String
            var reportCompletion: ((Error?) -> Void)?
            let host = VoiceV4HostCall(verification: verification(probe),
                system: heldReportSystem { reportCompletion = $0 }, audio: audio(), ringingSender: sender(probe))
            defer {
                host.systemReset()
                ledger.publish(savedSnapshot)
            }
            host.retainIncoming(incoming)
            #expect(await waitFor { host.owns(callId: cid, sessionId: sid) && reportCompletion != nil })
            #expect(host.owns(callId: cid, sessionId: sid))
            let verifiesBefore = probe.counts().verifies
            ledger.publish(BeamioBusySnapshot(live: [.init(uuid: UUID(), ids: ["other-c", "other-s"])]))
            reportCompletion?(nil)
            await assertNoSendAfterFence(probe, verifiesBefore: verifiesBefore)
        }
    }

    @Test func testV4Ringing_callerKeyJudgementFailed_doesNotSend() async {
        let probe = Probe(); probe.materialAvailable = false
        let instance = sender(probe)
        instance.sendIfNeeded(offer: offer()) { true }
        #expect(await waitFor { probe.counts().prepared == 1 }, "send counts: \(probe.counts())")
        #expect(probe.counts().verifies == 1)
        #expect(probe.counts().posted == 0)
    }

    @Test func testV4Ringing_relayKeyCheckFailed_bothBranches_doNotSend() async {
        await withPointer {
            let rejected = "relay_key_check_failed"
            let softProbe = Probe(); softProbe.verifyCode = rejected
            let softHost = VoiceV4HostCall(verification: verification(softProbe), system: system(), audio: audio(),
                                           ringingSender: sender(softProbe))
            softHost.retainIncoming(offer())
            try? await Task.sleep(for: .milliseconds(150))
            #expect(softProbe.counts().posted == 0)
            #expect(softProbe.counts().prepared == 0)
            softHost.systemReset()

            let pushProbe = Probe(); pushProbe.verifyCode = rejected
            let pushHost = VoiceV4HostCall(verification: verification(pushProbe), system: system(ringing: true), audio: audio(),
                                           ringingSender: sender(pushProbe))
            pushHost.retainIncoming(offer())
            try? await Task.sleep(for: .milliseconds(150))
            #expect(pushProbe.counts().posted == 0)
            #expect(pushProbe.counts().prepared == 0)
            pushHost.systemReset()
        }
    }

    @Test func testV4Ringing_peerCancelledOrEnded_doesNotSend() async {
        await withPointer {
            let strictKey = "beamio.voice.strictEnded"
            let savedStrict = UserDefaults.standard.object(forKey: strictKey)
            do {
                defer { restoreDefault(savedStrict, key: strictKey) }
                let probe = Probe()
                probe.holdNextPrepare = true
                let incoming = offer()
                let cid = incoming["callId"] as! String
                let sid = incoming["sessionId"] as! String
                var reportCompletion: ((Error?) -> Void)?
                let host = VoiceV4HostCall(verification: verification(probe),
                    system: heldReportSystem { reportCompletion = $0 }, audio: audio(), ringingSender: sender(probe))
                defer { host.systemReset() }
                host.retainIncoming(incoming)
                #expect(await waitFor { host.owns(callId: cid, sessionId: sid) && reportCompletion != nil })
                #expect(host.owns(callId: cid, sessionId: sid))
                let verifiesBefore = probe.counts().verifies
                reportCompletion?(nil)
                #expect(await waitFor { probe.hasPendingPrepare() })
                host.peerCancelled(callId: cid, sessionId: sid, from: Self.caller)
                #expect(!host.owns(callId: cid, sessionId: sid))
                probe.releasePendingPrepare()
                await assertNoSendAfterFence(probe, verifiesBefore: verifiesBefore + 1)
                host.systemReset()
            }
            #expect(defaultsMatch(UserDefaults.standard.object(forKey: strictKey), savedStrict))
        }
    }

    @Test func testV4Ringing_remoteEndedAfterAdmission_doesNotSend() async {
        await withPointer {
            let remoteKey = "beamio.voice.remoteEnded"
            let savedRemote = UserDefaults.standard.object(forKey: remoteKey)
            let probe = Probe()
            let incoming = offer()
            let cid = incoming["callId"] as! String
            let sid = incoming["sessionId"] as! String
            var reportCompletion: ((Error?) -> Void)?
            let host = VoiceV4HostCall(verification: verification(probe),
                system: heldReportSystem { reportCompletion = $0 }, audio: audio(), ringingSender: sender(probe))
            do {
                defer { host.systemReset(); restoreDefault(savedRemote, key: remoteKey) }
                host.retainIncoming(incoming)
                #expect(await waitFor { host.owns(callId: cid, sessionId: sid) && reportCompletion != nil })
                #expect(host.owns(callId: cid, sessionId: sid))
                let verifiesBefore = probe.counts().verifies
                let nowSec = Date().timeIntervalSince1970
                UserDefaults.standard.set([cid: nowSec, sid: nowSec], forKey: remoteKey)
                #expect(BeamioNativeVoiceSignaling.wasRemoteEnded(callId: cid, sessionId: sid))
                #expect(!BeamioNativeVoiceSignaling.wasLocallyEnded(callId: cid, sessionId: sid))
                #expect(!BeamioNativeVoiceSignaling.wasStrictEnded(callId: cid, sessionId: sid))
                reportCompletion?(nil)
                await assertNoSendAfterFence(probe, verifiesBefore: verifiesBefore)
            }
            #expect(defaultsMatch(UserDefaults.standard.object(forKey: remoteKey), savedRemote))
        }
    }

    @Test func testV4Ringing_locallyEndedAfterAdmission_doesNotSend() async {
        await withPointer {
            let localKey = "beamio.voice.locallyEnded"
            let strictKey = "beamio.voice.strictEnded"
            let savedLocal = UserDefaults.standard.object(forKey: localKey)
            let savedStrict = UserDefaults.standard.object(forKey: strictKey)
            let probe = Probe()
            let incoming = offer()
            let cid = incoming["callId"] as! String
            let sid = incoming["sessionId"] as! String
            var reportCompletion: ((Error?) -> Void)?
            let host = VoiceV4HostCall(verification: verification(probe),
                system: heldReportSystem { reportCompletion = $0 }, audio: audio(), ringingSender: sender(probe))
            do {
                defer {
                    host.systemReset()
                    restoreDefault(savedLocal, key: localKey)
                    restoreDefault(savedStrict, key: strictKey)
                }
                host.retainIncoming(incoming)
                #expect(await waitFor { host.owns(callId: cid, sessionId: sid) && reportCompletion != nil })
                #expect(host.owns(callId: cid, sessionId: sid))
                let verifiesBefore = probe.counts().verifies
                BeamioNativeVoiceSignaling.markLocallyEnded(callId: cid, sessionId: "")
                #expect(BeamioNativeVoiceSignaling.wasLocallyEnded(callId: cid, sessionId: sid))
                #expect(!BeamioNativeVoiceSignaling.wasStrictEnded(callId: cid, sessionId: sid))
                reportCompletion?(nil)
                await assertNoSendAfterFence(probe, verifiesBefore: verifiesBefore)
            }
            #expect(defaultsMatch(UserDefaults.standard.object(forKey: localKey), savedLocal))
            #expect(defaultsMatch(UserDefaults.standard.object(forKey: strictKey), savedStrict))
        }
    }

    @Test func testV4Ringing_strictlyEndedAfterAdmission_doesNotSend() async {
        await withPointer {
            let strictKey = "beamio.voice.strictEnded"
            let savedStrict = UserDefaults.standard.object(forKey: strictKey)
            let probe = Probe()
            let incoming = offer()
            let cid = incoming["callId"] as! String
            let sid = incoming["sessionId"] as! String
            var reportCompletion: ((Error?) -> Void)?
            let host = VoiceV4HostCall(verification: verification(probe),
                system: heldReportSystem { reportCompletion = $0 }, audio: audio(), ringingSender: sender(probe))
            do {
                defer { host.systemReset(); restoreDefault(savedStrict, key: strictKey) }
                host.retainIncoming(incoming)
                #expect(await waitFor { host.owns(callId: cid, sessionId: sid) && reportCompletion != nil })
                #expect(host.owns(callId: cid, sessionId: sid))
                let verifiesBefore = probe.counts().verifies
                BeamioNativeVoiceSignaling.markStrictEnded(callId: cid, sessionId: sid)
                #expect(BeamioNativeVoiceSignaling.wasStrictEnded(callId: cid, sessionId: sid))
                #expect(!BeamioNativeVoiceSignaling.wasLocallyEnded(callId: cid, sessionId: sid))
                reportCompletion?(nil)
                await assertNoSendAfterFence(probe, verifiesBefore: verifiesBefore)
            }
            #expect(defaultsMatch(UserDefaults.standard.object(forKey: strictKey), savedStrict))
        }
    }

    @Test func testV4Ringing_answeredBeforeSend_doesNotSend() async {
        await withPointer {
            let probe = Probe()
            let incoming = offer()
            let cid = incoming["callId"] as! String
            let sid = incoming["sessionId"] as! String
            var reportCompletion: ((Error?) -> Void)?
            let host = VoiceV4HostCall(verification: verification(probe),
                system: heldReportSystem { reportCompletion = $0 }, audio: audio(), ringingSender: sender(probe))
            defer { host.systemReset() }
            host.retainIncoming(incoming)
            #expect(await waitFor { host.owns(callId: cid, sessionId: sid) && reportCompletion != nil })
            #expect(host.owns(callId: cid, sessionId: sid))
            let verifiesBefore = probe.counts().verifies
            #expect(host.answered(callId: cid, sessionId: sid))
            #expect(host.owns(callId: cid, sessionId: sid))
            reportCompletion?(nil)
            await assertNoSendAfterFence(probe, verifiesBefore: verifiesBefore)
        }
    }

    @Test func testV4Ringing_callOrSessionMismatchOrUnverified_doesNotSend() async {
        let probe = Probe()
        let invalid = offer(callId: "not-a-call-id")
        sender(probe).sendIfNeeded(offer: invalid) { true }
        let stale = offer(nowMs: Int64(Date().timeIntervalSince1970 * 1000) - 200_000)
        sender(probe).sendIfNeeded(offer: stale) { true }
        var wrongAccount = offer()
        wrongAccount["to"] = Self.caller
        sender(probe).sendIfNeeded(offer: wrongAccount) { true }
        #expect(probe.counts().posted == 0)
        #expect(probe.counts().prepared == 0)
    }

    @Test func testV4Ringing_duplicateTriggerSameCall_dedupesToSingleSend() async {
        let probe = Probe()
        let instance = sender(probe)
        let incoming = offer()
        instance.sendIfNeeded(offer: incoming) { true }
        instance.sendIfNeeded(offer: incoming) { true }
        #expect(await waitFor { probe.counts().posted == 1 })
        try? await Task.sleep(for: .milliseconds(100))
        #expect(probe.counts().posted == 1)
    }

    @Test func testV4Ringing_postFailure_retriesOnceThenReleasesDedupe() async {
        let probe = Probe(); probe.postResults = [false, true]
        let instance = sender(probe)
        let incoming = offer()
        instance.sendIfNeeded(offer: incoming) { probe.getLive() }
        #expect(await waitFor(3) { probe.counts().posted == 2 })
        instance.sendIfNeeded(offer: incoming) { true }
        try? await Task.sleep(for: .milliseconds(100))
        #expect(probe.counts().posted == 2)

        let failProbe = Probe(); failProbe.postResults = [false, false, true]
        let failSender = sender(failProbe)
        let retryOffer = offer(callId: String(repeating: "3", count: 32), sessionId: String(repeating: "4", count: 32))
        failSender.sendIfNeeded(offer: retryOffer) { true }
        #expect(await waitFor(3) { failProbe.counts().posted == 2 })
        failSender.sendIfNeeded(offer: retryOffer) { true }
        #expect(await waitFor { failProbe.counts().posted == 3 })
        failProbe.setLive(false)
        try? await Task.sleep(for: .milliseconds(800))
        #expect(failProbe.counts().posted == 3)
    }

    @Test func testV4Ringing_endedBeforeRetry_abortsSecondPost() async {
        let probe = Probe()
        probe.postResults = [false, true]
        let instance = sender(probe)
        instance.sendIfNeeded(offer: offer(), isStillLive: { probe.getLive() })
        #expect(await waitFor { probe.counts().posted == 1 })
        probe.setLive(false)
        #expect(await waitFor(2) { probe.liveChecksAfterFirstPost() >= 1 || probe.counts().posted >= 2 })
        #expect(probe.liveChecksAfterFirstPost() >= 1)
        #expect(probe.counts().posted == 1)
    }

    @Test func testV4Ringing_runsOffMainThread() async {
        let probe = Probe()
        let instance = sender(probe)
        instance.sendIfNeeded(offer: offer()) { true }
        #expect(await waitFor { probe.counts().posted == 1 }, "send counts: \(probe.counts())")
        let flags = probe.threadFlags()
        #expect(flags["verify"] == true)
        #expect(flags["prepare"] == true)
        #expect(flags["encrypt"] == true)
        #expect(flags["seal"] == true)
        #expect(flags["post"] == true)
    }
}
