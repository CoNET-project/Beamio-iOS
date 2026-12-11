import ConetChatSDK
import Foundation

/// Builds one callee accept only after the host has independently verified the
/// original offer, the OS answer intent, UI unlock and SDK authorization.
/// No callback or channel is started here; the caller owns those transitions.
final class VoiceV4HostAnswerFactory {
    private let verification: VoiceV4VerificationDependency
    private let lock = NSLock()
    private var epoch = UUID()
    private var ownedSids = Set<String>()
    private var retained: [String: Any]?

    init(verification: VoiceV4VerificationDependency) {
        self.verification = verification
    }

    func reset() {
        lock.lock()
        let old = ownedSids
        epoch = UUID()
        ownedSids.removeAll()
        retained = nil
        lock.unlock()
        for sid in old { VoiceV4SdkAdapter.forget(sid: sid) }
    }

    /// `relays` are the callee's receive relays for ev and eV (PROTOCOL-B6 §1 / pin 77a3b5c).
    /// Each channel carries `relayArmor` (own receive-relay PGP public armor); no domain `relay` label.
    func create(offer: [String: Any], eoa: String, generation: String,
                relays: (ev: BeamioVoiceV3.Relay, eV: BeamioVoiceV3.Relay),
                currentlyAuthorized: @escaping () -> Bool,
                completion: @escaping (Result<[String: Any], VoiceV4SdkAdapter.Failure>) -> Void) {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let evDomain = relays.ev.domain.uppercased()
        let eVDomain = relays.eV.domain.uppercased()
        guard OfferV4Verifier.hex32(generation),
              verification.verifyOffer(offer, eoa, now),
              currentlyAuthorized(),
              let evSid = VoiceV4UnlockWaits.freshGeneration(),
              let eVSid = VoiceV4UnlockWaits.freshGeneration(),
              evSid != eVSid,
              let callId = offer["callId"] as? String,
              let sessionId = offer["sessionId"] as? String,
              ![callId, sessionId, (offer["cv"] as? [String: Any])?["sid"] as? String ?? "",
                (offer["cV"] as? [String: Any])?["sid"] as? String ?? ""].contains(evSid),
              ![callId, sessionId, (offer["cv"] as? [String: Any])?["sid"] as? String ?? "",
                (offer["cV"] as? [String: Any])?["sid"] as? String ?? ""].contains(eVSid),
              // Refuse a malformed relay before any PGP key is generated (no sid is created on this path).
              VoiceV4RelaySDKPin.production.validRelay(evDomain),
              VoiceV4RelaySDKPin.production.validRelay(eVDomain),
              VoiceV4RelaySDKPin.production.hasPublicKeyBlock(relays.ev.armor),
              VoiceV4RelaySDKPin.production.hasPublicKeyBlock(relays.eV.armor)
        else { completion(.failure(.badRequest)); return }
        lock.lock()
        let canStart = ownedSids.isEmpty && retained == nil
        if canStart { ownedSids = [evSid, eVSid] }
        let operation = epoch
        lock.unlock()
        guard canStart else { completion(.failure(.notReady)); return }
        func stillCurrent() -> Bool {
            self.lock.lock(); defer { self.lock.unlock() }
            return self.epoch == operation && currentlyAuthorized()
        }
        func fail(_ failure: VoiceV4SdkAdapter.Failure) {
            self.lock.lock()
            let old = self.epoch == operation ? self.ownedSids : []
            if self.epoch == operation { self.ownedSids.removeAll(); self.retained = nil }
            self.lock.unlock()
            for sid in old { VoiceV4SdkAdapter.forget(sid: sid) }
            completion(.failure(failure))
        }
        VoiceV4SdkAdapter.prepare(role: "callee", sid: evSid, needPgp: true) { first in
            guard stillCurrent() else { VoiceV4SdkAdapter.forget(sid: evSid); fail(.notReady); return }
            guard case .success(let ev) = first else { fail(.keygenFailed); return }
            VoiceV4SdkAdapter.prepare(role: "callee", sid: eVSid, needPgp: true) { second in
                guard stillCurrent() else { VoiceV4SdkAdapter.forget(sid: eVSid); fail(.notReady); return }
                guard case .success(let eV) = second else { fail(.keygenFailed); return }
                func publicBody(_ ch: BeamioVoiceEphemeral.Channel, armor: String) -> [String: Any]? {
                    guard let tempArmor = ch.tempPgpArmor else { return nil }
                    // SDK buildVerifiedAccept unsigned set + relayArmor; builder adds auth. No domain relay.
                    return ["sid": ch.sid, "key": ch.key, "wk": ch.wk,
                            "temp": ch.temp, "tempPgpFpr": ch.tempPgpFpr,
                            "tempPgpArmor": tempArmor, "relayArmor": armor]
                }
                guard let evBody = publicBody(ev, armor: relays.ev.armor),
                      let eVBody = publicBody(eV, armor: relays.eV.armor) else {
                    fail(.keygenFailed); return
                }
                DispatchQueue.global(qos: .userInitiated).async {
                    guard stillCurrent() else { fail(.notReady); return }
                    let created = Int64(Date().timeIntervalSince1970 * 1000)
                    let result = self.verification.buildVerifiedAccept(offer, evBody,
                        eVBody, eoa, generation,
                        { stillCurrent() ? generation : nil }, created, created)
                    guard stillCurrent() else { fail(.notReady); return }
                    switch result {
                    case .success(let accept):
                        self.lock.lock()
                        let valid = self.epoch == operation
                        if valid { self.retained = accept }
                        self.lock.unlock()
                        if valid { completion(.success(accept)) }
                        else { fail(.notReady) }
                    case .failure(.staleGeneration): fail(.notReady)
                    case .failure(.signingFailed): fail(.notReady)
                    case .failure(.relay): fail(.badRequest)
                    case .failure: fail(.badRequest)
                    }
                }
            }
        }
    }

    func currentAccept() -> [String: Any]? {
        lock.lock(); defer { lock.unlock() }
        return retained
    }
}
