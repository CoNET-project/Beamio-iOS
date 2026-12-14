import Foundation
import Testing
@testable import CashTrees_iOS

// The ended marks (strictEnded, locallyEnded) are scoped to the account that owned the call when it was established.
// Same callId on another account is not dropped; the same account's replay still is; unscoped (legacy) marks still drop.
@Suite(.serialized)
struct BeamioEndedMarkOwnerScopeTests {
	static let a = "0x1111111111111111111111111111111111111111"
	static let b = "0x2222222222222222222222222222222222222222"

	@Test func sameCallIdOnAnotherAccountIsNotDropped() {
		let c = "os-c1", s = "os-s1"
		BeamioNativeVoiceSignaling.markLocallyEnded(callId: c, sessionId: s, owner: Self.a)
		#expect(BeamioNativeVoiceSignaling.wasLocallyEnded(callId: c, sessionId: s, owner: Self.a))
		#expect(BeamioNativeVoiceSignaling.wasStrictEnded(callId: c, sessionId: s, owner: Self.a))
		#expect(!BeamioNativeVoiceSignaling.wasLocallyEnded(callId: c, sessionId: s, owner: Self.b))
		#expect(!BeamioNativeVoiceSignaling.wasStrictEnded(callId: c, sessionId: s, owner: Self.b))
	}

	@Test func lateCallbackForTheOldAccountDoesNotMarkTheNewAccount() {
		let c = "os-c2", s = "os-s2"
		// The old account's late callback names its own account; the new account's identical ids stay live.
		BeamioNativeVoiceSignaling.markStrictEnded(callId: c, sessionId: s, owner: Self.a)
		#expect(!BeamioNativeVoiceSignaling.wasStrictEnded(callId: c, sessionId: s, owner: Self.b))
		BeamioNativeVoiceSignaling.markStrictEnded(callId: c, sessionId: s, owner: Self.b)
		// Writing the new account's mark does not clear the old account's mark.
		#expect(BeamioNativeVoiceSignaling.wasStrictEnded(callId: c, sessionId: s, owner: Self.a))
		#expect(BeamioNativeVoiceSignaling.wasStrictEnded(callId: c, sessionId: s, owner: Self.b))
	}

	@Test func sameAccountReplayIsStillDropped() {
		let c = "os-c3", s = "os-s3"
		BeamioNativeVoiceSignaling.markLocallyEnded(callId: c, sessionId: s, owner: Self.a.uppercased().replacingOccurrences(of: "0X", with: "0x"))
		#expect(BeamioNativeVoiceSignaling.wasLocallyEnded(callId: c, sessionId: s, owner: Self.a))
		#expect(BeamioNativeVoiceSignaling.wasStrictEnded(callId: c, sessionId: s, owner: Self.a))
	}

	@Test func unscopedMarksStillDropForAnyAccount() {
		let c = "os-c4", s = "os-s4"
		// No owner and no binding: the legacy unscoped key is written, so a replay is dropped whichever account reads it.
		BeamioNativeVoiceSignaling.markLocallyEnded(callId: c, sessionId: s)
		#expect(BeamioNativeVoiceSignaling.wasLocallyEnded(callId: c, sessionId: s, owner: Self.a))
		#expect(BeamioNativeVoiceSignaling.wasLocallyEnded(callId: c, sessionId: s, owner: Self.b))
		#expect(BeamioNativeVoiceSignaling.wasStrictEnded(callId: c, sessionId: s, owner: Self.b))
	}

	@Test func legacyMarksWrittenBeforeScopingStillDrop() throws {
		let c = "os-c5", s = "os-s5"
		let key = try #require(BeamioNativeVoiceSignaling.strictEndedKeyString(callId: c, sessionId: s))
		let defaults = UserDefaults.standard
		let now = Date().timeIntervalSince1970
		var strict = defaults.dictionary(forKey: "beamio.voice.strictEnded") as? [String: TimeInterval] ?? [:]
		strict[key] = now
		defaults.set(strict, forKey: "beamio.voice.strictEnded")
		var local = defaults.dictionary(forKey: "beamio.voice.locallyEnded") as? [String: TimeInterval] ?? [:]
		local[c] = now
		defaults.set(local, forKey: "beamio.voice.locallyEnded")
		#expect(BeamioNativeVoiceSignaling.wasStrictEnded(callId: c, sessionId: s, owner: Self.b))
		#expect(BeamioNativeVoiceSignaling.wasLocallyEnded(callId: c, sessionId: s, owner: Self.b))
	}

	@Test func sessionIdAloneStillMatchesForTheSameAccount() {
		let c = "os-c6", s = "os-s6"
		BeamioNativeVoiceSignaling.markLocallyEnded(callId: c, sessionId: s, owner: Self.a)
		#expect(BeamioNativeVoiceSignaling.wasLocallyEnded(callId: "other-call", sessionId: s, owner: Self.a))
		#expect(!BeamioNativeVoiceSignaling.wasLocallyEnded(callId: "other-call", sessionId: s, owner: Self.b))
	}
}
