import Foundation
import Testing
@testable import CashTrees_iOS

@Suite(.serialized)
@MainActor
struct OutgoingDialBusyRecheckTests {
	@Test func busyOutgoingDialEmitsOnlyTheRegisteredFailureShape() {
		let bootstrap = BeamioVoipIncomingBootstrap.shared
		var events: [[String: String]] = []
		bootstrap.setWebBridge { action, callId, sessionId in
			events.append(["action": action, "callId": callId, "sessionId": sessionId])
		}
		defer { bootstrap.setWebBridge(nil) }
		#expect(bootstrap.callKit.admitPreparedDial(prepareId: "other-dial"))
		defer { bootstrap.callKit.releasePreparedDial(prepareId: "other-dial") }

		#expect(!bootstrap.admitOutgoingDial(callId: "c-busy", sessionId: "s-busy"))
		#expect(events == [["action": "callDialerFailed", "callId": "c-busy", "sessionId": "s-busy"]])
	}

	@Test func idleOutgoingDialIsAllowedAfterReleasingItsOwnReservation() {
		let bootstrap = BeamioVoipIncomingBootstrap.shared
		var events: [[String: String]] = []
		bootstrap.setWebBridge { action, callId, sessionId in
			events.append(["action": action, "callId": callId, "sessionId": sessionId])
		}
		defer { bootstrap.setWebBridge(nil) }
		#expect(bootstrap.callKit.admitPreparedDial(prepareId: "own-dial"))
		bootstrap.callKit.releasePreparedDial(prepareId: "own-dial")

		#expect(bootstrap.admitOutgoingDial(callId: "c-idle", sessionId: "s-idle"))
		#expect(events.isEmpty)
	}

	@Test func v3AndV4BusyGateRunBeforeDialSideEffects() throws {
		let source = ProductSourceReader.read("ContentView.swift")
		let start = try #require(source.range(of: "case \"startSystemCall\":"))
		let end = try #require(source.range(of: "case \"reportIncomingSystemCall\":", range: start.lowerBound..<source.endIndex))
		let block = String(source[start.lowerBound..<end.lowerBound])
		let v4Start = try #require(block.range(of: "if dialerProto == 4 {"))
		let v4End = try #require(block.range(of: "// The offer's createdAt", range: v4Start.lowerBound..<block.endIndex))
		let v4 = String(block[v4Start.lowerBound..<v4End.lowerBound])
		let v4Release = try #require(v4.range(of: "releasePreparedDial")?.lowerBound)
		let v4Gate = try #require(v4.range(of: "admitOutgoingDial")?.lowerBound)
		let v4StartOutgoing = try #require(v4.range(of: "startOutgoing(body)")?.lowerBound)
		#expect(v4Release < v4Gate)
		#expect(v4Gate < v4StartOutgoing)

		let v3Gate = try #require(block.range(of: "if isDial {\n                    BeamioVoipIncomingBootstrap.shared.callKit.releasePreparedDial"))
		let v3Attach = try #require(block.range(of: "attachOutgoingDialer", range: v3Gate.lowerBound..<block.endIndex))
		let v3SideEffects = String(block[v3Gate.lowerBound..<v3Attach.lowerBound])
		#expect(v3SideEffects.contains("admitOutgoingDial"))
		#expect(v3SideEffects.contains("dropPreparedScreen"))
		#expect(v3SideEffects.contains("cancelPrepared"))
	}

	@Test func voiceV4SystemCallUsesTheSharedBusyRule() throws {
		let source = ProductSourceReader.read("VoiceV4HostCall.swift")
		#expect(source.contains("hasCall: { BeamioVoipIncomingBootstrap.shared.callKit.isBusyExcluding(callId: \"\", sessionId: \"\") }"))
	}
}
