import ConetChatSDK
import CryptoKit
import Foundation
import CoreFoundation

/// Frozen Voice V4 wire shape helpers. The authentication entry points below
/// delegate to ConetChatSDK for the full offer, accept and pay verdict.
enum OfferV4Verifier {
    struct Channel: Equatable {
        let role: String          // cv | cV | ev | eV
        let sid: String
        let key: String
        let wk: String
        let temp: String          // lower-case temp wallet address
        let tempPgpFpr: String    // 40 lower-case hex, or empty
        let tempPgpArmor: String? // nil when absent
        let authFrom: String
        let authValidUntil: Double
        let authSig: String
        /// B6 / pin 77a3b5c: every offer and accept channel carries the sender's receive-relay PGP public armor.
        let relayArmor: String
    }

    /// The only top-level keys v4 accepts. Accept pays are not in the closed set (listen self-signs pay).
    static let topLevelKeys: Set<String> = [
        "type", "proto", "callId", "sessionId", "from", "to", "createdAt", "expiresAt", "timestamp", "codec", "cv", "cV", "sig",
    ]
    static let acceptKeys: Set<String> = ["type", "proto", "callId", "sessionId", "from", "to", "createdAt", "expiresAt", "ev", "eV", "sig"]
    static let payKeys: Set<String> = ["role", "temp", "notAfter", "maxBytes", "maxSeconds", "sig"]
    static let controlKeys: Set<String> = ["type", "proto", "callId", "sessionId", "from", "to", "createdAt", "expiresAt", "timestamp"]
    static let maxSafeInteger: Int64 = 9_007_199_254_740_991

    struct ParsedOffer {
        let callId: String
        let sessionId: String
        let from: String
        let to: String
        let createdAt: Int64
        let expiresAt: Int64
        let channels: [Channel]
        let canonical: String
        let sig: String
    }

    struct Pay {
        let role: String
        let temp: String
        let notAfter: Int64
        let maxBytes: Int64
        let maxSeconds: Int64
        let sig: String
        var canonical: String { ["conet.voice.sse.pay.v3", "temp=\(temp)", "notAfter=\(notAfter)", "maxBytes=\(maxBytes)", "maxSeconds=\(maxSeconds)"].joined(separator: "\n") }
        var digestLine: String { "role:\(role) temp:\(temp) notAfter:\(notAfter) maxBytes:\(maxBytes) maxSeconds:\(maxSeconds) sig:\(sig)" }
    }

    struct ParsedAccept {
        let channels: [Channel]
        let canonical: String
        let sig: String
    }

    /// Wire timestamps / proto after `JSONSerialization` round-trip. Integer encodings (`cislq…`) are accepted.
    /// Exact Doubles (`d`/`f`) are also accepted when the value is a non-negative whole number in the safe
    /// integer range — mailbox / envelope reparse often surfaces `createdAt`/`expiresAt` as Double on device.
    static func integer(_ raw: Any?) -> Int64? {
        guard let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
              let type = String(cString: n.objCType).first else { return nil }
        if "cislqCISLQ".contains(type) {
            let v = n.int64Value
            guard v >= 0, v <= maxSafeInteger else { return nil }
            return v
        }
        if type == "d" || type == "f" {
            let d = n.doubleValue
            guard d.isFinite, d >= 0, d <= Double(maxSafeInteger), d == d.rounded(.towardZero) else { return nil }
            return Int64(d)
        }
        return nil
    }

    static func hex32(_ s: String) -> Bool { s.range(of: "^[0-9a-f]{32}$", options: .regularExpression) != nil }
    static func address(_ s: String) -> Bool { s.range(of: "^0x[0-9a-f]{40}$", options: .regularExpression) != nil }
    static func signature(_ s: String) -> Bool { s.range(of: "^0x[0-9a-fA-F]{130}$", options: .regularExpression) != nil }

    /// The only keys one channel object accepts (offer and accept). `relayArmor` is required on every channel.
    static let channelKeys: Set<String> = ["sid", "key", "wk", "temp", "tempPgpFpr", "tempPgpArmor", "auth", "relayArmor"]

    /// v113 §130: key and wk are standard base64 (RFC 4648 alphabet with padding), non-empty, and decode.
    static func isStandardBase64(_ s: String) -> Bool {
        guard !s.isEmpty, s.hasSuffix("="), s.range(of: "^[0-9a-fA-F]+$", options: .regularExpression) == nil,
              s.range(of: "^[A-Za-z0-9+/]+={0,2}$", options: .regularExpression) != nil,
              s.count % 4 == 0 else { return false }
        guard let decoded = Data(base64Encoded: s) else { return false }
        return decoded.base64EncodedString() == s
    }

    static func sha256Hex(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// §108.3 / pin 77a3b5c: one line per channel; every channel covers `relayArmorSha256`.
    static func chansDigest(_ chans: [Channel]) -> String {
        let lines = chans.map { c in
            "role:\(c.role) sid:\(c.sid) key:\(c.key) wk:\(c.wk) temp:\(c.temp) tempPgpFpr:\(c.tempPgpFpr) armorSha256:\(c.tempPgpArmor.map { sha256Hex($0) } ?? "") relayArmorSha256:\(sha256Hex(c.relayArmor))"
        }
        return sha256Hex(lines.joined(separator: "\n"))
    }

    /// §108.4 offer canonical (UTF-8, \n separated, from/to lower-case).
    static func offerCanonical(
        callId: String, sessionId: String, from: String, to: String,
        createdAt: Double, expiresAt: Double, codec: String, chansDigest: String
    ) -> String {
        [
            "CoNET voice_call_offer_v4",
            "callId:\(callId)",
            "sessionId:\(sessionId)",
            "from:\(from.lowercased())",
            "to:\(to.lowercased())",
            "createdAt:\(Int64(createdAt))",
            "expiresAt:\(Int64(expiresAt))",
            "timestamp:\(Int64(createdAt))",
            "codec:\(codec)",
            "chansDigest:\(chansDigest)",
        ].joined(separator: "\n")
    }

    /// §96.1 voice_pgp_auth_v1 canonical for one channel (tempPgpFpr empty when there is no user PGP).
    static func authCanonical(callId: String, sessionId: String, channel: Channel) -> String {
        [
            "CoNET voice_pgp_auth_v1",
            "callId:\(callId)",
            "sessionId:\(sessionId)",
            "channel:\(channel.role)",
            "temp:\(channel.temp.lowercased())",
            "tempPgpFpr:\(channel.tempPgpFpr.lowercased())",
            "from:\(channel.authFrom.lowercased())",
            "validUntil:\(Int64(channel.authValidUntil))",
        ].joined(separator: "\n")
    }

    /// Folds the per-channel auth results into one verdict. Thread-safe; returns the verdict exactly once, on the last result.
    final class AuthGate {
        private let lock = NSLock()
        private var pending: Int
        private var allOk = true
        private var fired = false

        init(count: Int) { pending = count }

        func record(ok: Bool) -> Bool? {
            lock.lock()
            defer { lock.unlock() }
            if !ok { allOk = false }
            pending -= 1
            guard pending == 0, !fired else { return nil }
            fired = true
            return allOk
        }
    }

    /// Parses one channel object (offer cv/cV or accept ev/eV). Nil when a required field is missing or malformed.
    /// v111 §128: auth carries exactly {from, validUntil, sig}; any other key is refused. tempPgpFpr is read only from
    /// the channel's top level and must be empty or strict lower-case 40-hex.
    /// Every channel must carry a non-empty public-key block; full armor and infrastructure checks are SDK-owned.
    static func channel(role: String, _ obj: Any?) -> Channel? {
        guard let d = obj as? [String: Any], Set(d.keys).isSubset(of: channelKeys),
              let sid = d["sid"] as? String, hex32(sid),
              let key = d["key"] as? String, let wk = d["wk"] as? String,
              isStandardBase64(key), isStandardBase64(wk),
              let temp = d["temp"] as? String, address(temp), let fpr = d["tempPgpFpr"] as? String,
              fpr.isEmpty || fpr.range(of: "^[0-9a-f]{40}$", options: .regularExpression) != nil,
              let auth = d["auth"] as? [String: Any],
              Set(auth.keys) == ["from", "validUntil", "sig"],
              let from = auth["from"] as? String, address(from),
              let sig = auth["sig"] as? String, signature(sig),
              let validUntil = integer(auth["validUntil"]),
              d["tempPgpArmor"] == nil || d["tempPgpArmor"] is String,
              let relayArmor = d["relayArmor"] as? String,
              VoiceV4RelayKeyIds.hasPublicKeyBlock(relayArmor)
        else { return nil }
        let armor = d["tempPgpArmor"] as? String
        guard (armor == nil && fpr.isEmpty) ||
              (armor != nil && !fpr.isEmpty && BeamioPGPBackup.keyIdentity(armor: armor!)?.fingerprint.lowercased() == fpr)
        else { return nil }
        return Channel(
            role: role, sid: sid, key: key, wk: wk, temp: temp, tempPgpFpr: fpr,
            tempPgpArmor: armor, authFrom: from,
            authValidUntil: Double(validUntil), authSig: sig, relayArmor: relayArmor
        )
    }

    static func parseOffer(_ d: [String: Any], localEoa: String, nowMs: Int64) -> ParsedOffer? {
        guard let byteCount = (try? JSONSerialization.data(withJSONObject: d))?.count, byteCount <= 16_384,
              Set(d.keys) == topLevelKeys, d["type"] as? String == "voice_call_offer_v1", integer(d["proto"]) == 4,
              let callId = d["callId"] as? String, hex32(callId),
              let sessionId = d["sessionId"] as? String, hex32(sessionId), callId != sessionId,
              let from = d["from"] as? String, address(from),
              let to = d["to"] as? String, address(to), to == localEoa,
              let createdAt = integer(d["createdAt"]), let expiresAt = integer(d["expiresAt"]),
              integer(d["timestamp"]) == createdAt, createdAt <= nowMs + 300_000,
              nowMs <= expiresAt, createdAt <= expiresAt,
              let codec = d["codec"] as? String, !codec.isEmpty,
              let cv = channel(role: "cv", d["cv"]), let cV = channel(role: "cV", d["cV"]),
              Set([cv.sid, cV.sid, callId, sessionId]).count == 4,
              let sig = d["sig"] as? String, signature(sig)
        else { return nil }
        let canonical = offerCanonical(callId: callId, sessionId: sessionId, from: from, to: to,
            createdAt: Double(createdAt), expiresAt: Double(expiresAt), codec: codec, chansDigest: chansDigest([cv, cV]))
        return ParsedOffer(callId: callId, sessionId: sessionId, from: from, to: to,
            createdAt: createdAt, expiresAt: expiresAt, channels: [cv, cV], canonical: canonical, sig: sig)
    }

    static func pay(role: String, _ raw: Any?, temp: String, nowMs: Int64) -> Pay? {
        guard let d = raw as? [String: Any], Set(d.keys) == payKeys,
              d["role"] as? String == role, d["temp"] as? String == temp,
              let notAfter = integer(d["notAfter"]), notAfter >= nowMs / 1000, notAfter < 100_000_000_000,
              let maxBytes = integer(d["maxBytes"]), let maxSeconds = integer(d["maxSeconds"]),
              let sig = d["sig"] as? String, signature(sig) else { return nil }
        return Pay(role: role, temp: temp, notAfter: notAfter, maxBytes: maxBytes, maxSeconds: maxSeconds, sig: sig)
    }

    static func parseAccept(_ d: [String: Any], offer: [String: Any], localEoa: String, nowMs: Int64) -> ParsedAccept? {
        guard let byteCount = (try? JSONSerialization.data(withJSONObject: d))?.count, byteCount <= 16_384,
              Set(d.keys) == acceptKeys, d["type"] as? String == "voice_call_accept_v1", integer(d["proto"]) == 4,
              let callId = d["callId"] as? String, hex32(callId), callId == offer["callId"] as? String,
              let sessionId = d["sessionId"] as? String, hex32(sessionId), sessionId == offer["sessionId"] as? String,
              let from = d["from"] as? String, address(from), from == offer["to"] as? String,
              let to = d["to"] as? String, address(to), to == localEoa, to == offer["from"] as? String,
              let createdAt = integer(d["createdAt"]), createdAt <= nowMs + 300_000,
              let expiresAt = integer(d["expiresAt"]), expiresAt == integer(offer["expiresAt"]), nowMs <= expiresAt,
              let cv = channel(role: "cv", offer["cv"]), let cV = channel(role: "cV", offer["cV"]),
              let ev = channel(role: "ev", d["ev"]), let eV = channel(role: "eV", d["eV"]),
              Set([callId, sessionId, cv.sid, cV.sid, ev.sid, eV.sid]).count == 6,
              let sig = d["sig"] as? String, signature(sig), let offerSig = offer["sig"] as? String, signature(offerSig)
        else { return nil }
        let chans = [cv, cV, ev, eV]
        // Accept carries no pay keys; listen self-signs pay (pin 77a3b5c / item3).
        let canonical = ["CoNET voice_call_accept_v4", "callId:\(callId)", "sessionId:\(sessionId)", "from:\(from)", "to:\(to)",
            "offerSigSha256:\(sha256Hex(offerSig))", "chansDigest:\(chansDigest([ev, eV]))",
            "createdAt:\(createdAt)", "expiresAt:\(expiresAt)"].joined(separator: "\n")
        return ParsedAccept(channels: chans, canonical: canonical, sig: sig)
    }

    static func validPreconnectControl(_ d: [String: Any], nowMs: Int64) -> Bool {
        guard let byteCount = (try? JSONSerialization.data(withJSONObject: d))?.count, byteCount <= 16_384,
              let type = d["type"] as? String,
              ["voice_call_ringing_v1", "voice_call_reject_v1", "voice_call_timeout_v1", "voice_end_v1"].contains(type),
              Set(d.keys) == (type == "voice_call_reject_v1" || type == "voice_call_timeout_v1" ? controlKeys.union(["reason"]) : controlKeys),
              integer(d["proto"]) == 4,
              let callId = d["callId"] as? String, hex32(callId),
              let sessionId = d["sessionId"] as? String, hex32(sessionId),
              let from = d["from"] as? String, address(from),
              let to = d["to"] as? String, address(to),
              let createdAt = integer(d["createdAt"]), createdAt <= nowMs + 300_000,
              let expiresAt = integer(d["expiresAt"]), nowMs <= expiresAt,
              let timestamp = integer(d["timestamp"]), timestamp >= createdAt, timestamp <= nowMs + 300_000
        else { return false }
        if type == "voice_call_reject_v1" { return ["declined", "busy"].contains(d["reason"] as? String ?? "") }
        if type == "voice_call_timeout_v1" { return d["reason"] as? String == "timeout" }
        return true
    }

    /// Verify the original offer, accept, channel authorizations and four pay proofs in the SDK.
    static func verifyAccept(
        _ accept: [String: Any], offer: [String: Any], localEoa: String, nowMs: Int64,
        verification: VoiceV4VerificationDependency,
        completion: @escaping (Bool) -> Void
    ) {
        completion(verification.verifyAccept(accept, offer, localEoa.lowercased(), nowMs))
    }

    /// Authenticate the complete offer in the SDK before any call side effect.
    static func verify(
        offer d: [String: Any], localEoa: String, nowMs: Double,
        verification: VoiceV4VerificationDependency,
        completion: @escaping (Bool) -> Void
    ) {
        guard nowMs.isFinite, nowMs >= 0, nowMs <= Double(maxSafeInteger),
              nowMs.rounded(.towardZero) == nowMs else { completion(false); return }
        completion(verification.verifyOffer(d, localEoa.lowercased(), Int64(nowMs)))
    }
}
