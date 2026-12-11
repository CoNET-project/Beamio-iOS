import ConetChatSDK
import Foundation

/// Immutable host dependency for the SDK's five public call verification entry points.
struct VoiceV4VerificationDependency {
    let verifyOffer: ([String: Any], String, Int64) -> Bool
    let verifyAccept: ([String: Any], [String: Any], String, Int64) -> Bool
    let verifyReceivedAccept: ([String: Any], [String: Any], [String: Any], String, String, () -> String?, Int64) -> Bool
    let buildVerifiedAccept: ([String: Any], [String: Any], [String: Any], String, String, () -> String?, Int64, Int64) -> Result<[String: Any], BeamioVoiceV4.AcceptBuildError>
    let verifyOfferFailureCode: ([String: Any], String, Int64) -> String?
}
