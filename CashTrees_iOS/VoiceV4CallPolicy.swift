import Foundation
import Security
import ConetChatSDK

/// The bridge hints cannot stand in for a complete signed offer. Check them
/// against the same object the SDK verifies before any CallKit transition.
enum VoiceV4SystemCallOffer {
    static func verifyOutbound(_ payload: [String: Any], localEoa: String, nowMs: Int64,
                               verification: VoiceV4VerificationDependency) -> [String: Any]? {
        guard OfferV4Verifier.integer(payload["dialerProto"]) == 4,
              let prepareId = payload["prepareId"] as? String, !prepareId.isEmpty,
              let dialId = payload["dialId"] as? String, !dialId.isEmpty,
              let offer = payload["offer"] as? [String: Any],
              let peer = payload["peerAddress"] as? String,
              offer["from"] as? String == localEoa,
              offer["to"] as? String == peer,
              payload["callId"] as? String == offer["callId"] as? String,
              payload["sessionId"] as? String == offer["sessionId"] as? String,
              OfferV4Verifier.integer(payload["offerCreatedAt"]) == OfferV4Verifier.integer(offer["createdAt"]),
              verification.verifyOffer(offer, peer, nowMs)
        else { return nil }
        return offer
    }

    static func verifyInbound(_ payload: [String: Any], localEoa: String, nowMs: Int64,
                              verification: VoiceV4VerificationDependency) -> [String: Any]? {
        guard OfferV4Verifier.integer(payload["proto"]) == 4,
              let offer = payload["offer"] as? [String: Any],
              offer["to"] as? String == localEoa,
              payload["to"] as? String == localEoa,
              payload["peerAddress"] as? String == offer["from"] as? String,
              payload["callId"] as? String == offer["callId"] as? String,
              payload["sessionId"] as? String == offer["sessionId"] as? String,
              verification.verifyOffer(offer, localEoa, nowMs)
        else { return nil }
        return offer
    }
}

/// Process-memory caller ledger. A callback cannot supply a replacement offer
/// for the one already accepted from the trusted PWA bridge.
final class VoiceV4OfferLedger {
    private struct Pending {
        let token: UUID
        let eoa: String
        let callId: String
        let sessionId: String
        let generation: String
        let offer: [String: Any]
        let offerBytes: Data
    }
    private let lock = NSLock()
    private let verification: VoiceV4VerificationDependency
    private var pending: Pending?

    init(verification: VoiceV4VerificationDependency) {
        self.verification = verification
    }

    func beginOutbound(_ payload: [String: Any], localEoa: String,
                       generation: String, nowMs: Int64) -> Bool {
        guard OfferV4Verifier.hex32(generation),
              let offer = VoiceV4SystemCallOffer.verifyOutbound(payload, localEoa: localEoa, nowMs: nowMs,
                                                                 verification: verification),
              let bytes = try? JSONSerialization.data(withJSONObject: offer, options: .sortedKeys),
              let callId = offer["callId"] as? String,
              let sessionId = offer["sessionId"] as? String else { return false }
        lock.lock(); defer { lock.unlock() }
        guard pending == nil else { return false }
        pending = Pending(token: UUID(), eoa: localEoa, callId: callId,
                          sessionId: sessionId, generation: generation,
                          offer: offer, offerBytes: bytes)
        return true
    }

    func verifyReceivedAccept(_ payload: [String: Any], nowMs: Int64) -> Bool {
        lock.lock()
        let item = pending
        lock.unlock()
        guard let item,
              payload["eoa"] as? String == item.eoa,
              payload["callId"] as? String == item.callId,
              payload["sessionId"] as? String == item.sessionId,
              payload["generation"] as? String == item.generation,
              let carriedOffer = payload["offer"] as? [String: Any],
              let carriedBytes = try? JSONSerialization.data(withJSONObject: carriedOffer, options: .sortedKeys),
              carriedBytes == item.offerBytes,
              let accept = payload["accept"] as? [String: Any],
              verification.verifyReceivedAccept(item.offer, carriedOffer, accept, item.eoa, item.generation,
                { [weak self] in
                    guard let self else { return nil }
                    self.lock.lock(); defer { self.lock.unlock() }
                    return self.pending?.token == item.token ? self.pending?.generation : nil
                }, nowMs)
        else { return false }
        lock.lock(); defer { lock.unlock() }
        return pending?.token == item.token
    }

    func acceptReceivedAck(_ body: [String: Any], nowMs: Int64) -> [String: Any]? {
        guard let raw = OfferV4Verifier.integer(body["reqId"]), raw > 0,
              raw <= Int64(Int.max), let generation = body["generation"] as? String,
              OfferV4Verifier.hex32(generation) else { return nil }
        let reqId = Int(raw)
        if verifyReceivedAccept(body, nowMs: nowMs) {
            return VoiceV4BridgeAck.generationPhase(reqId: reqId, generation: generation,
                                                    phase: "verified_accept")
        }
        return VoiceV4BridgeAck.generationFailure(reqId: reqId, generation: generation,
                                                  code: "invalid_accept")
    }

    /// Only the two retained caller keys may decrypt this call's protected inner layer.
    /// The SDK selects exactly one by OpenPGP recipient key ID.
    func ownSids(for body: [String: Any], currentEoa: String) -> [String]? {
        lock.lock(); defer { lock.unlock() }
        guard let item = pending,
              item.eoa == currentEoa,
              body["eoa"] as? String == item.eoa,
              body["callId"] as? String == item.callId,
              body["sessionId"] as? String == item.sessionId,
              body["generation"] as? String == item.generation,
              let cv = item.offer["cv"] as? [String: Any],
              let cV = item.offer["cV"] as? [String: Any],
              let cvSid = cv["sid"] as? String,
              let cVSid = cV["sid"] as? String,
              cvSid != cVSid else { return nil }
        return [cvSid, cVSid]
    }

    func end() {
        lock.lock(); defer { lock.unlock() }
        pending = nil
    }
}

/// CONTRACT-V4 §§3,5: the sender always targets the peer's receive channels.
enum VoiceV4CallPolicy {
    enum Role { case caller, callee }

    static func listenChannels(role: Role) -> [String] {
        role == .caller ? ["cv", "cV"] : ["ev", "eV"]
    }

    static func sendChannels(role: Role) -> [String] {
        role == .caller ? ["ev", "eV"] : ["cv", "cV"]
    }

    static func hangupChannel(role: Role) -> String { sendChannels(role: role)[0] }

    static func connectionLost(nowMs: Int64, lastPeerMs: Int64, lastAcceptedUplinkMs: Int64) -> Bool {
        guard nowMs >= lastPeerMs, nowMs >= lastAcceptedUplinkMs else { return false }
        return nowMs - lastPeerMs >= 25_000 && nowMs - lastAcceptedUplinkMs >= 25_000
    }
}

/// An answer intent becomes eligible for UI unlock only after local bind succeeds.
/// The request identity and generation prevent a late ACK from reopening a call.
/// The internal awaiting_unlock state is exposed only as load/input.
/// A Shown receipt records actual operable input, never authorization.
final class VoiceV4UnlockWaits {
    private struct Wait {
        let sessionId: String
        let eoa: String
        let generation: String
        let reqId: Int
        let deadlineMs: Int64
        var unlocked = false
        var shown = false
    }

    private let lock = NSLock()
    private var items: [String: Wait] = [:]

    static func freshGeneration() -> String? {
        var bytes = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return nil }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    func beginAnswer(callId: String, sessionId: String, eoa: String,
                     generation: String, reqId: Int, nowMs: Int64, deadlineMs: Int64,
                     bind: () -> Bool) -> [String: Any]? {
        guard OfferV4Verifier.hex32(callId), OfferV4Verifier.hex32(sessionId),
              OfferV4Verifier.address(eoa), OfferV4Verifier.hex32(generation), nowMs >= 0,
              deadlineMs > nowMs, deadlineMs <= 9_007_199_254_740_991,
              OfferV4Verifier.integer(NSNumber(value: reqId)) != nil else { return nil }
        lock.lock(); defer { lock.unlock() }
        guard items[callId] == nil, bind() else { return nil }
        items[callId] = Wait(sessionId: sessionId, eoa: eoa, generation: generation,
                             reqId: reqId, deadlineMs: deadlineMs)
        return ["callId": callId, "sessionId": sessionId, "eoa": eoa,
                "generation": generation, "remainingMs": deadlineMs - nowMs,
                "phase": "load"]
    }

    func unlockRequest(callId: String, sessionId: String, eoa: String,
                       generation: String, nowMs: Int64) -> [String: Any]? {
        lock.lock(); defer { lock.unlock() }
        guard let item = items[callId], item.sessionId == sessionId,
              item.eoa == eoa, item.generation == generation,
              nowMs < item.deadlineMs else { return nil }
        return ["callId": callId, "sessionId": sessionId, "eoa": eoa,
                "generation": generation,
                "remainingMs": item.deadlineMs - nowMs,
                "phase": item.shown ? "input" : "load"]
    }

    func markShown(callId: String, sessionId: String, eoa: String,
                   generation: String, nowMs: Int64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard var item = items[callId], !item.shown,
              item.sessionId == sessionId, item.eoa == eoa,
              item.generation == generation, nowMs < item.deadlineMs else { return false }
        item.shown = true
        items[callId] = item
        return true
    }

    func acceptUnlockAck(_ ack: [String: Any], callId: String, sessionId: String,
                         eoa: String, generation: String, nowMs: Int64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard var item = items[callId], !item.unlocked,
              item.sessionId == sessionId, item.eoa == eoa,
              item.generation == generation, nowMs < item.deadlineMs,
              ack["type"] as? String == "ack", ack["ok"] as? Bool == true,
              ack["generation"] as? String == generation,
              OfferV4Verifier.integer(ack["reqId"]) == Int64(item.reqId),
              let result = ack["result"] as? [String: Any],
              result["unlocked"] as? Bool == true, result["eoa"] as? String == eoa
        else { return false }
        item.unlocked = true
        items[callId] = item
        return true
    }

    /// Called only for the PWA's restored intent, after a successful unlock ACK.
    /// Authorization and signing remain separate SDK operations after this gate.
    func takeRestoredIntent(callId: String, sessionId: String, eoa: String,
                            generation: String, nowMs: Int64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let item = items[callId], item.unlocked,
              item.sessionId == sessionId, item.eoa == eoa,
              item.generation == generation, nowMs < item.deadlineMs else { return false }
        items.removeValue(forKey: callId)
        return true
    }

    func end(callId: String) {
        lock.lock(); defer { lock.unlock() }
        items.removeValue(forKey: callId)
    }
}

/// The page bridge wraps every V4 command result in the same reqId-bound ACK.
enum VoiceV4BridgeAck {
    static func generationPhase(reqId: Int, generation: String, phase: String) -> [String: Any]? {
        guard OfferV4Verifier.hex32(generation),
              OfferV4Verifier.integer(NSNumber(value: reqId)) != nil,
              phase == "answer_authorized" || phase == "verified_accept" else { return nil }
        return ["type": "ack", "reqId": reqId, "generation": generation,
                "ok": true, "result": ["phase": phase]]
    }

    static func generationFailure(reqId: Int, generation: String, code: String) -> [String: Any]? {
        guard OfferV4Verifier.hex32(generation),
              OfferV4Verifier.integer(NSNumber(value: reqId)) != nil,
              !code.isEmpty else { return nil }
        return ["type": "ack", "reqId": reqId, "generation": generation,
                "ok": false, "error": code]
    }

    static func prepare(reqId: Int, channel: [String: Any]) -> [String: Any] {
        ["type": "ack", "reqId": reqId, "ok": true, "result": ["channel": channel]]
    }

    static func forget(reqId: Int) -> [String: Any] {
        ["type": "ack", "reqId": reqId, "ok": true, "result": [String: Any]()]
    }

    static func failure(reqId: Int, code: String) -> [String: Any] {
        ["type": "ack", "reqId": reqId, "ok": false, "error": code]
    }
}
