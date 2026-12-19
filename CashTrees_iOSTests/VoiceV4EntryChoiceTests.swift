@testable import ConetChatSDK
import Foundation
import Testing
@testable import CashTrees_iOS

/// Entry choice for control requests, media candidates from the warm pool, and the peer mailbox read on media paths.
/// Control entries are probed (warm pool first), never picked at random. A media frame reads only warm entries and never
/// touches the network.
@Suite(.serialized)
struct VoiceV4EntryChoiceTests {
    private final class Counter {
        var count = 0
    }

    private static func armor(_ tag: String) -> String {
        "-----BEGIN PGP PUBLIC KEY BLOCK-----\n\(tag)\n-----END PGP PUBLIC KEY BLOCK-----"
    }

    private static func node(ip: String, domain: String, armor tag: String) -> BeamioChatPgpKeychain.SiNode {
        BeamioChatPgpKeychain.SiNode(ip: ip, domain: domain, region: "", armoredPublicKey: armor(tag))
    }

    /// RED before the fix: with nothing reachable the choice is nil. The old code picked a random, unprobed node.
    @Test func controlEntryIsNeverRandomWhenNothingIsProbed() {
        let relay = BeamioVoiceV3.Relay(domain: "targetrelay", ip: "198.51.100.1", armor: Self.armor("TARGET"))
        let entries = [Self.node(ip: "198.51.100.9", domain: "candidate", armor: "CAND")]
        let chosen = VoiceV4RelayTransport.pickEntry(for: relay, entries: entries,
                                                     excluded: VoiceV4RelayTransport.EntryExclusion(),
                                                     choose: { _ in nil })
        #expect(chosen == nil)
    }

    /// RED before the fix: the chooser is the only place a node is picked, and it sees only the eligible candidates
    /// (target and both mailboxes removed, by IP and by domain).
    @Test func controlEntryChooserSeesOnlyEligibleNodes() {
        let relay = BeamioVoiceV3.Relay(domain: "targetrelay", ip: "198.51.100.1", armor: Self.armor("TARGET"))
        let entries = [
            Self.node(ip: "198.51.100.2", domain: "ownmailbox", armor: "OWN"),
            Self.node(ip: "198.51.100.1", domain: "elsewhere", armor: "T2"),
            Self.node(ip: "198.51.100.9", domain: "candidate", armor: "CAND"),
        ]
        let excluded = VoiceV4RelayTransport.EntryExclusion(ips: ["198.51.100.2"], domains: [], armors: [])
        var offered: [String] = []
        _ = VoiceV4RelayTransport.pickEntry(for: relay, entries: entries, excluded: excluded, choose: { nodes in
            offered = nodes.map(\.domain)
            return nodes.first
        })
        #expect(offered == ["candidate"])
    }

    /// RED before the fix: a media frame takes candidates only from the warm pool; a cold relay is never offered.
    @Test func mediaCandidatesAreWarmOnly() {
        let warm = BeamioVoiceV3.Relay(domain: "warmrelay", ip: "198.51.100.11", armor: Self.armor("W"))
        let cold = BeamioVoiceV3.Relay(domain: "coldrelay", ip: "198.51.100.12", armor: Self.armor("C"))
        #expect(VoiceV4RelayTransport.warmRelays([warm, cold], warm: ["198.51.100.11"]).map(\.domain) == ["warmrelay"])
        #expect(VoiceV4RelayTransport.warmRelays([warm, cold], warm: []).isEmpty)
    }

    /// RED before the fix: the media post looks up its entry only among warm entries.
    @Test func mediaPostLookupAcceptsOnlyWarmEntries() {
        let target = BeamioVoiceV3.Relay(domain: "warmrelay", ip: "198.51.100.11", armor: Self.armor("W"))
        let entry = Self.node(ip: "198.51.100.11", domain: "warmrelay", armor: "W")
        #expect(VoiceV4RelayTransport.warmEntry(matching: target, in: [entry], warm: []) == nil)
        #expect(VoiceV4RelayTransport.warmEntry(matching: target, in: [entry], warm: ["198.51.100.11"]) == entry)
    }

    /// RED before the fix: a media-path read of the peer mailbox does not fetch it. Only `resolve()` on a control path does.
    @Test func mediaReadOfThePeerMailboxNeverFetches() {
        let fetches = Counter()
        let cache = VoiceV4PeerMailboxRouteCache(peerEoa: "0x1111111111111111111111111111111111111111") { _ in
            fetches.count += 1
            return nil
        }
        #expect(cache.cachedPeer() == nil)
        #expect(fetches.count == 0)
    }

    /// The resolved peer is kept for the rest of the call: a second `resolve()` makes no second fetch.
    @Test func resolveFetchesOncePerCall() {
        let fetches = Counter()
        let keys = BeamioAddressPgp.Keys(userPgpKeyID: "U", userPublicKeyArmored: "", routePgpKeyID: "ROUTE1",
                                         routePublicKeyArmored: "", routeOnline: true)
        let cache = VoiceV4PeerMailboxRouteCache(peerEoa: "0x1111111111111111111111111111111111111111") { _ in
            fetches.count += 1
            return keys
        }
        #expect(cache.resolve()?.routePgpKeyID == "ROUTE1")
        #expect(cache.resolve()?.routePgpKeyID == "ROUTE1")
        #expect(fetches.count == 1)
        #expect(cache.cachedPeer()?.routePgpKeyID == "ROUTE1")
    }
}
