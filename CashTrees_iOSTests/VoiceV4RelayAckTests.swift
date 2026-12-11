import Testing
@testable import CashTrees_iOS

struct VoiceV4RelayAckTests {
    @Test func relayAcceptanceRequiresAnExplicitBooleanTrue() {
        #expect(BeamioNativeVoiceChannel.postResult(status: 200, body: #"{"ok":true}"#,
            transportError: "").ok)
        for body in ["", "{}", "not-json", #"{"ok":1}"#, #"{"ok":null}"#] {
            let result = BeamioNativeVoiceChannel.postResult(status: 200, body: body, transportError: "")
            #expect(!result.ok)
            #expect(result.note == "invalid_relay_ack")
        }
    }

    @Test func relayNotFoundRemainsDistinctFromAnUnknownFailure() {
        let absent = BeamioNativeVoiceChannel.postResult(status: 200,
            body: #"{"ok":false,"error":"target_voice_session_not_found"}"#, transportError: "")
        #expect(!absent.ok)
        #expect(absent.note == "target_voice_session_not_found")
        let failed = BeamioNativeVoiceChannel.postResult(status: 503,
            body: #"{"ok":true}"#, transportError: "upstream_unavailable")
        #expect(!failed.ok)
        #expect(failed.note == "upstream_unavailable")
    }
}
