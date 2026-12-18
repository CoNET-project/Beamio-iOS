import ConetChatSDK
import Foundation

/// One receive direction, bound to a channel in an SDK-verified offer/accept.
/// The SI verifies CVC2 L/MAC and forwards only B; this gate authenticates B
/// with the original local sid/key and atomically admits signed controls.
final class VoiceV4RelayReceive {
    enum Event: Equatable {
        case media(kind: UInt8, sequence: UInt32, captureMs: UInt64, payload: Data)
        case ready(BeamioVoiceV4.ReadyRelays, sequence: UInt32)
        case end(sequence: UInt32)
        /// Unsigned media control (no EIP-191 sig): admitted by the SDK gate in the host, never by the signed gate.
        case unsignedControl(text: String)
    }

    let channel: String
    let sid: String
    private let keyBase64: String
    private let gate: BeamioVoiceV4.FrameSequence

    init?(channel: String, offer: [String: Any], accept: [String: Any],
          localEoa: String, nowMs: Int64, verification: VoiceV4VerificationDependency) {
        guard ["cv", "cV", "ev", "eV"].contains(channel),
              let caller = offer["from"] as? String,
              let callee = offer["to"] as? String,
              let callId = offer["callId"] as? String,
              let sessionId = offer["sessionId"] as? String,
              verification.verifyOffer(offer, callee, nowMs),
              verification.verifyAccept(accept, offer, caller, nowMs),
              localEoa == (channel.hasPrefix("c") ? caller : callee),
              let signedChannel = (channel.hasPrefix("c") ? offer : accept)[channel] as? [String: Any],
              let sid = signedChannel["sid"] as? String,
              let key = signedChannel["key"] as? String,
              sid.count == 32, !key.isEmpty else { return nil }
        self.channel = channel
        self.sid = sid
        self.keyBase64 = key
        self.gate = BeamioVoiceV4.FrameSequence(callId: callId, sessionId: sessionId,
                                                peer: channel.hasPrefix("c") ? callee : caller,
                                                channelSid: sid, direction: "incoming")
    }

    /// Returns the control text when a kind 2 body is a JSON object without a signature, else nil.
    static func unsignedControlText(_ payload: Data) -> String? {
        guard let text = String(data: payload, encoding: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any],
              obj["sig"] == nil else { return nil }
        return text
    }

    func receiveSSE(_ event: [String: Any], nowMs: Int64) -> Event? {
        guard Set(event.keys) == ["t", "d"], event["t"] as? String == "c",
              let encoded = event["d"] as? String,
              let blob = Data(base64Encoded: encoded),
              blob.base64EncodedString() == encoded,
              let decoded = BeamioVoiceV4.decodeRelayBlob(blob: blob, sid: sid,
                  keyBase64: keyBase64, channel: channel) else { return nil }
        if decoded.kind == 2, let text = Self.unsignedControlText(decoded.payload) {
            return .unsignedControl(text: text)
        }
        if decoded.kind == 2 {
            switch gate.admitDecodedControl(decoded, channelSid: sid,
                                            direction: "incoming", nowMs: nowMs) {
            case .ready:
                // The gate adopted this ready only if it carries both relays; a missing value drops the frame.
                guard let relays = gate.readyRelays() else { return nil }
                return .ready(relays, sequence: decoded.sequence)
            case .end: return .end(sequence: decoded.sequence)
            case nil: return nil
            }
        }
        guard gate.admitDecodedMedia(decoded) else { return nil }
        return .media(kind: decoded.kind, sequence: decoded.sequence, captureMs: decoded.captureMs, payload: decoded.payload)
    }
}
