import Foundation
import Testing
@testable import CashTrees_iOS
@testable import ConetChatSDK

/// Receiver-side linkage for the accept relays (protocol §2, B6 / pin 77a3b5c).
/// The callee's accept carries `relayArmor` on ev/eV; the caller's parse takes them in; the accept
/// canonical covers armor via `relayArmorSha256`. A domain `relay` label on any channel is refused.
@Suite(.serialized)
struct OfferV4AcceptRelayLinkageTests {
    private final class BundleToken {}

    private func fixture() throws -> (offer: [String: Any], accept: [String: Any]) {
        let url = try #require(Bundle(for: BundleToken.self).url(forResource: "offer-accept", withExtension: "json"))
        let root = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        return (try #require(root["offer"] as? [String: Any]), try #require(root["accept"] as? [String: Any]))
    }

    @Test func acceptRelaysAreCarriedIntoTheParsedChannelsAndCoveredByTheCanonical() throws {
        let (offer, accept) = try fixture()
        let localEoa = try #require(accept["to"] as? String)
        let parsed = try #require(OfferV4Verifier.parseAccept(accept, offer: offer, localEoa: localEoa, nowMs: 1796256001000))
        let evArmor = try #require((accept["ev"] as? [String: Any])?["relayArmor"] as? String)
        let eVArmor = try #require((accept["eV"] as? [String: Any])?["relayArmor"] as? String)
        #expect(parsed.channels[2].relayArmor == evArmor)
        #expect(parsed.channels[3].relayArmor == eVArmor)
        let nodes = [BeamioVoiceV3.Relay(domain: "1C6E08F30B2C01CE", ip: "192.0.2.1", armor: evArmor),
                     BeamioVoiceV3.Relay(domain: "B95965BFE5EB3AE9", ip: "192.0.2.2", armor: eVArmor)]
        #expect(VoiceV4RelayKeyIds.keyID(for: evArmor, relays: { nodes }) == "1C6E08F30B2C01CE")
        #expect(VoiceV4RelayKeyIds.keyID(for: eVArmor, relays: { nodes }) == "B95965BFE5EB3AE9")
        // The accept canonical covers relayArmor: another usable armor on ev changes it.
        var changed = accept
        var ev = try #require(accept["ev"] as? [String: Any])
        let otherArmor = try #require((accept["eV"] as? [String: Any])?["relayArmor"] as? String)
        ev["relayArmor"] = otherArmor
        changed["ev"] = ev
        let other = try #require(OfferV4Verifier.parseAccept(changed, offer: offer, localEoa: localEoa, nowMs: 1796256001000))
        #expect(other.canonical != parsed.canonical)
    }

    @Test func anAcceptChannelWithoutAUsableRelayArmorIsRefused() throws {
        let (offer, accept) = try fixture()
        let localEoa = try #require(accept["to"] as? String)
        let refused: [String?] = [nil, "", "not-an-armor"]
        for armor in refused {
            var changed = accept
            var ev = try #require(accept["ev"] as? [String: Any])
            if let armor {
                ev["relayArmor"] = armor
            } else {
                ev.removeValue(forKey: "relayArmor")
            }
            changed["ev"] = ev
            #expect(OfferV4Verifier.parseAccept(changed, offer: offer, localEoa: localEoa, nowMs: 1796256001000) == nil)
        }
        var malformed = accept
        var ev = try #require(accept["ev"] as? [String: Any])
        ev["relayArmor"] = "-----BEGIN PGP PUBLIC KEY BLOCK-----\nbad\n-----END PGP PUBLIC KEY BLOCK-----"
        malformed["ev"] = ev
        #expect(OfferV4Verifier.parseAccept(malformed, offer: offer, localEoa: localEoa, nowMs: 1796256001000) != nil)
        #expect(!VoiceV4FixtureGuardian.verification.verifyAccept(malformed, offer, localEoa, 1796256001000))
    }

    @Test func anOfferChannelWithADomainRelayLabelIsRefused() throws {
        let (offer, _) = try fixture()
        let localEoa = try #require(offer["to"] as? String)
        #expect(OfferV4Verifier.parseOffer(offer, localEoa: localEoa, nowMs: 1796256000000) != nil)
        var changed = offer
        var cv = try #require(offer["cv"] as? [String: Any])
        cv["relay"] = "TESTRELAY9"
        changed["cv"] = cv
        #expect(OfferV4Verifier.parseOffer(changed, localEoa: localEoa, nowMs: 1796256000000) == nil)
    }
}
