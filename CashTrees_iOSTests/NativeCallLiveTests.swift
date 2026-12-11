import Foundation
import Testing
@testable import CashTrees_iOS

struct NativeCallLiveTests {
	@Test func liveStatePublishesOnlyOnEdgesAcrossReservationAndCall() {
		var gate = BeamioNativeCallLiveWire.ChangeGate()
		var inputs = BeamioBusyInputs()
		var pushed: [Bool] = []
		func publish(_ inputs: BeamioBusyInputs) {
			let live = BeamioBusyRule.isBusy(BeamioBusyRule.build(from: inputs), excludingCallId: "", excludingSessionId: "", now: 1_000_000)
			if let value = gate.changed(live) { pushed.append(value) }
		}

		publish(inputs)
		inputs.preparedDialReservations["prepare-a"] = 999_999
		publish(inputs)
		inputs.preparedDialReservations.removeValue(forKey: "prepare-a")
		let uuid = UUID()
		inputs.cxCalls = [(uuid: uuid, hasEnded: false)]
		inputs.mapped[uuid] = BeamioBusyIdentity(callId: "call-a", sessionId: "session-a")
		publish(inputs)
		inputs.cxCalls = []
		inputs.mapped.removeValue(forKey: uuid)
		publish(inputs)

		#expect(pushed == [true, false])
	}

	@Test func queryAnswersTheSharedBusyRuleResult() {
		let reply = BeamioNativeCallLiveWire.queryReply(live: true)
		#expect(reply as NSDictionary == ["action": "voiceV4NativeCallLiveQuery", "ok": true, "result": ["live": true]] as NSDictionary)
	}

	@Test func eventCarriesOnlyActionAndLive() {
		let event = BeamioNativeCallLiveWire.event(live: false)
		#expect(Set(event.keys) == ["action", "live"])
		#expect(event["action"] as? String == "voiceV4NativeCallLive")
		#expect(event["live"] as? Bool == false)
		#expect(!String(describing: event).contains("eoa"))
	}

	@Test func duplicateStateIsNotRepublished() {
		var gate = BeamioNativeCallLiveWire.ChangeGate()
		#expect(gate.changed(false) == nil)
		#expect(gate.changed(true) == true)
		#expect(gate.changed(true) == nil)
		#expect(gate.changed(false) == false)
	}

	@Test func managerAndBridgeUseTheWireAtPublishedSnapshotAndQueryPoints() {
		let manager = ProductSourceReader.read("BeamioVoipIncomingBootstrap.swift")
		let bridge = ProductSourceReader.read("ContentView.swift")
		#expect(manager.contains("nativeCallLiveGate.changed(live)"))
		#expect(manager.contains("nativeCallLiveObserver?(changed)"))
		#expect(bridge.contains("case \"voiceV4NativeCallLiveQuery\":"))
		#expect(bridge.contains("BeamioNativeCallLiveWire.queryReply("))
		#expect(bridge.contains("BeamioNativeCallLiveWire.event(live: live)"))
	}
}
