import Foundation
@testable import ConetChatSDK
@testable import CashTrees_iOS

/// Host-side mirror of SDK `VoiceV4R7RelayFixture`: nested `infra-node-table.json` rows feed
/// `tableLoad` so production `relayKeyCheck` / `verifyOffer` qualify; wallet + G2 seams cover EIP-191 pay.
///
/// Process-global seams (`tableLoad`, WalletG2Gate, wallet key store) are exclusive across suites:
/// `beginExclusive`/`endExclusive` serialize Soft verify, Announce/ListenPay installs, and
/// `VoiceHostPointerGate.run` so one suite cannot steal another's guardian mid-case.
enum VoiceV4FixtureGuardian {
    private final class BundleToken {}
    private final class FixtureDefaults: BeamioDefaultsStoring {
        private var values: [String: Any] = [:]
        func object(forKey key: String) -> Any? { values[key] }
        func string(forKey key: String) -> String? { values[key] as? String }
        func dictionary(forKey key: String) -> [String: Any]? { values[key] as? [String: Any] }
        func integer(forKey key: String) -> Int { (values[key] as? NSNumber)?.intValue ?? 0 }
        func double(forKey key: String) -> Double { (values[key] as? NSNumber)?.doubleValue ?? 0 }
        func bool(forKey key: String) -> Bool { (values[key] as? NSNumber)?.boolValue ?? false }
        func set(_ value: Any?, forKey key: String) { values[key] = value }
        func removeObject(forKey key: String) { values.removeValue(forKey: key) }
    }

    /// Recursive so `VoiceHostPointerGate.run` can hold exclusive while body calls `install`.
    private static let exclusive = NSRecursiveLock()
    private static var previousPgpStore: BeamioChatPgpKeyStoring?
    private static var previousWalletStore: BeamioChatWalletKeyStoring?
    private static var previousChainRoster: [BeamioChatPgpKeychain.SiNode]?
    private static var leaveG2: (() -> Void)?
    private static var installed = false

    /// Fixture EOAs from `offer-accept.json` (caller `0x11…` key / callee `0x22…` key).
    /// Must match offer `from` / accept `from` exactly — SignBroker + listenMaterial key off these slots.
    static let callerEoa = "0x19e7e376e7c213b7e7e7e46cc70a5dd086daff2a"
    static let calleeEoa = "0x1563915e194d8cfba1943570603f7606a3115508"

    private static let watcher = makeWatcher()
    private static let verifier = makeVerifier(watcher)
    static let verification = makeDependency(verifier)
    static let host = VoiceV4HostCall(verification: verification)

    static func keyID(for armor: String) -> String? {
        watcher.keyIDHex(armor: armor)?.uppercased()
    }

    private static func makeWatcher() -> BeamioGuardianNodeWatch {
        let nodes = loadNodes()
        return BeamioGuardianNodeWatch(dependencies: .init(
            clock: { Date() }, defaults: FixtureDefaults(), pageSize: 100,
            retryPause: { _ in }, rpcTransport: { _, _, _ in .failed },
            tableLoad: { nodes }, tableStore: { _, _ in true },
            onRosterArrived: {}, onNodesChanged: { _ in }))
    }

    private static func makeVerifier(_ watcher: BeamioGuardianNodeWatch) -> BeamioVoiceV4Verifier {
        BeamioVoiceV4Verifier(watcher: watcher,
            // Fixture signer: the test key of each role, derived to its EOA (the wallet store key of `install`). The production verifier
            // signs through the native broker; the host test target cannot reach the broker's gate (G2) without the private Session.
            sign: { message, expectedEoa in
                let key: [UInt8]
                switch expectedEoa.lowercased() {
                case calleeEoa: key = [UInt8](repeating: 0x22, count: 32)
                case callerEoa: key = [UInt8](repeating: 0x11, count: 32)
                default: return nil
                }
                return BeamioNativeEthSigner.signEip191(privateKey: key, message: message)
            }, admitsAccept: { localEoa, offer in
                BeamioCallerKeyJudge.admitsAccept(localEoa: localEoa, offer: offer)
            })
    }

    private static func makeDependency(_ verifier: BeamioVoiceV4Verifier) -> VoiceV4VerificationDependency {
        VoiceV4VerificationDependency(
            verifyOffer: { verifier.verifyOffer($0, recipient: $1, nowMs: $2) },
            verifyAccept: { verifier.verifyAccept($0, offer: $1, recipient: $2, nowMs: $3) },
            verifyReceivedAccept: { offer, bridged, accept, eoa, generation, current, now in
                verifier.verifyReceivedAccept(originalOffer: offer, bridgedOffer: bridged, accept: accept,
                    localEoa: eoa, generation: generation, currentGeneration: current, nowMs: now)
            },
            buildVerifiedAccept: { offer, ev, eV, eoa, generation, current, created, now in
                verifier.buildVerifiedAccept(offer: offer, ev: ev, eV: eV, callee: eoa,
                    generation: generation, currentGeneration: current, createdAt: created, nowMs: now)
            },
            verifyOfferFailureCode: { verifier.verifyOfferFailureCode($0, recipient: $1, nowMs: $2) })
    }

    static func beginExclusive() {
        exclusive.lock()
    }

    static func endExclusive() {
        exclusive.unlock()
    }

    /// Install for the duration of `body`, holding exclusive so parallel suites cannot restore mid-body.
    @discardableResult
    static func withInstalled<T>(_ body: () throws -> T) rethrows -> T {
        beginExclusive()
        defer {
            restore()
            endExclusive()
        }
        _ = install()
        return try body()
    }

    /// Async variant for Soft Signature / gated host cases.
    @discardableResult
    static func withInstalledAsync<T>(_ body: () async throws -> T) async rethrows -> T {
        beginExclusive()
        defer {
            restore()
            endExclusive()
        }
        _ = install()
        return try await body()
    }

    @discardableResult
    static func install(now: Date = Date()) -> Int {
        _ = now
        exclusive.lock()
        defer { exclusive.unlock() }
        if installed { restoreUnlocked() }
        let nodes = loadNodes()
        if nodes.isEmpty { return 0 }
        previousChainRoster = BeamioChatPgpKeychain.loadSiNodes()
        guard BeamioChatPgpKeychain.storeChainRoster(nodes: nodes, mailboxIp: nil) else {
            previousChainRoster = nil
            return 0
        }
        BeamioVoiceV3.RelayNodes.invalidate()
        previousPgpStore = BeamioChatPgpKeychain.keyStore
        previousWalletStore = BeamioNativeWallet.keyStore

        let pgp = MemoryBeamioChatPgpKeyStore()
        BeamioChatPgpKeychain.keyStore = pgp

        let wallet = ChatLocalMemoryWalletKeyStore()
        _ = wallet.write(eoa: callerEoa, key: Data([UInt8](repeating: 0x11, count: 32)))
        _ = wallet.write(eoa: calleeEoa, key: Data([UInt8](repeating: 0x22, count: 32)))
        BeamioNativeWallet.keyStore = wallet

        leaveG2 = WalletG2Gate.enter(account: calleeEoa)
        installed = true
        return nodes.count
    }

    /// Writes the fixture roster back into the chain node table. The live roster can overwrite the table while a case waits
    /// (the CallKit idle wait is several seconds), so a case re-seats it right before it delivers an offer. Only the node
    /// table is written: the key stores, G2 and the saved previous* values are not touched.
    @discardableResult
    static func reseatFixtureRoster() -> Bool {
        let nodes = loadNodes()
        if nodes.isEmpty { return false }
        return BeamioChatPgpKeychain.storeChainRoster(nodes: nodes, mailboxIp: nil)
    }

    /// Writes a roster that holds no fixture relay, as a live roster arriving would. Its one node carries a non-guardian
    /// OpenPGP key (the offer fixture's `cv.tempPgpArmor`, the same key the pre-connect reject cases use for a failed
    /// relay check), so every fixture relay key is absent from the table.
    @discardableResult
    static func storeForeignRoster() -> Bool {
        guard let armor = foreignRelayArmor() else { return false }
        let node = BeamioChatPgpKeychain.SiNode(ip: "203.0.113.9", domain: "foreign.invalid", region: "",
                                               armoredPublicKey: armor)
        return BeamioChatPgpKeychain.storeChainRoster(nodes: [node], mailboxIp: nil)
    }

    private static func foreignRelayArmor() -> String? {
        guard let url = Bundle(for: BundleToken.self).url(forResource: "offer-accept", withExtension: "json"),
              let root = try? JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any],
              let offer = root["offer"] as? [String: Any],
              let cv = offer["cv"] as? [String: Any],
              let armor = cv["tempPgpArmor"] as? String, !armor.isEmpty else { return nil }
        return armor
    }

    static func restore() {
        exclusive.lock()
        defer { exclusive.unlock() }
        restoreUnlocked()
    }

    /// Re-enter G2 + signer for a fixture role without uninstalling the guardian table.
    @discardableResult
    static func enterRole(_ eoa: String) -> () -> Void {
        exclusive.lock()
        defer { exclusive.unlock() }
        leaveG2?()
        let leave = WalletG2Gate.enter(account: eoa)
        leaveG2 = leave
        return leave
    }

    private static func restoreUnlocked() {
        guard installed else { return }
        leaveG2?()
        leaveG2 = nil
        if let previousChainRoster, !previousChainRoster.isEmpty {
            _ = BeamioChatPgpKeychain.storeChainRoster(nodes: previousChainRoster, mailboxIp: nil)
        }
        BeamioVoiceV3.RelayNodes.invalidate()
        if let previousPgpStore { BeamioChatPgpKeychain.keyStore = previousPgpStore }
        if let previousWalletStore { BeamioNativeWallet.keyStore = previousWalletStore }
        previousPgpStore = nil
        previousWalletStore = nil
        previousChainRoster = nil
        installed = false
    }

    private static func loadNodes() -> [BeamioChatPgpKeychain.SiNode] {
        // Prefer the test bundle (xctest copies Fixtures to the bundle root).
        // `#filePath` host FS walks often return empty under the iOS Simulator sandbox.
        if let url = Bundle(for: BundleToken.self).url(forResource: "infra-node-table", withExtension: "json"),
           let nodes = nodes(from: url), !nodes.isEmpty {
            return nodes
        }
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        for _ in 0..<12 {
            let candidates = [
                dir.appendingPathComponent("Fixtures/voice-v4/vectors/wire/infra-node-table.json"),
                dir.appendingPathComponent("CashTrees_iOSTests/Fixtures/voice-v4/vectors/wire/infra-node-table.json"),
                dir.appendingPathComponent("infra-node-table.json"),
            ]
            for candidate in candidates {
                if let nodes = nodes(from: candidate), !nodes.isEmpty { return nodes }
            }
            let parent = dir.deletingLastPathComponent()
            if parent.path == dir.path { break }
            dir = parent
        }
        return []
    }

    private static func nodes(from url: URL) -> [BeamioChatPgpKeychain.SiNode]? {
        guard let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = root["rows"] as? [[String: Any]] else { return nil }
        return rows.compactMap { entry in
            guard let row = entry["row"] as? [String: Any],
                  let domain = row["PGPKey"] as? String, !domain.isEmpty,
                  let ip = row["ip_addr"] as? String, !ip.isEmpty,
                  let pgpB64 = row["PGP"] as? String,
                  let pgpData = Data(base64Encoded: pgpB64),
                  let armor = String(data: pgpData, encoding: .utf8),
                  armor.contains("BEGIN PGP PUBLIC KEY BLOCK") else { return nil }
            return BeamioChatPgpKeychain.SiNode(ip: ip, domain: domain, region: row["region"] as? String ?? "",
                                               armoredPublicKey: armor)
        }
    }
}
