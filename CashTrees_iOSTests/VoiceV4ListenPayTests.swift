import ConetChatSDK
import Foundation
import Testing
@testable import CashTrees_iOS

/// Item 3 listen self-sign + item 4 / P13 reopen pay. Mutations that remove either must turn these red.
@MainActor
@Suite(.serialized)
struct VoiceV4ListenPayTests {
    private final class BundleToken {}

    private func fixture() throws -> (offer: [String: Any], accept: [String: Any]) {
        let url = try #require(Bundle(for: BundleToken.self).url(forResource: "offer-accept", withExtension: "json"))
        let wire = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        return (try #require(wire["offer"] as? [String: Any]), try #require(wire["accept"] as? [String: Any]))
    }

    private func makeCalleeSession() throws -> VoiceV4RuntimeSession {
        let (offer, accept) = try fixture()
        let callee = try #require(accept["from"] as? String)
        VoiceV4FixtureGuardian.enterRole(callee)
        return try #require(VoiceV4RuntimeSession(
            role: .callee, offer: offer, accept: accept, eoa: callee,
            generation: String(repeating: "a", count: 32), nowMs: 1_796_256_002_000,
            verification: VoiceV4FixtureGuardian.verification))
    }

    @Test func listenPayIsSelfSignedByThisSideEoa() throws {
        try VoiceV4FixtureGuardian.withInstalled {
            let session = try makeCalleeSession()
            let material = try #require(session.listenMaterial(channel: "ev", reListen: false, nowMs: 1_796_256_002_000))
            #expect((material.pay["payer"] as? String)?.lowercased() == session.eoa.lowercased())
            #expect(material.pay["sig"] is String)
            let expiresAt = try #require(OfferV4Verifier.integer(
                (try fixture().offer)["expiresAt"]))
            #expect(OfferV4Verifier.integer(material.pay["notAfter"]) == expiresAt / 1000)
        }
    }

    @Test func p13ReListenResignsPayWithNowPlus172500() throws {
        try VoiceV4FixtureGuardian.withInstalled {
            let session = try makeCalleeSession()
            let nowMs: Int64 = 1_796_256_002_000
            let material = try #require(session.listenMaterial(channel: "ev", reListen: true, nowMs: nowMs))
            #expect((material.pay["payer"] as? String)?.lowercased() == session.eoa.lowercased())
            #expect(OfferV4Verifier.integer(material.pay["notAfter"])
                    == nowMs / 1000 + VoiceV4RuntimeSession.reListenPayExtraSeconds)
            #expect(VoiceV4RuntimeSession.reListenPayExtraSeconds == 172_500)
        }
    }
}
