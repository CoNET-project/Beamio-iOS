import Foundation
import Testing
@testable import CashTrees_iOS
@testable import ConetChatSDK

extension SdkStateSuite {
@Suite(.serialized)
struct VoiceV4SignatureTests {
    private final class BundleToken {}

    private func wire() throws -> (offer: [String: Any], accept: [String: Any]) {
        let url = try #require(Bundle(for: BundleToken.self).url(forResource: "offer-accept", withExtension: "json"))
        let root = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        return (try #require(root["offer"] as? [String: Any]), try #require(root["accept"] as? [String: Any]))
    }

    @Test func signedOfferAndAcceptMatchFrozenAccounts() async throws {
        guard await TestSupportSdkState.requireVerificationHost() else { return }
        try await VoiceV4FixtureGuardian.withInstalledAsync {
            let (offer, accept) = try wire()
            let callee = offer["to"] as! String
            let caller = offer["from"] as! String
            let offerOk = await withCheckedContinuation { continuation in
                OfferV4Verifier.verify(offer: offer, localEoa: callee, nowMs: 1796256000000,
                    verification: VoiceV4FixtureGuardian.verification) { continuation.resume(returning: $0) }
            }
            #expect(offerOk)
            let acceptOk = await withCheckedContinuation { continuation in
                OfferV4Verifier.verifyAccept(accept, offer: offer, localEoa: caller, nowMs: 1796256001000,
                    verification: VoiceV4FixtureGuardian.verification) { continuation.resume(returning: $0) }
            }
            #expect(acceptOk)
        }
    }

    @Test func mutatedOfferAndPayNeverVerify() async throws {
        guard await TestSupportSdkState.requireVerificationHost() else { return }
        try await VoiceV4FixtureGuardian.withInstalledAsync {
            let (offer, accept) = try wire()
            var badOffer = offer
            var cv = badOffer["cv"] as! [String: Any]
            cv["key"] = (badOffer["cV"] as! [String: Any])["key"]
            badOffer["cv"] = cv
            let offerOk = await withCheckedContinuation { continuation in
                OfferV4Verifier.verify(offer: badOffer, localEoa: offer["to"] as! String, nowMs: 1796256000000,
                    verification: VoiceV4FixtureGuardian.verification) { continuation.resume(returning: $0) }
            }
            #expect(!offerOk)
            var badAccept = accept
            // Closed set has no pay keys: injecting any `*_pay` must refuse verification.
            badAccept["cv_pay"] = [
                "role": "cv", "temp": "0x5cbdd86a2fa8dc4bddd8a8f69dba48572eec07fb",
                "notAfter": 1796256900, "maxBytes": 1, "maxSeconds": 0,
                "sig": "0x0ee4b91cde5a3d6c7b572ddeeca738ef31da88e72b4d11bf9a691fbba70f9ec7292f98a53469f6985bc4e078c6dfb2401d237ce89da2c6a9509a12913973e00d1b",
                "payer": "0x19e7e376e7c213b7e7e7e46cc70a5dd086daff2a",
            ]
            let acceptOk = await withCheckedContinuation { continuation in
                OfferV4Verifier.verifyAccept(badAccept, offer: offer, localEoa: offer["from"] as! String,
                    nowMs: 1796256001000, verification: VoiceV4FixtureGuardian.verification) { continuation.resume(returning: $0) }
            }
            #expect(!acceptOk)
        }
    }
}
}
