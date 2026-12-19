@testable import ConetChatSDK
import Foundation
import Testing
@testable import CashTrees_iOS

/// Relay and entry selection source on the shell (spec section 8). The chain-verified SDK table is the only source: a
/// web list (`setNativeVoiceRelayNodes`) never selects a relay or an entry, and the legacy cache file is removed. The entry
/// choice excludes both mailboxes and the target relay, by IP, by route key ID and by public-key text.
@Suite(.serialized)
struct VoiceV4RelayNodeSourceTests {
    private static func armor(_ tag: String) -> String {
        "-----BEGIN PGP PUBLIC KEY BLOCK-----\n\(tag)\n-----END PGP PUBLIC KEY BLOCK-----"
    }

    private static func node(ip: String, domain: String, armor tag: String) -> BeamioChatPgpKeychain.SiNode {
        BeamioChatPgpKeychain.SiNode(ip: ip, domain: domain, region: "", armoredPublicKey: armor(tag))
    }

    /// RED before the fix: a list handed over by the web is cached and read back as the selection source.
    @Test @MainActor func aWebListNeverBecomesTheSelectionSource() async {
        await VoiceV4FixtureGuardian.withInstalledAsync {
            BeamioVoiceV3.RelayNodes.noteBridgeRoster([["ip": "198.51.100.20", "domain": "webonly01",
                                                        "armor": Self.armor("WEBONLY")]], refresh: {})
            let chain = Set(BeamioChatPgpKeychain.loadSiNodes().map { $0.domain.uppercased() })
            let selected = Set(BeamioVoiceV3.RelayNodes.all().map { $0.domain.uppercased() })
            #expect(!selected.contains("WEBONLY01"))
            #expect(selected == chain)
        }
    }

    /// RED before the fix: the legacy cache file `beamio-voice-relays.json` is removed on first start.
    @Test func theLegacyRelayCacheFileIsRemoved() throws {
        let dir = try #require(FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first)
        let url = dir.appendingPathComponent("beamio-voice-relays.json")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("[]".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        BeamioVoiceV3.RelayNodes.removeLegacyFile()
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    /// RED before the fix: the entry choice must drop both mailboxes and the target relay (by IP, by route key ID and by
    /// key text), and keep the one candidate that is none of them.
    @Test func entryChoiceExcludesBothMailboxesTheTargetAndTheirKeys() {
        let relay = BeamioVoiceV3.Relay(domain: "targetrelay", ip: "198.51.100.1", armor: Self.armor("TARGET"))
        let ownMailbox = Self.node(ip: "198.51.100.2", domain: "ownmailbox", armor: "OWN")
        let peerMailbox = Self.node(ip: "198.51.100.3", domain: "peermailbox", armor: "PEER")
        let copyOfPeerKey = Self.node(ip: "198.51.100.4", domain: "copyofpeer", armor: "PEER")
        let sameDomainAsOwn = Self.node(ip: "198.51.100.5", domain: "OWNMAILBOX", armor: "X")
        let sameIpAsTarget = Self.node(ip: "198.51.100.1", domain: "elsewhere", armor: "Y")
        let sameDomainAsTarget = Self.node(ip: "198.51.100.6", domain: "TARGETRELAY", armor: "Z")
        let candidate = Self.node(ip: "198.51.100.9", domain: "candidate", armor: "CAND")
        let excluded = VoiceV4RelayTransport.EntryExclusion(
            ips: ["198.51.100.2", "198.51.100.3"],
            domains: ["OWNMAILBOX", "PEERMAILBOX"],
            armors: [Self.armor("PEER")])
        let entries = [ownMailbox, peerMailbox, copyOfPeerKey, sameDomainAsOwn, sameIpAsTarget, sameDomainAsTarget, candidate]
        #expect(VoiceV4RelayTransport.pickEntry(for: relay, entries: entries, excluded: excluded,
                                                choose: { $0.first }) == candidate)
    }
}
