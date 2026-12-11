import Foundation

/// The reject that is prepared for a call the callee refuses before it connects: the ten-key payload encrypted for the
/// caller's temporary key, with the caller's route and the local account. It holds no private key.
struct VoiceV4PreparedReject {
    let text: String
    let localEoa: String
    let callerUserPgp: String
    let callerRoute: String
}

/// Host-side seam for the chat SDK's preparation function. It is internal to the host and is not a shell-to-PWA
/// interface. The production binding completes with nil, so nothing is sent until a pin that ships the SDK function is
/// adopted; that keeps today's behaviour. Tests replace `binding` with a stand-in.
enum VoiceV4PreconnectRejectSeam {
    typealias Binding = (_ offer: [String: Any], _ reason: String,
                         _ completion: @escaping (VoiceV4PreparedReject?) -> Void) -> Void

    /// The closed set of reject reasons. Any other reason prepares nothing.
    static let reasons: Set<String> = ["declined", "busy"]

    /// Production binding: no SDK function is pinned yet, so there is nothing to prepare.
    static var binding: Binding = { _, _, completion in completion(nil) }

    static func voiceV4PreparePreconnectReject(offer: [String: Any], reason: String,
                                               completion: @escaping (VoiceV4PreparedReject?) -> Void) {
        guard reasons.contains(reason) else {
            completion(nil)
            return
        }
        binding(offer, reason, completion)
    }
}
