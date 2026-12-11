import Foundation

enum BeamioNativeCallLiveWire {
	static func event(live: Bool) -> [String: Any] {
		["action": "voiceV4NativeCallLive", "live": live]
	}

	static func queryReply(live: Bool) -> [String: Any] {
		["action": "voiceV4NativeCallLiveQuery", "ok": true, "result": ["live": live]]
	}

	struct ChangeGate {
		private(set) var last = false

		mutating func changed(_ live: Bool) -> Bool? {
			guard live != last else { return nil }
			last = live
			return live
		}
	}
}
