import ConetChatSDK
import Foundation

/// Sends the existing V4 protected ringing control when a verified callee call enters CallKit ringing.
/// All expensive work and transport happen on a user-initiated background queue.
final class VoiceV4RingingSender {
    struct CallerMaterial {
        let localEoa: String
        let callerUserPgp: String
        let callerRoute: String
    }

    struct Dependencies {
        let nowMs: () -> Int64
        let localAccount: () -> String
        let verifyOfferFailureCode: ([String: Any], String, Int64) -> String?
        let prepareCallerMaterial: ([String: Any], @escaping (CallerMaterial?) -> Void) -> Void
        let encryptInner: (String, String, String) -> String?
        let sealChatMessage: (String, String, String, String, Bool) -> String?
        let postSealedChatMessage: (String, String) -> Bool

        static func live(verification: VoiceV4VerificationDependency) -> Dependencies {
            Dependencies(
                nowMs: { Int64(Date().timeIntervalSince1970 * 1000) },
                localAccount: { BeamioNativeAccountPointer.get().lowercased() },
                verifyOfferFailureCode: verification.verifyOfferFailureCode,
                prepareCallerMaterial: { offer, completion in
                    BeamioConetChatModule.voiceV4PreparePreconnectReject(offer: offer, reason: "declined") { prepared in
                        completion(prepared.map {
                            CallerMaterial(localEoa: $0.localEoa, callerUserPgp: $0.callerUserPgp,
                                           callerRoute: $0.callerRoute)
                        })
                    }
                },
                encryptInner: { plaintext, armor, fingerprint in
                    try? BeamioVoiceEphemeral.encryptInner(plaintext: plaintext, peerArmor: armor,
                                                          peerFingerprint: fingerprint).get()
                },
                sealChatMessage: { text, local, peerPgp, route, noPush in
                    BeamioVoiceV3.sealChatMessage(text: text, localEoa: local, peerUserPgp: peerPgp,
                                                  peerRoute: route, noPush: noPush)
                },
                postSealedChatMessage: { armor, route in
                    BeamioVoiceV3.postSealedChatMessage(armor: armor, peerRoute: route)
                })
        }
    }

    private let dependencies: Dependencies
    private let lock = NSLock()
    /// A key remains reserved for ten minutes after a successful send and is released only after failed attempts.
    private var reservedUntil: [String: Int64] = [:]
    private let ttlMs: Int64 = 600_000

    init(verification: VoiceV4VerificationDependency) {
        self.dependencies = .live(verification: verification)
    }

    /// Dependency injection is internal to the iOS target and lets unit tests observe each protected send boundary.
    init(dependencies: Dependencies) {
        self.dependencies = dependencies
    }

    func sendIfNeeded(offer: [String: Any], isStillLive: @escaping () -> Bool) {
        guard let fields = Self.fields(offer: offer, localAccount: dependencies.localAccount(), nowMs: dependencies.nowMs()),
              isStillLive() else { return }
        let id = "\(fields.callId):\(fields.sessionId)"
        guard reserve(id, nowMs: dependencies.nowMs()) else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let now = self.dependencies.nowMs()
            guard self.isEligible(fields, nowMs: now, isStillLive: isStillLive),
                  self.dependencies.verifyOfferFailureCode(offer, fields.localEoa, now) == nil else {
                self.release(id)
                return
            }
            // The SDK reads and checks the caller's pinned key and mailbox route. Its callback is main-queue based;
            // continue on a background queue so encryption, sealing, posting and retry waits never block the main queue.
            self.dependencies.prepareCallerMaterial(offer) { [weak self] material in
                DispatchQueue.global(qos: .userInitiated).async {
                    guard let self, let material,
                          self.isEligible(fields, nowMs: self.dependencies.nowMs(), isStillLive: isStillLive),
                          material.localEoa.lowercased() == fields.localEoa,
                          material.callerUserPgp.isEmpty == false,
                          material.callerRoute.isEmpty == false,
                          let encrypted = self.buildEncryptedInner(offer: offer, fields: fields),
                          let sealed = self.dependencies.sealChatMessage(encrypted, fields.localEoa,
                              material.callerUserPgp, material.callerRoute, true) else {
                        self?.release(id)
                        return
                    }
                    self.postAttempt(1, id: id, offer: offer, fields: fields, material: material,
                                     sealed: sealed, isStillLive: isStillLive)
                }
            }
        }
    }

    private struct Fields {
        let callId: String
        let sessionId: String
        let callerEoa: String
        let localEoa: String
        let createdAt: Int64
        let expiresAt: Int64
        let tempPgpArmor: String
        let tempPgpFingerprint: String
    }

    private static func fields(offer: [String: Any], localAccount rawLocal: String, nowMs: Int64) -> Fields? {
        let local = rawLocal.lowercased()
        guard let callId = offer["callId"] as? String, OfferV4Verifier.hex32(callId),
              let sessionId = offer["sessionId"] as? String, OfferV4Verifier.hex32(sessionId), callId != sessionId,
              let caller = (offer["from"] as? String)?.lowercased(), OfferV4Verifier.address(caller), caller != local,
              let callee = (offer["to"] as? String)?.lowercased(), OfferV4Verifier.address(callee), callee == local,
              let expiresAt = OfferV4Verifier.integer(offer["expiresAt"]), nowMs <= expiresAt,
              let cv = offer["cv"] as? [String: Any],
              let armor = cv["tempPgpArmor"] as? String, !armor.isEmpty,
              let fingerprint = cv["tempPgpFpr"] as? String,
              fingerprint.range(of: "^[0-9a-f]{40}$", options: .regularExpression) != nil
        else { return nil }
        return Fields(callId: callId, sessionId: sessionId, callerEoa: caller, localEoa: local,
                      createdAt: nowMs, expiresAt: expiresAt, tempPgpArmor: armor,
                      tempPgpFingerprint: fingerprint)
    }

    private func isEligible(_ fields: Fields, nowMs: Int64, isStillLive: () -> Bool) -> Bool {
        guard nowMs <= fields.expiresAt else { return false }
        if Thread.isMainThread { return isStillLive() }
        return DispatchQueue.main.sync(execute: isStillLive)
    }

    private func buildEncryptedInner(offer: [String: Any], fields: Fields) -> String? {
        let inner: [String: Any] = [
            "type": "voice_call_ringing_v1",
            "proto": 4,
            "callId": fields.callId,
            "sessionId": fields.sessionId,
            "from": fields.localEoa,
            "to": fields.callerEoa,
            "createdAt": fields.createdAt,
            "expiresAt": fields.expiresAt,
            "timestamp": fields.createdAt,
        ]
        guard OfferV4Verifier.validPreconnectControl(inner, nowMs: dependencies.nowMs()),
              let data = try? JSONSerialization.data(withJSONObject: inner, options: [.sortedKeys]),
              let plaintext = String(data: data, encoding: .utf8) else { return nil }
        return dependencies.encryptInner(plaintext, fields.tempPgpArmor, fields.tempPgpFingerprint)
    }

    private func postAttempt(_ attempt: Int, id: String, offer: [String: Any], fields: Fields,
                             material: CallerMaterial, sealed: String, isStillLive: @escaping () -> Bool) {
        guard isEligible(fields, nowMs: dependencies.nowMs(), isStillLive: isStillLive) else {
            release(id)
            return
        }
        if dependencies.postSealedChatMessage(sealed, material.callerRoute) { return }
        guard attempt < 2 else {
            release(id)
            return
        }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(700)) { [weak self] in
            guard let self else { return }
            self.postAttempt(attempt + 1, id: id, offer: offer, fields: fields, material: material,
                             sealed: sealed, isStillLive: isStillLive)
        }
    }

    private func reserve(_ id: String, nowMs: Int64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        reservedUntil = reservedUntil.filter { $0.value > nowMs }
        guard reservedUntil[id] == nil else { return false }
        reservedUntil[id] = nowMs + ttlMs
        return true
    }

    private func release(_ id: String) {
        lock.lock()
        reservedUntil.removeValue(forKey: id)
        lock.unlock()
    }
}
