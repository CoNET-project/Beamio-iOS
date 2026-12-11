import Foundation

enum BeamioPrepareDialerReply {
	static func wantsAnswer(prepareId: String) -> Bool {
		!prepareId.isEmpty
	}

	static func answer(prepareId: String, busy: Bool) -> [String: Any] {
		if busy {
			return ["action": "callDialerFailed", "prepareId": prepareId, "reason": "busy"]
		}
		return ["action": "callDialerStarted", "prepareId": prepareId]
	}
}
