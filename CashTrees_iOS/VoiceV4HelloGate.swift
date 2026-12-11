import ConetChatSDK
import Foundation

/// Read the SDK hello at each dial/answer attempt; the installed app version
/// originates in Bundle.main inside the SDK and is never filled by the shell.
enum VoiceV4HelloGate {
    static func currentAllowsCall() -> Bool { allows(BeamioConetChatProtocol.helloResult(), platform: "ios") }

    static func allows(_ hello: [String: Any], platform: String) -> Bool {
        guard let capabilities = hello["capabilities"] as? [String],
              capabilities.contains("voiceCallV4"),
              Set(capabilities).count == capabilities.count,
              let app = hello["nativeApp"] as? [String: Any],
              app["platform"] as? String == platform,
              let version = app["version"] as? String,
              let build = app["build"] as? String,
              version.range(of: #"^\d+(\.\d+){1,3}\z"#, options: .regularExpression) != nil,
              build.range(of: #"^\d+\z"#, options: .regularExpression) != nil
        else { return false }
        return true
    }
}
