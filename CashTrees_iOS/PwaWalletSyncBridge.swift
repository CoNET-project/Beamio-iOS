//
//  PwaWalletSyncBridge.swift
//  CashTrees_iOS
//
//  Shell-side trusted gate for the page's `pwaWalletSync` and `nativeMnemonicPreread` commands
//  (spec 59E revision v3.3, section 11; decision order section 59(1)(d)).
//
//  Owner decision 9 (2026-12-01, "除来源外都取消"): the shell keeps the trusted-origin check and the structure needed to call
//  the SDK. Everything else belongs to the chat SDK behind `PwaWalletSyncEngine`: the mnemonic and cipher format, the address,
//  the passcode shape, the credential-named extra fields, the stale-seq decision, the overwrite and the read-back checks.
//    1. trusted origin (set by the shell from the native frame, never read from the page) -> untrusted_source
//    2. one refusal kept until the project owner answers Q-H7: a pwaWalletSync carrying both a phrase and a cipher -> key_over_bridge_refused
//    3. structure: reqId and seq as integers (Q-H2), a string eoa, a string phrase or a cipher object (Q-H3, Q-H4, Q-H8), a string passcode when
//       one is sent with a cipher (Q-H6) -> bad_request; nothing else is looked at
//  The SDK's ack is passed back to the page unchanged.
//
//  Nothing here logs, stores or echoes a phrase. Failure replies carry no data.
//

import Foundation

/// The SDK seam. The chat SDK implements this once its `pwaWalletSync` / `nativeMnemonicPreread` patch is delivered.
/// Each engine call returns one bare ack envelope `{type: "ack", reqId, ok, result? | error?, reason?}`; the gate wraps it
/// for the page and does not change it.
protocol PwaWalletSyncEngine: AnyObject {
    func pwaWalletSync(reqId: Int, seq: Int, eoa: String, phrase: String, reply: @escaping ([String: Any]) -> Void)
    /// M6 method Y (the unlock-sync spec): the page's v3 passcode envelope and, when present, the six-digit
    /// passcode that opens it. The gate has checked their shapes; the SDK decides everything else.
    func pwaWalletSyncCipher(reqId: Int, seq: Int, eoa: String, cipher: [String: Any], passcode: String?, reply: @escaping ([String: Any]) -> Void)
    func nativeMnemonicPreread(reqId: Int, seq: Int, reply: @escaping ([String: Any]) -> Void)
}

/// Used until the SDK seam is wired. Fails closed: a sync answers `write_failed` / `internal_state` (retryable, nothing
/// written) and a preread answers `unknown` (no mnemonic is returned).
final class PwaWalletSyncNotWiredEngine: PwaWalletSyncEngine {
    func pwaWalletSync(reqId: Int, seq: Int, eoa: String, phrase: String, reply: @escaping ([String: Any]) -> Void) {
        reply(["type": "ack", "reqId": reqId, "ok": false, "error": "write_failed", "reason": "internal_state"])
    }

    func pwaWalletSyncCipher(reqId: Int, seq: Int, eoa: String, cipher: [String: Any], passcode: String?, reply: @escaping ([String: Any]) -> Void) {
        reply(["type": "ack", "reqId": reqId, "ok": false, "error": "write_failed", "reason": "internal_state"])
    }

    func nativeMnemonicPreread(reqId: Int, seq: Int, reply: @escaping ([String: Any]) -> Void) {
        reply(["type": "ack", "reqId": reqId, "ok": true, "result": ["code": "read_error"]])
    }
}

enum PwaWalletSyncBridge {
    static let syncCommand = "pwaWalletSync"
    static let prereadCommand = "nativeMnemonicPreread"

    /// Field names that carry credentials, compared lowercased and as whole names (spec 59(1)(c)). Since owner decision 9 the
    /// pwaWalletSync and preread gate no longer refuses on them. The set is still used by the walletEoaAddress field check
    /// (CashTreesShellRecordWindow), a different command that decision 9 does not name (Q-H10).
    static let forbiddenCredentialFields: Set<String> = [
        "privatekey", "privatekeyhex", "privkey", "mnemonic", "mnemonics", "seed", "seedphrase",
        "recoverycode", "pin", "password", "passphrase", "secret", "secretkey", "keystore",
    ]

    /// True for the two commands this gate owns. Other commands keep their existing path.
    static func handles(_ command: [String: Any]) -> Bool {
        guard let type = command["type"] as? String else { return false }
        return type == syncCommand || type == prereadCommand
    }

    /// A JSON integer within `minimum ... 2^53-1`. Booleans, strings, fractions, negatives below `minimum`, and
    /// anything missing are nil. `reqId` needs at least 1; `seq` has lower bound 0 (errata E3).
    static func strictInteger(_ value: Any?, minimum: Int) -> Int? {
        guard let number = value as? NSNumber else { return nil }
        // JSON true/false arrive as NSNumber too; they are not integers here.
        if CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
        let d = number.doubleValue
        guard d.isFinite, d >= Double(minimum), d == d.rounded(.towardZero), d <= 9_007_199_254_740_991 else { return nil }
        return Int(d)
    }

    /// The command object of a page message. The shell's injected bridge nests it under `command`; a flat body is also
    /// accepted, so the wallet-sync check cannot be bypassed by sending the fields at the top level.
    /// Returns the wallet-sync command found in either shape, nested first, or nil when the message is not one.
    static func walletSyncCommand(in body: [String: Any]) -> [String: Any]? {
        if let nested = body["command"] as? [String: Any], handles(nested) { return nested }
        if handles(body) { return body }
        return nil
    }

    /// `0x` followed by 40 lowercase hex digits (spec: "0x<40 位小写十六进制>").
    static func isLowercaseAddress(_ value: String) -> Bool {
        guard value.count == 42, value.hasPrefix("0x") else { return false }
        return value.dropFirst(2).allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
    }

    /// The one refusal kept by owner decision 9 (2026-12-01), pending the project owner's answer to Q-H7: a pwaWalletSync that carries
    /// both a `phrase` and a `cipher`. The gate forwards one or the other, and which one is the owner's to say. Every other credential,
    /// format, combination and extra-field check is retired: the SDK decides them. Only the exact names are read.
    static func hasForbiddenField(_ command: [String: Any]) -> Bool {
        guard command["type"] as? String == syncCommand else { return false }
        return command["phrase"] != nil && command["cipher"] != nil
    }


    /// The closed set of preread result codes (the interface specification).
    static let prereadCodes: Set<String> = ["ok", "confirmed_missing", "read_error", "not_ready"]
    /// The keys a `code: ok` answer may carry. Only `ok` carries material.
    static let prereadOkKeys: Set<String> = ["code", "mnemonic", "eoa", "cipher"]

    /// Preread restricted return, aligned to `result.code` (interface specification):
    /// - `ok`: only `code`, `mnemonic`, `eoa` and `cipher` pass, unchanged; any other key is dropped.
    /// - `confirmed_missing`, `read_error`, `not_ready`: reduced to `{code}`; a mnemonic, eoa or cipher never leaves with them.
    /// - any other code, or none: `{code: "read_error"}` (the page treats it as unknown and keeps its data).
    /// An ack without a `result` object (an error answer) passes unchanged: it carries no material by construction.
    static func restrictPrereadAnswer(_ ack: [String: Any]) -> [String: Any] {
        guard let result = ack["result"] as? [String: Any] else { return ack }
        let code = result["code"] as? String ?? ""
        var out = ack
        if code == "ok" {
            out["result"] = result.filter { prereadOkKeys.contains($0.key) }
        } else if prereadCodes.contains(code) {
            out["result"] = ["code": code]
        } else {
            out["result"] = ["code": "read_error"]
        }
        return out
    }

    /// The wire form the page reads: the chat module event wrapper around the bare ack (the same wrapper the SDK emits).
    static func wrapForPage(_ ack: [String: Any]) -> [String: Any] {
        ["action": "chatModuleEvent", "event": ack]
    }

    static func failure(reqId: Any, error: String, reason: String? = nil) -> [String: Any] {
        var ack: [String: Any] = ["type": "ack", "reqId": reqId, "ok": false, "error": error]
        if let reason { ack["reason"] = reason }
        return ack
    }
}

/// Decides `trustedOrigin` from the native frame that sent the message. True only for the main frame of the embedded
/// local PWA (`cashtrees-local://localhost`). Sub-frames, remote pages and in-app browser pages are not trusted.
enum PwaWalletSyncTrust {
    static func isTrusted(isMainFrame: Bool, scheme: String, host: String) -> Bool {
        isMainFrame
            && scheme.lowercased() == CashTreesPWAScheme.scheme
            && host.lowercased() == CashTreesPWAScheme.host
    }
}

/// Runs the gate for one page command. Replies are given to `reply` already wrapped for the page.
final class PwaWalletSyncGate {
    private let engine: PwaWalletSyncEngine

    init(engine: PwaWalletSyncEngine) {
        self.engine = engine
    }

    /// `command` must satisfy `PwaWalletSyncBridge.handles`. `trustedOrigin` is decided by the shell, never by the page.
    func handle(command: [String: Any], trustedOrigin: Bool, reply: @escaping ([String: Any]) -> Void) {
        let type = command["type"] as? String ?? ""
        let reqId = PwaWalletSyncBridge.strictInteger(command["reqId"], minimum: 1)
        let reqIdValue: Any = reqId ?? NSNull()

        func answer(_ ack: [String: Any]) {
            reply(PwaWalletSyncBridge.wrapForPage(ack))
        }

        // 1. Trust comes before everything: nothing is read or written for an untrusted source.
        guard trustedOrigin else {
            answer(PwaWalletSyncBridge.failure(reqId: reqIdValue, error: "untrusted_source"))
            return
        }
        // 2. Owner decision 9: one refusal is kept, pending Q-H7 (a phrase and a cipher together).
        if PwaWalletSyncBridge.hasForbiddenField(command) {
            answer(PwaWalletSyncBridge.failure(reqId: reqIdValue, error: "key_over_bridge_refused"))
            return
        }
        // 3. Structure only: the integers the reply and the SDK call need, and the types the SDK call takes. Nothing about values or
        // formats. seq: lower bound 0 (errata E3). Staleness, the phrase, the address and the envelope are the SDK's decisions.
        guard let reqId, let seq = PwaWalletSyncBridge.strictInteger(command["seq"], minimum: 0) else {
            answer(PwaWalletSyncBridge.failure(reqId: reqIdValue, error: "bad_request"))
            return
        }
        switch type {
        case PwaWalletSyncBridge.syncCommand where command["cipher"] != nil:
            // The envelope goes to the SDK as it was sent (owner decisions 1 and 9). The passcode, when sent, must be a string.
            guard let eoa = command["eoa"] as? String, let cipher = command["cipher"] as? [String: Any] else {
                answer(PwaWalletSyncBridge.failure(reqId: reqId, error: "bad_request"))
                return
            }
            var passcode: String?
            if command.keys.contains("passcode") {
                guard let text = command["passcode"] as? String else {
                    answer(PwaWalletSyncBridge.failure(reqId: reqId, error: "bad_request"))
                    return
                }
                passcode = text
            }
            engine.pwaWalletSyncCipher(reqId: reqId, seq: seq, eoa: eoa, cipher: cipher, passcode: passcode) { ack in
                answer(ack)
            }
        case PwaWalletSyncBridge.syncCommand:
            // Plaintext: a string phrase and an eoa string. Any passcode sent with it is not used by the plain call and is not passed on.
            guard let eoa = command["eoa"] as? String, let phrase = command["phrase"] as? String else {
                answer(PwaWalletSyncBridge.failure(reqId: reqId, error: "bad_request"))
                return
            }
            // 4 and 5 (stale_seq, overwrite) are decided by the SDK; its ack is passed on unchanged.
            engine.pwaWalletSync(reqId: reqId, seq: seq, eoa: eoa, phrase: phrase) { ack in
                answer(ack)
            }
        case PwaWalletSyncBridge.prereadCommand:
            engine.nativeMnemonicPreread(reqId: reqId, seq: seq) { ack in
                answer(PwaWalletSyncBridge.restrictPrereadAnswer(ack))
            }
        default:
            answer(PwaWalletSyncBridge.failure(reqId: reqId, error: "bad_request"))
        }
    }
}
