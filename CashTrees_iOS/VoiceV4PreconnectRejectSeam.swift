import ConetChatSDK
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
/// interface. The production binding calls the pinned SDK function through `sdkPrepare` and maps its prepared reject
/// into the host type. Tests can replace `sdkPrepare` to verify this production mapping or replace `binding` to isolate
/// the preparation layer.
enum VoiceV4PreconnectRejectSeam {
    typealias Binding = (_ offer: [String: Any], _ reason: String,
                         _ completion: @escaping (VoiceV4PreparedReject?) -> Void) -> Void
    typealias SDKPrepare = (_ offer: [String: Any], _ reason: String,
                            _ completion: @escaping (ConetChatSDK.VoiceV4PreparedReject?) -> Void) -> Void

    /// The closed set of reject reasons. Any other reason prepares nothing.
    static let reasons: Set<String> = ["declined", "busy"]

    /// The SDK preparation entry point. Tests may substitute this dependency while retaining the production binding.
    static var sdkPrepare: SDKPrepare = BeamioConetChatModule.voiceV4PreparePreconnectReject

    /// Production host binding. The SDK and host use distinct types with the same four prepared fields.
    static func productionBinding(offer: [String: Any], reason: String,
                                  completion: @escaping (VoiceV4PreparedReject?) -> Void) {
        sdkPrepare(offer, reason) { prepared in
            let mapped = prepared.map {
                CashTrees_iOS.VoiceV4PreparedReject(
                    text: $0.text,
                    localEoa: $0.localEoa,
                    callerUserPgp: $0.callerUserPgp,
                    callerRoute: $0.callerRoute
                )
            }
            completion(mapped)
        }
    }

    static var binding: Binding = productionBinding

    static func voiceV4PreparePreconnectReject(offer: [String: Any], reason: String,
                                               completion: @escaping (VoiceV4PreparedReject?) -> Void) {
        guard reasons.contains(reason) else {
            completion(nil)
            return
        }
        binding(offer, reason, completion)
    }
}
