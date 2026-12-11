import Foundation

/// Ends the unanswered incoming calls that are ringing when the page locks the account.
///
/// The page sends `chatModuleCommand` `destroy` for a lock. The SDK then emits `event:status destroyed`, but it
/// also emits the same event for a cleared identity, so the event alone cannot tell the two apart. The host
/// therefore arms a mark on the `destroy` command, and only a `destroyed` event that finds the mark for the
/// current account ends the ringing calls. The mark is spent by the first `destroyed` event.
///
/// Only a call whose offer names the current account as callee is ended. A call with no offer, or whose owner
/// cannot be proven, is left ringing. The end is silent: no `voice_call_reject_v1` is sent. Answered calls are left alone. An identity clear, an
/// account switch, or an `init` drops the mark.
enum BeamioLockEndsRinging {
	typealias Ringing = () -> [(callId: String, sessionId: String, to: String)]
	typealias End = (_ callId: String, _ sessionId: String) -> Bool
	typealias Ended = (_ callId: String, _ sessionId: String) -> Void

	private static let stateLock = NSLock()
	private static var armedEoa: String?

	/// Page sent `destroy` (lock) while `eoa` was the current account.
	static func arm(eoa: String) {
		let account = normalized(eoa)
		stateLock.lock()
		armedEoa = account.isEmpty ? nil : account
		stateLock.unlock()
	}

	/// Page sent `clearIdentity` or `init`: drop any pending mark.
	static func clear() {
		stateLock.lock()
		armedEoa = nil
		stateLock.unlock()
	}

	/// Spends the mark on a `destroyed` event. True only when the mark named `currentEoa`.
	static func takeOnDestroyed(currentEoa: String) -> Bool {
		stateLock.lock()
		defer { stateLock.unlock() }
		guard let armed = armedEoa else { return false }
		armedEoa = nil
		let account = normalized(currentEoa)
		return !account.isEmpty && account == armed
	}

	/// Handles SDK `event:status destroyed`. Returns how many ringing calls were ended.
	@discardableResult
	static func handleDestroyed(
		currentEoa: String,
		ringing: Ringing = { BeamioVoipIncomingBootstrap.shared.callKit.ringingIncomingCalls() },
		end: End = { BeamioVoipIncomingBootstrap.shared.callKit.dismissIncomingSystemCall(callId: $0, sessionId: $1) },
		ended: Ended = { callId, sessionId in
			BeamioNativeVoiceSignaling.markLocallyEnded(callId: callId, sessionId: sessionId)
			BeamioVoipIncomingBootstrap.shared.emitCallActionToWeb("callEnded", callId: callId, sessionId: sessionId)
		}
	) -> Int {
		guard takeOnDestroyed(currentEoa: currentEoa) else { return 0 }
		let account = normalized(currentEoa)
		var seen = Set<String>()
		var count = 0
		for call in ringing() {
			guard !call.to.isEmpty, normalized(call.to) == account else { continue }
			guard seen.insert(call.callId).inserted else { continue }
			guard end(call.callId, call.sessionId) else { continue }
			ended(call.callId, call.sessionId)
			count += 1
		}
		return count
	}

	private static func normalized(_ value: String) -> String {
		value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
	}
}
