import ConetChatSDK
import Foundation

/// Accepts a post-connect hang-up only after account signature, call binding,
/// direction, freshness and per-channel sequence all pass. The caller owns the
/// immediate CallKit/media/Forget teardown; a duplicate never invokes it twice.
final class VoiceV4ControlGate {
    // CONTRACT-V4 §8: inclusive 60 s past and 5 s future.
    static let pastToleranceMs: Int64 = 60_000
    static let futureToleranceMs: Int64 = 5_000

    static func isFresh(at: Int64, nowMs: Int64) -> Bool {
        at >= nowMs - pastToleranceMs && at <= nowMs + futureToleranceMs
    }

    private let lock = NSLock()
    private var acceptedSeq: [String: Int64] = [:]
    private var ended = false

    static func canonical(type: String, callId: String, sessionId: String, from: String, at: Int64, seq: Int64) -> String {
        ["CoNET voice_frame_v2", "type:\(type)", "callId:\(callId)", "sessionId:\(sessionId)",
         "from:\(from)", "at:\(at)", "seq:\(seq)"].joined(separator: "\n")
    }

    func receiveEnd(_ frame: [String: Any], channelSid: String, callId: String,
                    sessionId: String, expectedReceiveSid: String, peerEoa: String, nowMs: Int64,
                    completion: @escaping (Bool) -> Void) {
        guard Set(frame.keys) == ["type", "callId", "sessionId", "from", "at", "seq", "sig"],
              frame["type"] as? String == "voice_end_v1",
              frame["callId"] as? String == callId, OfferV4Verifier.hex32(callId),
              frame["sessionId"] as? String == sessionId, OfferV4Verifier.hex32(sessionId),
              frame["from"] as? String == peerEoa, OfferV4Verifier.address(peerEoa),
              OfferV4Verifier.hex32(channelSid), channelSid == expectedReceiveSid,
              let at = OfferV4Verifier.integer(frame["at"]),
              Self.isFresh(at: at, nowMs: nowMs),
              let seq = OfferV4Verifier.integer(frame["seq"]), seq >= 1,
              let sig = frame["sig"] as? String, OfferV4Verifier.signature(sig)
        else { completion(false); return }
        let canonical = Self.canonical(type: "voice_end_v1", callId: callId, sessionId: sessionId,
                                       from: peerEoa, at: at, seq: seq)
        BeamioOpenPgpHost.shared.verifyMessage(text: canonical, signature: sig) { result in
            guard case .success(let recovered) = result, recovered.lowercased() == peerEoa else {
                completion(false); return
            }
            self.lock.lock()
            let accepted = !self.ended && seq > (self.acceptedSeq[channelSid] ?? 0)
            if accepted {
                self.acceptedSeq[channelSid] = seq
                self.ended = true
            }
            self.lock.unlock()
            completion(accepted)
        }
    }
}
