import Foundation
import Testing
@testable import ConetChatSDK
@testable import CashTrees_iOS

/// Pre-answer cancel fallback and the no-session ring window on the host side.
///
/// Every ring in these cases comes through the real inbound path on `VoiceV4HostCall.shared` (peer cancel lands
/// there): envelope verification → `retainIncoming` → A1-2 off-main → admit. Offers are signed inside the test
/// with per-run keys (SDK canonical forms), backed by FixtureGuardian and real CallKit on the host. No real user account is involved.
///
/// Call ids and session ids are random per case. The ended markers the product writes are persisted in UserDefaults
/// with a 1200 s TTL and survive process exit, so fixed ids would make a second run on the same simulator reject its
/// rings. Each test also clears the four persisted voice markers on entry.
@MainActor
@Suite(.serialized)
struct VoiceV4ColdRingTests {
    nonisolated private static let callee = "0x" + String(repeating: "a", count: 40)
    nonisolated private static let tempAddress = "0x" + String(repeating: "d", count: 40)
    /// Channel session ids are "3" and "4" (see `signedOffer`), so random ids must avoid those digits.
    nonisolated private static let idDigits = Array("01256789abcdef")

    /// A random 32-digit lowercase hex id that passes `OfferV4Verifier.hex32` and never equals a channel session id.
    private static func randomId() -> String { String((0..<32).map { _ in idDigits.randomElement()! }) }

    /// The four persisted voice markers the product writes on end and busy. Cleared so a case starts from no record.
    private static func clearPersistedVoiceState() {
        for key in ["beamio.voice.strictEnded", "beamio.voice.locallyEnded", "beamio.voice.remoteEnded", "beamio.voice.busyRejected"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    private static func nowMs() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    /// The app's node watcher writes the live roster into the table the fixture uses. A write that lands while a case
    /// waits replaces the fixture and fails the case. The first case of the process therefore kicks the watcher and waits
    /// (bounded, failing explicitly on timeout) until the live table has landed; cases after it see no new write.
    private static var liveTableSettled = false

    private static func waitForLiveTableOnce() async {
        guard !liveTableSettled else { return }
        if BeamioChatPgpKeychain.loadSiNodes().isEmpty {
            BeamioGuardianRoster.kick()
            let until = Date().addingTimeInterval(60)
            while BeamioChatPgpKeychain.loadSiNodes().isEmpty, Date() < until {
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        let landed = !BeamioChatPgpKeychain.loadSiNodes().isEmpty
        #expect(landed, "the live node table did not land within 60 s; the case cannot start without it")
        liveTableSettled = landed
    }

    /// The account pointer is shared by every suite in the process. Set it for one case and restore it after.
    /// The whole case runs inside `VoiceHostPointerGate`, so it never overlaps a case of another gated suite.
    private func withPointer<T>(_ eoa: String, _ body: () async throws -> T) async rethrows -> T {
        try await VoiceHostPointerGate.run {
            let saved = BeamioNativeAccountPointer.get()
            let host = VoiceV4HostCall.shared
            BeamioNativeAccountPointer.set(eoa)
            await Self.waitForLiveTableOnce()
            let seeded = VoiceV4FixtureGuardian.install()
            #expect(seeded > 0, "VoiceV4FixtureGuardian.install produced 0 SiNodes")
            // install() enters G2 as fixture callee (0x1563…) via acceptRun; get() prefers runAccount
            // over persisted set(eoa). Re-accept the case EOA so Self.current(offer.to) can pass.
            BeamioNativeAccountPointer.acceptRun(eoa)
            defer {
                host.systemReset()
                VoiceV4FixtureGuardian.restore()
                BeamioNativeAccountPointer.dropRun()
                if saved.isEmpty { BeamioNativeAccountPointer.clear() } else { BeamioNativeAccountPointer.set(saved) }
            }
            return try await body()
        }
    }

    /// A fresh secp256k1 key for one run. Nothing is stored and nothing is shared between cases.
    private static func freshKey() -> [UInt8] {
        while true {
            let bytes = (0..<32).map { _ in UInt8.random(in: 0...255) }
            if BeamioNativeEthSigner.isValidKey(bytes) { return bytes }
        }
    }

    private static func address(of key: [UInt8]) -> String {
        guard let addr = BeamioNativeEthSigner.address(privateKey: key)?.lowercased() else {
            Issue.record("VoiceV4ColdRingTests: address(privateKey:) returned nil")
            return ""
        }
        return addr
    }

    private final class BundleToken {}

    /// B6: every offer channel needs `relayArmor` for `offerCanonical`. cv and cV use distinct fixture armors.
    private static func fixtureRelayArmors() -> (cv: String, cV: String) {
        if let url = Bundle(for: BundleToken.self).url(forResource: "offer-accept", withExtension: "json"),
           let root = try? JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any],
           let offer = root["offer"] as? [String: Any],
           let cv = offer["cv"] as? [String: Any],
           let cV = offer["cV"] as? [String: Any],
           let cvArmor = cv["relayArmor"] as? String, !cvArmor.isEmpty,
           let cVArmor = cV["relayArmor"] as? String, !cVArmor.isEmpty {
            return (cvArmor, cVArmor)
        }
        return ("", "")
    }

    /// An offer from `key` to `to`, with both channel signatures and the offer signature made by the SDK's canonical
    /// forms. The result passes `BeamioVoiceV4.verifyOffer` at the time it is built.
    private static func signedOffer(callId: String, sessionId: String, key: [UInt8], to: String,
                                    createdAt: Int64) -> [String: Any] {
        let from = address(of: key)
        let expires = createdAt + 120_000
        let armors = fixtureRelayArmors()
        func channel(_ role: String, sid: String, armor: String) -> [String: Any] {
            var ch: [String: Any] = ["sid": sid, "key": "AAAA", "wk": "AAAA", "temp": tempAddress, "tempPgpFpr": "",
                                     "relayArmor": armor]
            var auth: [String: Any] = ["from": from, "validUntil": expires]
            ch["auth"] = auth
            guard let canonical = BeamioVoiceV4.authCanonical(callId: callId, sessionId: sessionId, role: role, channel: ch),
                  let sig = BeamioNativeEthSigner.signEip191(privateKey: key, message: canonical) else {
                Issue.record("VoiceV4ColdRingTests: authCanonical/signEip191 failed")
                return ch
            }
            auth["sig"] = sig
            ch["auth"] = auth
            return ch
        }
        var offer: [String: Any] = [
            "type": "voice_call_offer_v1", "proto": 4, "callId": callId, "sessionId": sessionId,
            "from": from, "to": to, "codec": "opus", "createdAt": createdAt, "expiresAt": expires,
            "timestamp": createdAt,
            "cv": channel("cv", sid: String(repeating: "3", count: 32), armor: armors.cv),
            "cV": channel("cV", sid: String(repeating: "4", count: 32), armor: armors.cV),
        ]
        guard let canonical = BeamioVoiceV4.offerCanonical(offer),
              let sig = BeamioNativeEthSigner.signEip191(privateKey: key, message: canonical) else {
            Issue.record("VoiceV4ColdRingTests: offerCanonical/signEip191 failed")
            return offer
        }
        offer["sig"] = sig
        return offer
    }

    /// The mailbox line for an offer: an envelope whose signed text is the offer, signed by `key`.
    private static func envelopeLine(_ offer: [String: Any], key: [UInt8]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: offer, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8),
              let sig = BeamioNativeEthSigner.signEip191(privateKey: key, message: text) else {
            Issue.record("VoiceV4ColdRingTests: envelope serialization failed")
            return ""
        }
        let envelope: [String: Any] = ["text": text, "signMessage": sig, "from": address(of: key)]
        guard let line = try? JSONSerialization.data(withJSONObject: envelope, options: [.sortedKeys]),
              let result = String(data: line, encoding: .utf8) else {
            Issue.record("VoiceV4ColdRingTests: outer envelope serialization failed")
            return ""
        }
        return result
    }

    /// Delivers an offer through the native mailbox entry, which verifies the envelope and then runs `retainIncoming`.
    private static func deliver(_ offer: [String: Any], key: [UInt8]) {
        VoiceV4HostCall.observe(line: envelopeLine(offer, key: key), from: address(of: key))
    }

    /// The same envelope and signature checks as `VoiceV4HostCall.observe`, then `retainIncoming`, run synchronously on
    /// the main actor.
    private static func deliverNow(_ offer: [String: Any], key: [UInt8]) {
        // The live roster may have overwritten the fixture table since install; re-seat it before the relay check.
        #expect(VoiceV4FixtureGuardian.reseatFixtureRoster(), "could not re-seat the fixture roster before delivery")
        let line = envelopeLine(offer, key: key)
        let verified = VoiceV4HostCall.verifiedEnvelopeOffer(line: line, from: address(of: key))
        #expect(verified != nil, "verifiedEnvelopeOffer rejected a freshly signed mailbox line")
        guard let verified else { return }
        // Reparsed offer must keep integer timestamps (`createdAt`/`expiresAt` may surface as Double).
        #expect(OfferV4Verifier.integer(verified["createdAt"]) != nil,
                "reparsed createdAt not accepted by OfferV4Verifier.integer")
        #expect(OfferV4Verifier.integer(verified["expiresAt"]) != nil,
                "reparsed expiresAt not accepted by OfferV4Verifier.integer")
        VoiceV4HostCall.shared.retainIncoming(verified)
    }

    /// A verified chat line whose envelope carries the signal as signed text. The handler under test receives it
    /// after the outer check, so the envelope signature is not re-checked here.
    private static func chatLine(type: String, callId: String, sessionId: String, from: String) -> String {
        let inner: [String: Any] = ["type": type, "callId": callId, "sessionId": sessionId]
        guard let innerData = try? JSONSerialization.data(withJSONObject: inner, options: [.sortedKeys]),
              let innerText = String(data: innerData, encoding: .utf8) else {
            Issue.record("VoiceV4ColdRingTests: chatLine inner serialization failed")
            return ""
        }
        let envelope: [String: Any] = ["text": innerText, "signMessage": "test", "from": from]
        guard let data = try? JSONSerialization.data(withJSONObject: envelope, options: [.sortedKeys]),
              let result = String(data: data, encoding: .utf8) else {
            Issue.record("VoiceV4ColdRingTests: chatLine outer serialization failed")
            return ""
        }
        return result
    }

    /// Drains `DispatchQueue.main` (`retainIncoming` admits the ring there) then sleeps until owned or timeout.
    private static func waitForRing(callId: String, sessionId: String, seconds: Double = 2) async -> Bool {
        let until = Date().addingTimeInterval(seconds)
        repeat {
            if VoiceV4HostCall.shared.owns(callId: callId, sessionId: sessionId) { return true }
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.async { cont.resume() }
            }
            try? await Task.sleep(for: .milliseconds(50))
        } while Date() < until
        return VoiceV4HostCall.shared.owns(callId: callId, sessionId: sessionId)
    }

    private static func waitForEnd(callId: String, sessionId: String, seconds: Double) async -> Bool {
        let until = Date().addingTimeInterval(seconds)
        repeat {
            if BeamioNativeVoiceSignaling.wasStrictEnded(callId: callId, sessionId: sessionId) { return true }
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.async { cont.resume() }
            }
            try? await Task.sleep(for: .milliseconds(100))
        } while Date() < until
        return BeamioNativeVoiceSignaling.wasStrictEnded(callId: callId, sessionId: sessionId)
    }

    /// Waits up to `seconds` for CallKit to report no live or in-flight call. Returns whether it is idle.
    /// The result is not discarded: a timeout must fail the case that waited (callers assert it).
    private static func waitForCallKitIdle(seconds: Double = 3) async -> Bool {
        let until = Date().addingTimeInterval(seconds)
        while BeamioVoipIncomingBootstrap.shared.callKit.hasLiveCallKitCall(), Date() < until {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.async { cont.resume() }
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return !BeamioVoipIncomingBootstrap.shared.callKit.hasLiveCallKitCall()
    }

    /// Ends a ring the way a local hang-up does, including the CallKit end, then waits until CallKit reports no live call.
    /// Without this, a later ring in the same case is held back by `hasCall()`.
    private static func endRing(_ id: String, sessionId: String) async {
        _ = VoiceV4HostCall.shared.hangUpFromCallScreen(callId: id, sessionId: sessionId)
        #expect(await waitForCallKitIdle(), "CallKit still reports a live or in-flight call after the ring ended")
    }

    @Test func noSessionRingEndsAtItsDeadline() async {
        await withPointer(Self.callee) {
            Self.clearPersistedVoiceState()
            let host = VoiceV4HostCall.shared
            host.systemReset()
            defer { host.systemReset() }
            // App launch / earlier suite may leave CallKit live; busy would swallow the ring.
            #expect(await Self.waitForCallKitIdle(seconds: 10),
                    "CallKit still reports a live or in-flight call before the deadline ring")
            let key = Self.freshKey()
            let callId = Self.randomId()
            let sid = Self.randomId()
            // Created 30 s ago: ~30 s left in the 60 s local ring window (async deliver + A1-2 must fit).
            let offer = Self.signedOffer(callId: callId, sessionId: sid, key: key,
                                         to: Self.callee, createdAt: Self.nowMs() - 30_000)
            #expect(VoiceV4FixtureGuardian.verification.verifyOffer(offer, Self.callee, Self.nowMs()))
            Self.deliverNow(offer, key: key)
            #expect(await Self.waitForRing(callId: callId, sessionId: sid, seconds: 8))
            #expect(await Self.waitForEnd(callId: callId, sessionId: sid, seconds: 35))
        }
    }

    @Test func peerChatEndEndsOnlyTheMatchingCallBeforeConnect() async {
        await withPointer(Self.callee) {
            Self.clearPersistedVoiceState()
            // The case before ends its CallKit call a few milliseconds after its host reset. Wait for CallKit to settle
            // so that call is not counted as a live call when this case rings.
            #expect(await Self.waitForCallKitIdle(), "CallKit still reports a live or in-flight call from an earlier case")
            let host = VoiceV4HostCall.shared
            let callerKey = Self.freshKey()
            let caller = Self.address(of: callerKey)
            let strangerKey = Self.freshKey()
            let stranger = Self.address(of: strangerKey)
            let sid = Self.randomId()

            /// Delivers a fresh offer from the caller and waits for its ring. `answered` also answers it.
            @MainActor func ring(_ id: String, answered: Bool = false) async -> Bool {
                let offer = Self.signedOffer(callId: id, sessionId: sid, key: callerKey, to: Self.callee, createdAt: Self.nowMs())
                Self.deliverNow(offer, key: callerKey)
                guard await Self.waitForRing(callId: id, sessionId: sid, seconds: 8) else { return false }
                return answered ? host.answered(callId: id, sessionId: sid) : true
            }

            // Wrong sender: a verified end from a stranger does not end the caller's ring.
            let c1 = Self.randomId()
            #expect(await ring(c1))
            BeamioNativeVoiceSignaling.handleVerifiedChatLine(
                line: Self.chatLine(type: "voice_end_v1", callId: c1, sessionId: sid, from: stranger),
                from: stranger)
            #expect(!BeamioNativeVoiceSignaling.wasStrictEnded(callId: c1, sessionId: sid))
            #expect(host.owns(callId: c1, sessionId: sid))
            await Self.endRing(c1, sessionId: sid)

            // Wrong callId.
            let c2 = Self.randomId()
            #expect(await ring(c2))
            BeamioNativeVoiceSignaling.handleVerifiedChatLine(
                line: Self.chatLine(type: "voice_end_v1", callId: Self.randomId(), sessionId: sid, from: caller),
                from: caller)
            #expect(!BeamioNativeVoiceSignaling.wasStrictEnded(callId: c2, sessionId: sid))
            #expect(host.owns(callId: c2, sessionId: sid))
            await Self.endRing(c2, sessionId: sid)

            // Wrong sessionId.
            let c3 = Self.randomId()
            #expect(await ring(c3))
            BeamioNativeVoiceSignaling.handleVerifiedChatLine(
                line: Self.chatLine(type: "voice_end_v1", callId: c3, sessionId: Self.randomId(), from: caller),
                from: caller)
            #expect(!BeamioNativeVoiceSignaling.wasStrictEnded(callId: c3, sessionId: sid))
            #expect(host.owns(callId: c3, sessionId: sid))
            await Self.endRing(c3, sessionId: sid)

            // Answered but not yet connected (no media authenticated): the caller's cancel ends the call (protocol section 5A).
            let c4 = Self.randomId()
            #expect(await ring(c4, answered: true))
            BeamioNativeVoiceSignaling.handleVerifiedChatLine(
                line: Self.chatLine(type: "voice_call_timeout_v1", callId: c4, sessionId: sid, from: caller),
                from: caller)
            #expect(BeamioNativeVoiceSignaling.wasStrictEnded(callId: c4, sessionId: sid))
            #expect(!host.owns(callId: c4, sessionId: sid))
            await Self.endRing(c4, sessionId: sid)

            // Matching callId, sessionId and caller, unanswered: the ringing call ends.
            let c5 = Self.randomId()
            #expect(await ring(c5))
            BeamioNativeVoiceSignaling.handleVerifiedChatLine(
                line: Self.chatLine(type: "voice_end_v1", callId: c5, sessionId: sid, from: caller),
                from: caller)
            #expect(BeamioNativeVoiceSignaling.wasStrictEnded(callId: c5, sessionId: sid))
            // The peer end finishes the host call but CallKit may still hold it; wait it out before the next case.
            await Self.endRing(c5, sessionId: sid)
        }
    }

    /// The cancel is recorded first and the offer is then delivered synchronously, so no case waits on a timer for the
    /// product to act. Path under test: `handleVerifiedChatLine` → `peerCancelled` (held) → `retainIncoming`
    /// (`mayRing` consumes the held cancel, no ring). CallKit must hold no live call before the case starts:
    /// `retainIncoming` answers busy and never rings while `hasCall()` is true, and a teardown left by an earlier
    /// case can outlast a short fixed wait, so the start state is settled and asserted rather than assumed.
    @Test func cancelThatArrivesBeforeTheOfferStopsThatRing() async {
        await withPointer(Self.callee) {
            Self.clearPersistedVoiceState()
            #expect(await Self.waitForCallKitIdle(seconds: 10),
                    "CallKit still reports a live or in-flight call from an earlier case")
            let key = Self.freshKey()
            let caller = Self.address(of: key)
            let sid = Self.randomId()
            let cancelled = Self.randomId()
            let control = Self.randomId()

            // The cancel comes first: no ring is on record yet. The offer must verify on its own, so the check below
            // cannot pass just because the offer was dropped.
            BeamioNativeVoiceSignaling.handleVerifiedChatLine(
                line: Self.chatLine(type: "voice_end_v1", callId: cancelled, sessionId: sid, from: caller),
                from: caller)
            let heldOffer = Self.signedOffer(callId: cancelled, sessionId: sid, key: key,
                                             to: Self.callee, createdAt: Self.nowMs())
            #expect(VoiceV4FixtureGuardian.verification.verifyOffer(heldOffer, Self.callee, Self.nowMs()))
            BeamioNativeAccountPointer.acceptRun(Self.callee)
            Self.deliverNow(heldOffer, key: key)
            #expect(!VoiceV4HostCall.shared.owns(callId: cancelled, sessionId: sid))

            // Control: an offer with no earlier cancel rings (admit is off-main; wait for ownership).
            BeamioNativeAccountPointer.acceptRun(Self.callee)
            Self.deliverNow(Self.signedOffer(callId: control, sessionId: sid, key: key,
                                             to: Self.callee, createdAt: Self.nowMs()), key: key)
            #expect(await Self.waitForRing(callId: control, sessionId: sid, seconds: 8))
            await Self.endRing(control, sessionId: sid)
        }
    }

    /// The live roster can overwrite the fixture node table while a case waits (the CallKit idle wait takes seconds). This
    /// case writes a roster without the fixture relays just before its offer, so the relay check fails unless the offer
    /// delivery re-seats the fixture roster first.
    @Test func ringSurvivesAChainRosterOverwriteBeforeTheOffer() async {
        await withPointer(Self.callee) {
            Self.clearPersistedVoiceState()
            #expect(await Self.waitForCallKitIdle(seconds: 10),
                    "CallKit still reports a live or in-flight call from an earlier case")
            let key = Self.freshKey()
            let sid = Self.randomId()
            let control = Self.randomId()
            #expect(VoiceV4FixtureGuardian.storeForeignRoster(), "could not write a roster without the fixture relays")
            BeamioNativeAccountPointer.acceptRun(Self.callee)
            Self.deliverNow(Self.signedOffer(callId: control, sessionId: sid, key: key,
                                             to: Self.callee, createdAt: Self.nowMs()), key: key)
            #expect(await Self.waitForRing(callId: control, sessionId: sid, seconds: 8))
            await Self.endRing(control, sessionId: sid)
        }
    }

    /// A held cancel is only good for its 60 s window. Real time is used (no clock injection): the cancel is held,
    /// the window is allowed to close, and then a still-valid offer from the same caller rings.
    @Test func cancelHeldPastItsWindowNoLongerStopsARing() async {
        await withPointer(Self.callee) {
            Self.clearPersistedVoiceState()
            // Other suites in the same run may leave a host call behind; `retainIncoming` rings nothing while one exists.
            VoiceV4HostCall.shared.systemReset()
            #expect(await Self.waitForCallKitIdle(), "CallKit still reports a live or in-flight call from an earlier case")
            let key = Self.freshKey()
            let caller = Self.address(of: key)
            let sid = Self.randomId()
            let callId = Self.randomId()

            BeamioNativeVoiceSignaling.handleVerifiedChatLine(
                line: Self.chatLine(type: "voice_end_v1", callId: callId, sessionId: sid, from: caller),
                from: caller)
            try? await Task.sleep(for: .seconds(61))
            // Parallel suites clear the shared account pointer in their init (NativeRecovery*), so set it again for this offer.
            BeamioNativeAccountPointer.acceptRun(Self.callee)
            #expect(await Self.waitForCallKitIdle(), "CallKit still reports a live or in-flight call before the offer")
            Self.deliverNow(Self.signedOffer(callId: callId, sessionId: sid, key: key,
                                             to: Self.callee, createdAt: Self.nowMs()), key: key)
            #expect(await Self.waitForRing(callId: callId, sessionId: sid, seconds: 8))
            await Self.endRing(callId, sessionId: sid)
        }
    }

    /// H46-B2: a call whose current verdict is non-pass must not be reported from the listen path. Counted over a 5 s
    /// window (the CallKit report takes about 2 s on the simulator). Red on the code as it was at e8af05c6 (count 1).
    /// H46-B2 (rework): a non-pass call the listen path sees is not taken by the host, not reported to CallKit, and not
    /// marked ended. Once the verdict is pass, the same offer rings. Observed through the host and the ended marks;
    /// no counter is read from product code.
    @Test func nonPassJudgedCallIsNotReportedFromTheListenPath() async {
        await withPointer(Self.callee) {
            Self.clearPersistedVoiceState()
            #expect(await Self.waitForCallKitIdle(seconds: 10),
                    "CallKit still reports a live or in-flight call before the listen-path case")
            let host = VoiceV4HostCall.shared
            host.systemReset()
            defer { host.systemReset() }
            let key = Self.freshKey()
            let callId = Self.randomId()
            let sid = Self.randomId()
            let offer = Self.signedOffer(callId: callId, sessionId: sid, key: key,
                                         to: Self.callee, createdAt: Self.nowMs())
            BeamioCallKeyVerdictClose.observe(callId: callId, sessionId: sid, verdict: "deny_mismatch")
            Self.deliverNow(offer, key: key)
            for _ in 0..<100 {
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    DispatchQueue.main.async { cont.resume() }
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
            #expect(!BeamioCallKeyVerdictClose.isReportedNow(callId: callId, sessionId: sid),
                    "a call whose verdict is non-pass was reported to CallKit from the listen path")
            #expect(!host.owns(callId: callId, sessionId: sid),
                    "the host took a call whose verdict is non-pass")
            #expect(!VoiceV4HostCall.hasEnded(callId: callId, sessionId: sid),
                    "the listen path marked a non-pass call as ended")
            #expect(!BeamioNativeVoiceSignaling.wasStrictEnded(callId: callId, sessionId: sid),
                    "the listen path strict-ended a non-pass call")
            BeamioCallKeyVerdictClose.observe(callId: callId, sessionId: sid, verdict: "pass_same")
            Self.deliverNow(offer, key: key)
            #expect(await Self.waitForRing(callId: callId, sessionId: sid, seconds: 8),
                    "the same offer did not ring after its verdict became pass")
            await Self.endRing(callId, sessionId: sid)
        }
    }

    /// H46-B2: unconfirmed, then pass for the same call: the later pass clears the mark and the call rings as before.
    @Test func unconfirmedThenPass_ringsAsBefore() async {
        await withPointer(Self.callee) {
            Self.clearPersistedVoiceState()
            #expect(await Self.waitForCallKitIdle(seconds: 10),
                    "CallKit still reports a live or in-flight call before the unconfirmed-then-pass case")
            let host = VoiceV4HostCall.shared
            host.systemReset()
            defer { host.systemReset() }
            let key = Self.freshKey()
            let callId = Self.randomId()
            let sid = Self.randomId()
            let offer = Self.signedOffer(callId: callId, sessionId: sid, key: key,
                                         to: Self.callee, createdAt: Self.nowMs())
            BeamioCallKeyVerdictClose.observe(callId: callId, sessionId: sid, verdict: "unconfirmed")
            BeamioCallKeyVerdictClose.observe(callId: callId, sessionId: sid, verdict: "pass_same")
            Self.deliverNow(offer, key: key)
            #expect(await Self.waitForRing(callId: callId, sessionId: sid, seconds: 8),
                    "a call that passed after an unconfirmed verdict did not ring")
            // The report mark is written in the CallKit completion, which can land after the host owns the call.
            var reported = false
            for _ in 0..<60 where !reported {
                reported = BeamioCallKeyVerdictClose.isReportedNow(callId: callId, sessionId: sid)
                if !reported {
                    try? await Task.sleep(for: .milliseconds(50))
                }
            }
            #expect(reported, "a passed call was not reported to CallKit")
            await Self.endRing(callId, sessionId: sid)
        }
    }
}

/// Caller-side refusal rule: a verified reject or timeout from the callee ends only this device's own pre-connect ring.
@Suite(.serialized)
struct VoiceV4OutgoingRefusalRuleTests {
    private static let local = "0x" + String(repeating: "a", count: 40)
    private static let peer = "0x" + String(repeating: "b", count: 40)
    private static let callId = String(repeating: "1", count: 32)
    private static let sessionId = String(repeating: "2", count: 32)

    private static func inner(type: String = "voice_call_reject_v1", reason: String? = "declined", proto: Int = 4,
                              callId: String = callId, sessionId: String = sessionId,
                              from: String = peer, to: String = local) -> [String: Any] {
        var body: [String: Any] = ["type": type, "proto": proto, "callId": callId, "sessionId": sessionId,
                                   "from": from, "to": to, "createdAt": 1_800_000_000_000, "expiresAt": 1_800_000_060_000,
                                   "timestamp": 1_800_000_000_000]
        if let reason { body["reason"] = reason }
        return body
    }

    private static func admit(_ body: [String: Any], lineFrom: String = peer, active: Bool = false,
                              callId: String = callId, sessionId: String = sessionId) -> Bool {
        VoiceV4OutgoingRefusalRule.admit(inner: body, lineFrom: lineFrom,
                                         call: (callId, sessionId, peer, local, active))
    }

    @Test func declinedRejectFromThePeerEndsThisRing() {
        #expect(Self.admit(Self.inner()))
    }

    @Test func busyRejectFromThePeerEndsThisRing() {
        #expect(Self.admit(Self.inner(reason: "busy")))
    }

    @Test func timeoutFromThePeerEndsThisRing() {
        #expect(Self.admit(Self.inner(type: "voice_call_timeout_v1", reason: "timeout")))
    }

    @Test func aRejectForAnotherCallDoesNotEndThisRing() {
        #expect(!Self.admit(Self.inner(callId: String(repeating: "3", count: 32))))
        #expect(!Self.admit(Self.inner(sessionId: String(repeating: "4", count: 32))))
    }

    @Test func aRejectOnceTheCallIsActiveDoesNotEndIt() {
        #expect(!Self.admit(Self.inner(), active: true))
    }

    @Test func aRejectFromSomeoneElseDoesNotEndThisRing() {
        let other = "0x" + String(repeating: "c", count: 40)
        #expect(!Self.admit(Self.inner(from: other), lineFrom: other))
        #expect(!Self.admit(Self.inner(), lineFrom: other))
    }

    @Test func aRejectNotAddressedToThisAccountDoesNotEndThisRing() {
        #expect(!Self.admit(Self.inner(to: "0x" + String(repeating: "d", count: 40))))
    }

    @Test func aProtocolThreeOrUnknownReasonIsNotAdmitted() {
        #expect(!Self.admit(Self.inner(proto: 3)))
        #expect(!Self.admit(Self.inner(reason: "relay")))
        #expect(!Self.admit(Self.inner(type: "voice_call_timeout_v1", reason: "declined")))
    }

    @Test func otherControlTypesAreLeftToTheExistingHandlers() {
        #expect(!Self.admit(Self.inner(type: "voice_end_v1", reason: nil)))
        #expect(!Self.admit(Self.inner(type: "voice_call_accept_v1", reason: nil)))
    }

    /// Before any decryption: a connected call, or a call this device received, never opens a chat line for a refusal.
    @Test func aConnectedOrIncomingCallNeverInspectsAChatLine() {
        #expect(VoiceV4OutgoingRefusalRule.inspects(isCaller: true, active: false))
        #expect(!VoiceV4OutgoingRefusalRule.inspects(isCaller: true, active: true))
        #expect(!VoiceV4OutgoingRefusalRule.inspects(isCaller: false, active: false))
    }
}
