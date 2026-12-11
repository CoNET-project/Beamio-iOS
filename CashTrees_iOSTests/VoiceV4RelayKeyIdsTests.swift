import Foundation
import Testing
@testable import CashTrees_iOS

@Suite(.serialized)
struct VoiceV4RelayKeyIdsTests {
    @Test func resolvesRelayDomainFromVerifiedTable() {
        let armor = "-----BEGIN PGP PUBLIC KEY BLOCK-----\nfixture\n-----END PGP PUBLIC KEY BLOCK-----"
        let table = [BeamioVoiceV3.Relay(domain: "NODE-1", ip: "192.0.2.1", armor: armor)]
        #expect(VoiceV4RelayKeyIds.keyID(for: armor, relays: { table }) == "NODE-1")
    }

    @Test func returnsNilWhenArmorIsNotInTable() {
        let table = [BeamioVoiceV3.Relay(domain: "NODE-1", ip: "192.0.2.1", armor: "known")]
        #expect(VoiceV4RelayKeyIds.keyID(for: "unknown", relays: { table }) == nil)
    }

    @Test func normalizesArmorBeforeComparing() {
        let stored = "-----BEGIN PGP PUBLIC KEY BLOCK-----\nfixture\n-----END PGP PUBLIC KEY BLOCK-----"
        let input = "\r\n  \(stored.replacingOccurrences(of: "\n", with: "\r\n"))  \r\n"
        let table = [BeamioVoiceV3.Relay(domain: "NODE-2", ip: "192.0.2.2", armor: stored)]
        #expect(VoiceV4RelayKeyIds.keyID(for: input, relays: { table }) == "NODE-2")
    }

    @Test func injectedRelayTableSuppliesLookup() {
        let table = [BeamioVoiceV3.Relay(domain: "NODE-1", ip: "192.0.2.1", armor: "armor")]
        let resolved = VoiceV4RelayKeyIds.keyID(for: " armor\r\n", relays: { table })
        #expect(resolved == "NODE-1")
    }

    @Test func relayKeyCheckFailureCodeIsStable() {
        #expect(VoiceV4Admission.relayKeyCheckFailed == "relay_key_check_failed")
    }
}
