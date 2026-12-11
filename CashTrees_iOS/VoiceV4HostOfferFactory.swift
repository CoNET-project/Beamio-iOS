import ConetChatSDK
import Foundation
import Security

/// Builds the entire caller offer with the locked SDK's ephemeral keys,
/// canonical text, account signer, and final verifier. No page key is involved.
final class VoiceV4HostOfferFactory {
    private let lock = NSLock()
    private var epoch = UUID()
    private var busy = false
    private var ownedSids = Set<String>()
    private let ledger: VoiceV4OfferLedger
    private let verification: VoiceV4VerificationDependency

    init(ledger: VoiceV4OfferLedger, verification: VoiceV4VerificationDependency) {
        self.ledger = ledger
        self.verification = verification
    }

    func reset() {
        lock.lock()
        let old = ownedSids
        ownedSids.removeAll()
        epoch = UUID()
        busy = false
        lock.unlock()
        ledger.end()
        for sid in old { VoiceV4SdkAdapter.forget(sid: sid) }
    }

    /// `relays` are the caller's receive relays for cv and cV (PROTOCOL-B6 / pin 77a3b5c).
    /// Each channel carries `relayArmor`; no domain `relay` label.
    func create(to: String, eoa: String, reqId: Int,
                relays: (cv: BeamioVoiceV3.Relay, cV: BeamioVoiceV3.Relay),
                runtimeReady: @escaping () -> Bool,
                reply: @escaping ([String: Any]) -> Void) {
        let cvDomain = relays.cv.domain.uppercased()
        let cVDomain = relays.cV.domain.uppercased()
        guard runtimeReady(), OfferV4Verifier.address(to), OfferV4Verifier.address(eoa),
              eoa != to, Self.currentAccount() == eoa,
              let callId = VoiceV4UnlockWaits.freshGeneration(),
              let sessionId = VoiceV4UnlockWaits.freshGeneration(),
              let cvSid = VoiceV4UnlockWaits.freshGeneration(),
              let cVSid = VoiceV4UnlockWaits.freshGeneration(),
              let generation = VoiceV4UnlockWaits.freshGeneration(),
              Set([callId, sessionId, cvSid, cVSid, generation]).count == 5,
              VoiceV4RelaySDKPin.production.validRelay(cvDomain),
              VoiceV4RelaySDKPin.production.validRelay(cVDomain),
              VoiceV4RelaySDKPin.production.hasPublicKeyBlock(relays.cv.armor),
              VoiceV4RelaySDKPin.production.hasPublicKeyBlock(relays.cV.armor) else {
            reply(VoiceV4BridgeAck.failure(reqId: reqId, code: "not_ready"))
            return
        }
        lock.lock()
        let canStart = !busy && ownedSids.isEmpty
        if canStart { busy = true; ownedSids = [cvSid, cVSid] }
        let operation = epoch
        lock.unlock()
        guard canStart else {
            reply(VoiceV4BridgeAck.failure(reqId: reqId, code: "not_ready"))
            return
        }
        func stillCurrent() -> Bool {
            self.lock.lock(); defer { self.lock.unlock() }
            return self.epoch == operation && Self.currentAccount() == eoa && runtimeReady()
        }
        func fail(_ code: String) {
            self.lock.lock()
            let mayEnd = self.epoch == operation
            let old = mayEnd ? self.ownedSids : []
            if mayEnd { self.ownedSids.removeAll(); self.busy = false }
            self.lock.unlock()
            if mayEnd { self.ledger.end() }
            for sid in old { VoiceV4SdkAdapter.forget(sid: sid) }
            reply(VoiceV4BridgeAck.failure(reqId: reqId, code: code))
        }
        VoiceV4SdkAdapter.prepare(role: "caller", sid: cvSid, needPgp: true) { first in
            guard stillCurrent() else { VoiceV4SdkAdapter.forget(sid: cvSid); fail("not_ready"); return }
            guard case .success(let cv) = first else { fail("keygen_failed"); return }
            VoiceV4SdkAdapter.prepare(role: "caller", sid: cVSid, needPgp: true) { second in
                guard stillCurrent() else { VoiceV4SdkAdapter.forget(sid: cVSid); fail("not_ready"); return }
                guard case .success(let cV) = second else { fail("keygen_failed"); return }
                let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
                let expiresAt = nowMs + 900_000
                var offer: [String: Any] = ["type": "voice_call_offer_v1", "proto": 4,
                    "callId": callId, "sessionId": sessionId, "from": eoa, "to": to,
                    "codec": "opus", "createdAt": nowMs, "expiresAt": expiresAt,
                    "timestamp": nowMs]
                let channels: [(String, BeamioVoiceEphemeral.Channel, String)] = [
                    ("cv", cv, relays.cv.armor), ("cV", cV, relays.cV.armor),
                ]
                func signChannel(_ index: Int) {
                    guard stillCurrent() else { fail("not_ready"); return }
                    if index == channels.count {
                        guard let canonical = BeamioVoiceV4.offerCanonical(offer) else { fail("bad_request"); return }
                        BeamioVoiceV4.signAccountCanonical(canonical, expectedEoa: eoa) { signed in
                            guard stillCurrent() else { fail("not_ready"); return }
                            guard case .success(let signature) = signed else { fail("signing_failed"); return }
                            offer["sig"] = signature
                            let payload: [String: Any] = ["dialerProto": 4,
                                "prepareId": "native-v4-offer", "dialId": "native-v4-offer",
                                "offer": offer, "peerAddress": to,
                                "callId": callId, "sessionId": sessionId,
                                "offerCreatedAt": nowMs]
                            guard self.verification.verifyOffer(offer, to,
                                    Int64(Date().timeIntervalSince1970 * 1000)),
                                  self.ledger.beginOutbound(payload, localEoa: eoa,
                                    generation: generation, nowMs: Int64(Date().timeIntervalSince1970 * 1000)),
                                  stillCurrent() else { fail("invalid_offer"); return }
                            self.lock.lock()
                            if self.epoch == operation { self.busy = false }
                            self.lock.unlock()
                            reply(["type": "ack", "reqId": reqId, "generation": generation,
                                   "ok": true, "result": ["offer": offer]])
                        }
                        return
                    }
                    let (role, channel, armor) = channels[index]
                    var channelBody: [String: Any] = ["sid": channel.sid, "key": channel.key,
                        "wk": channel.wk, "temp": channel.temp,
                        "tempPgpFpr": channel.tempPgpFpr, "relayArmor": armor]
                    if let tempArmor = channel.tempPgpArmor { channelBody["tempPgpArmor"] = tempArmor }
                    channelBody["auth"] = ["from": eoa, "validUntil": expiresAt]
                    guard let canonical = BeamioVoiceV4.authCanonical(callId: callId,
                        sessionId: sessionId, role: role, channel: channelBody) else {
                        fail("bad_request"); return
                    }
                    BeamioVoiceV4.signAccountCanonical(canonical, expectedEoa: eoa) { signed in
                        guard stillCurrent() else { fail("not_ready"); return }
                        guard case .success(let signature) = signed else { fail("signing_failed"); return }
                        channelBody["auth"] = ["from": eoa, "validUntil": expiresAt, "sig": signature]
                        offer[role] = channelBody
                        signChannel(index + 1)
                    }
                }
                signChannel(0)
            }
        }
    }

    private static func currentAccount() -> String? {
        let signer = BeamioConetChatSignBroker.currentSignerEoa().lowercased()
        let pointer = BeamioNativeAccountPointer.get().lowercased()
        return OfferV4Verifier.address(signer) && signer == pointer ? signer : nil
    }
}
