import ConetChatSDK
import Foundation

/// Owns only the page-requested V4 keys for the current document and account.
/// The SDK remains the sole holder of each temporary private key.
final class VoiceV4EphemeralBridge {
    private let lock = NSLock()
    private var account: String?
    private var epoch = UUID()
    private var sids = Set<String>()

    func reset() {
        lock.lock()
        let old = sids
        sids.removeAll()
        account = nil
        epoch = UUID()
        lock.unlock()
        for sid in old { VoiceV4SdkAdapter.forget(sid: sid) }
    }

    func prepare(_ body: [String: Any], reply: @escaping ([String: Any]) -> Void) {
        guard let reqId = Self.requestId(body),
              let sid = body["sid"] as? String, OfferV4Verifier.hex32(sid),
              let role = body["role"] as? String, role == "caller" || role == "callee",
              let needPgp = body["needPgp"] as? Bool,
              let current = Self.currentAccount() else {
            if let reqId = Self.requestId(body) { reply(VoiceV4BridgeAck.failure(reqId: reqId, code: "bad_request")) }
            return
        }
        lock.lock()
        if account != nil && account != current {
            let old = sids
            sids.removeAll()
            epoch = UUID()
            lock.unlock()
            for owned in old { VoiceV4SdkAdapter.forget(sid: owned) }
            lock.lock()
        }
        account = current
        let operationEpoch = epoch
        let duplicate = sids.contains(sid)
        lock.unlock()
        guard !duplicate else { reply(VoiceV4BridgeAck.failure(reqId: reqId, code: "bad_request")); return }
        VoiceV4SdkAdapter.prepare(role: role, sid: sid, needPgp: needPgp) { [weak self] result in
            guard let self else { VoiceV4SdkAdapter.forget(sid: sid); return }
            switch result {
            case .failure(let error): reply(VoiceV4BridgeAck.failure(reqId: reqId, code: error.rawValue))
            case .success(let channel):
                self.lock.lock()
                let valid = self.epoch == operationEpoch && self.account == current &&
                    Self.currentAccount() == current && !self.sids.contains(sid)
                if valid { self.sids.insert(sid) }
                self.lock.unlock()
                guard valid else {
                    VoiceV4SdkAdapter.forget(sid: sid)
                    reply(VoiceV4BridgeAck.failure(reqId: reqId, code: "not_ready"))
                    return
                }
                var publicChannel: [String: Any] = ["sid": channel.sid, "key": channel.key,
                    "wk": channel.wk, "temp": channel.temp, "tempPgpFpr": channel.tempPgpFpr]
                if let armor = channel.tempPgpArmor { publicChannel["tempPgpArmor"] = armor }
                reply(VoiceV4BridgeAck.prepare(reqId: reqId, channel: publicChannel))
            }
        }
    }

    func forget(_ body: [String: Any]) -> [String: Any]? {
        guard let reqId = Self.requestId(body),
              let sid = body["sid"] as? String, OfferV4Verifier.hex32(sid) else { return nil }
        lock.lock()
        let owned = sids.remove(sid) != nil
        lock.unlock()
        if owned { VoiceV4SdkAdapter.forget(sid: sid) }
        return VoiceV4BridgeAck.forget(reqId: reqId)
    }

    static func requestId(_ body: [String: Any]) -> Int? {
        guard let raw = OfferV4Verifier.integer(body["reqId"]), raw > 0, raw <= Int64(Int.max) else { return nil }
        return Int(raw)
    }

    private static func currentAccount() -> String? {
        let signer = BeamioConetChatSignBroker.currentSignerEoa().lowercased()
        let pointer = BeamioNativeAccountPointer.get().lowercased()
        return OfferV4Verifier.address(signer) && signer == pointer ? signer : nil
    }
}
