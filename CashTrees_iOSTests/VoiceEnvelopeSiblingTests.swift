import Foundation
import Testing
@testable import CashTrees_iOS

// Fields beside `text` in a chat envelope are outside its signature. They must never end, suppress or ring a call.
// Synthetic values only (placeholder addresses and call ids, no key material). The pure cases need no verification host.
struct VoiceEnvelopeSiblingTests {
	private static let senderFrom = "0x2222222222222222222222222222222222222222"
	private static let endInner = #"{"type":"voice_end_v1","callId":"sib-call-0001","sessionId":"sib-session-0001"}"#
	private static let ringingInner = #"{"type":"voice_call_ringing_v1","callId":"sib-call-0004","sessionId":"sib-session-0004","from":"0x2222222222222222222222222222222222222222"}"#
	private static let offerInner = #"{"type":"voice_call_offer_v1","proto":3,"callId":"sib-call-0003","sessionId":"sib-session-0003","from":"0x2222222222222222222222222222222222222222","createdAt":1000,"expiresAt":2000}"#

	/// A chat envelope whose signed `text` is `text`, with extra fields beside it that the signature does not cover.
	private static func envelope(text: String, extra: [String: Any] = [:]) -> String {
		var obj: [String: Any] = [
			"text": text,
			"signMessage": "0x" + String(repeating: "11", count: 65),
			"from": senderFrom,
			"timestamp": 1_795_221_809_258,
		]
		for (key, value) in extra { obj[key] = value }
		return String(decoding: try! JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]), as: UTF8.self)
	}

	private static func object(_ json: String) -> [String: Any] {
		(try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]) ?? [:]
	}

	// MARK: - End signal: only the signed text is read

	@Test func unsignedSiblingEndIsNotReadAsAnEnd() {
		let line = Self.envelope(text: Self.ringingInner, extra: ["note": Self.object(Self.endInner)])
		#expect(BeamioNativeVoiceSignaling.endSignal(in: line) == nil)
	}

	@Test func unsignedSiblingTimeoutIsNotReadAsAnEnd() {
		let timeout = #"{"type":"voice_call_timeout_v1","callId":"sib-call-0002","sessionId":"sib-session-0002"}"#
		let line = Self.envelope(text: Self.ringingInner, extra: ["note": Self.object(timeout)])
		#expect(BeamioNativeVoiceSignaling.endSignal(in: line) == nil)
	}

	@Test func signedEndInTextIsRead() {
		let hit = BeamioNativeVoiceSignaling.endSignal(in: Self.envelope(text: Self.endInner))
		#expect(hit?.type == "voice_end_v1")
		#expect(hit?.callId == "sib-call-0001")
		#expect(hit?.sessionId == "sib-session-0001")
	}

	@Test func signedBase64EndInTextIsRead() {
		let text = Data(Self.endInner.utf8).base64EncodedString()
		let hit = BeamioNativeVoiceSignaling.endSignal(in: Self.envelope(text: text))
		#expect(hit?.callId == "sib-call-0001")
	}

	@Test func aBareSignalOutsideAnEnvelopeIsNotReadAsAnEnd() {
		#expect(BeamioNativeVoiceSignaling.endSignal(in: Self.endInner) == nil)
	}

	// MARK: - Offer: only the signed text is followed

	@Test func unsignedSiblingOfferIsNotExtracted() {
		let line = Self.envelope(text: Self.ringingInner, extra: ["offer": Self.object(Self.offerInner)])
		#expect(BeamioVoiceOfferIdentity.extractVoiceOffer(from: line) == nil)
	}

	@Test func signedOfferInTextIsExtracted() {
		let line = Self.envelope(text: Self.offerInner)
		let offer = BeamioVoiceOfferIdentity.extractVoiceOffer(from: line)
		#expect(offer?["callId"] as? String == "sib-call-0003")
	}

	// MARK: - Ring window: judged on the verified offer only

	@Test func ringWindowIsOverForAnExpiredSignedOffer() {
		let past = Date().timeIntervalSince1970 * 1000 - 600_000
		#expect(BeamioNativeVoiceSignaling.offerRingWindowOver(offer: ["expiresAt": past]))
	}

	@Test func ringWindowIsOverWhenCreatedBeyondTheWindow() {
		let old = Date().timeIntervalSince1970 * 1000 - 120_000
		#expect(BeamioNativeVoiceSignaling.offerRingWindowOver(offer: ["createdAt": old]))
	}

	@Test func ringWindowIsOpenForAFreshOffer() {
		let now = Date().timeIntervalSince1970 * 1000
		#expect(!BeamioNativeVoiceSignaling.offerRingWindowOver(offer: ["expiresAt": now + 600_000, "createdAt": now]))
	}
}

extension SdkStateSuite {
@Suite(.serialized)
struct VoiceEnvelopeSiblingHostTests {
	/// A line that verifies (the signature covers only `text`) and carries an unsigned end beside it.
	/// Before the change this line was read as an end; after it, the sibling decides nothing.
	@Test func signedLineWithUnsignedEndSiblingVerifiesAndYieldsNoEnd() async {
		guard await TestSupportSdkState.requireVerificationHost() else { return }
		let obj: [String: Any] = [
			"text": VoiceLineVerifierTests.envelopeText,
			"signMessage": VoiceLineVerifierTests.signMessage,
			"from": VoiceLineVerifierTests.envelopeFrom,
			"note": ["type": "voice_end_v1", "callId": "vt-env2-call-0001", "sessionId": "vt-env2-session-0001"],
		]
		let line = String(decoding: try! JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]), as: UTF8.self)
		let ok = await VoiceLineVerifierTests.verify(line, from: VoiceLineVerifierTests.envelopeFrom)
		if !ok { await TestSupportSdkState.recordHostFailure("signedLineWithUnsignedEndSiblingVerifiesAndYieldsNoEnd") }
		#expect(ok)
		#expect(BeamioNativeVoiceSignaling.endSignal(in: line) == nil)
	}
}
}
