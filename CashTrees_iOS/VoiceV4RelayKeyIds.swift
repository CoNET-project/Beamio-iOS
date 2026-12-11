import Foundation

/// Host-side relayArmor lookup. SDK verification remains authoritative for
/// armor validity and infrastructure membership.
enum VoiceV4RelayKeyIds {
    static func keyID(
        for armor: String,
        relays: () -> [BeamioVoiceV3.Relay] = { BeamioVoiceV3.RelayNodes.all() }
    ) -> String? {
        let wanted = normalizedArmor(armor)
        guard !wanted.isEmpty else { return nil }
        return relays().first { normalizedArmor($0.armor) == wanted }?.domain
    }

    static func hasPublicKeyBlock(_ armor: String) -> Bool {
        let begin = "-----BEGIN PGP PUBLIC KEY BLOCK-----"
        let end = "-----END PGP PUBLIC KEY BLOCK-----"
        guard let beginRange = armor.range(of: begin),
              let endRange = armor.range(of: end, range: beginRange.upperBound..<armor.endIndex),
              !armor[beginRange.upperBound..<endRange.lowerBound]
                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return false }
        return true
    }

    static func normalizedArmor(_ armor: String) -> String {
        armor.replacingOccurrences(of: "\r", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

enum VoiceV4Admission {
    static let relayKeyCheckFailed = "relay_key_check_failed"
}
