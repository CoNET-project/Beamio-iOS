import Foundation

/// Shell side of the caller key verdict. The SDK judges the caller key of an inbound call and announces the verdict through
/// `BeamioConetChatModule.callKeyVerdictObserver`. A verdict that does not pass closes the ringing system call silently:
/// the call is ended with the existing silent primitive, and nothing is sent to the caller (no decline, no end, no ack).
/// A passing verdict leaves the call alone. The close is a call-UI action, not a security gate: the SDK already refuses the accept.
/// A verdict that arrives before CallKit holds the call is kept until the report succeeds (`markReported`, then `closePendingIfJudged`).
enum BeamioCallKeyVerdictClose {
	/// Ends the ringing system call with these ids. True when the primitive found a call to end.
	typealias End = (_ callId: String, _ sessionId: String) -> Bool

	/// Whether CallKit holds the call with these ids, that is, its report succeeded.
	typealias IsReported = (_ callId: String, _ sessionId: String) -> Bool

	/// The verdicts that let the call stand. Any other verdict closes the call (fail closed).
	static let passVerdicts: Set<String> = ["pass_same", "pass_first_contact", "pass_changed"]

	/// The most ended calls remembered for the duplicate check. A safety cap: the oldest is forgotten first.
	static let rememberLimit = 256

	private static let lock = NSLock()
	private static var rememberedOrder: [String] = []
	private static var remembered: Set<String> = []
	/// Non-pass verdicts whose call CallKit did not hold when they arrived, oldest first. Capped like `remembered`.
	private static var pendingOrder: [String] = []
	/// Calls whose CallKit report succeeded, oldest first. Capped like `remembered`.
	private static var reportedOrder: [String] = []
	private static var reported: Set<String> = []
	/// Calls whose current verdict is non-pass. A passing verdict clears the mark. Read by the listen path and the report entry.
	private static var nonPass: Set<String> = []
	private static var nonPassOrder: [String] = []
	/// The latest verdict announced per call, pass or not. Read by the accept wait (`latestVerdict`).
	private static var verdictByKey: [String: String] = [:]
	private static var verdictOrder: [String] = []

	/// Whether a verdict closes the ringing call.
	static func closes(verdict: String) -> Bool {
		!passVerdicts.contains(verdict)
	}

	/// Handles one announced verdict. Each call is ended at most once, however often it is announced.
	/// Returns true when the end was requested.
	@discardableResult
	static func handle(callId: String, sessionId: String, verdict: String, end: End = BeamioCallKeyVerdictClose.defaultEnd) -> Bool {
		guard closes(verdict: verdict), !callId.isEmpty else { return false }
		guard remember("\(callId)|\(sessionId)") else { return false }
		if !end(callId, sessionId) {
			// The end was refused (CallKit does not hold the call yet): keep the verdict until the report succeeds.
			keepPending("\(callId)|\(sessionId)")
		}
		return true
	}

	/// The end of a verdict. It closes the call only once `isReported` says CallKit holds it; before that it refuses,
	/// so `handle` keeps the verdict. `dismiss` is the existing silent primitive of the call layer.
	static func makeEnd(isReported: @escaping IsReported = BeamioCallKeyVerdictClose.isReportedNow,
	                    dismiss: @escaping End = BeamioCallKeyVerdictClose.dismissNow) -> End {
		return { callId, sessionId in
			guard isReported(callId, sessionId) else { return false }
			return dismiss(callId, sessionId)
		}
	}

	/// The default end: the existing silent primitive, once the call is reported. It sends nothing and changes no session, unlock, generation or dedupe record.
	static let defaultEnd: End = makeEnd()

	/// The existing silent primitive of the call layer, unchanged.
	static let dismissNow: End = { callId, sessionId in
		BeamioVoipIncomingBootstrap.shared.callKit.dismissIncomingSystemCall(callId: callId, sessionId: sessionId)
	}

	/// Whether the CallKit report of the call succeeded (see `markReported`).
	static func isReportedNow(callId: String, sessionId: String) -> Bool {
		lock.lock()
		defer { lock.unlock() }
		return reported.contains("\(callId)|\(sessionId)")
	}

	/// Marks a call as held by CallKit. Written at each report success point of an incoming call.
	static func markReported(callId: String, sessionId: String) {
		let key = "\(callId)|\(sessionId)"
		lock.lock()
		defer { lock.unlock() }
		guard !reported.contains(key) else { return }
		reported.insert(key)
		reportedOrder.append(key)
		if reportedOrder.count > rememberLimit {
			reported.remove(reportedOrder.removeFirst())
		}
	}

	/// Drops the kept verdict of a call whose report failed for good, so no verdict stays hanging.
	static func forgetPendingVerdict(callId: String, sessionId: String) {
		let key = "\(callId)|\(sessionId)"
		lock.lock()
		defer { lock.unlock() }
		pendingOrder.removeAll { $0 == key }
	}

	/// Keeps the verdict of a call CallKit did not hold yet. The call is closed once the report succeeds (`closePendingIfJudged`).
	private static func keepPending(_ key: String) {
		lock.lock()
		defer { lock.unlock() }
		guard !pendingOrder.contains(key) else { return }
		pendingOrder.append(key)
		if pendingOrder.count > rememberLimit {
			pendingOrder.removeFirst()
		}
	}

	/// Closes the call of a non-pass verdict that arrived before CallKit held the call. Called once the report succeeded.
	/// True when the end was requested and ran. The kept verdict is removed only after that close ran; otherwise it stays.
	@discardableResult
	static func closePendingIfJudged(callId: String, sessionId: String, end: End = BeamioCallKeyVerdictClose.defaultEnd) -> Bool {
		let key = "\(callId)|\(sessionId)"
		lock.lock()
		let kept = pendingOrder.contains(key)
		lock.unlock()
		guard kept, end(callId, sessionId) else { return false }
		forgetPendingVerdict(callId: callId, sessionId: sessionId)
		return true
	}

	/// Records a call as ended. False when it was recorded already.
	private static func remember(_ key: String) -> Bool {
		lock.lock()
		defer { lock.unlock() }
		guard !remembered.contains(key) else { return false }
		remembered.insert(key)
		rememberedOrder.append(key)
		if rememberedOrder.count > rememberLimit {
			remembered.remove(rememberedOrder.removeFirst())
		}
		return true
	}

	/// The error a non-pass call gets when a non-PushKit caller asks to report it. The call is not reported.
	static let nonPassError = NSError(domain: "BeamioCallKeyVerdict", code: 1,
	                                  userInfo: [NSLocalizedDescriptionKey: "non_pass_verdict"])

	/// Records one announced verdict. A non-pass verdict marks the call non-pass and closes it once CallKit holds it.
	/// A passing verdict clears the non-pass mark and drops a kept verdict of that call, so the call may ring again.
	static func observe(callId: String, sessionId: String, verdict: String) {
		recordVerdict("\(callId)|\(sessionId)", verdict)
		guard closes(verdict: verdict) else {
			clearNonPass(callId: callId, sessionId: sessionId)
			return
		}
		markNonPass("\(callId)|\(sessionId)")
		handle(callId: callId, sessionId: sessionId, verdict: verdict)
	}

	/// The latest verdict announced for this call, pass or not. Read-only.
	static func latestVerdict(callId: String, sessionId: String) -> String? {
		lock.lock()
		defer { lock.unlock() }
		return verdictByKey["\(callId)|\(sessionId)"]
	}

	private static func recordVerdict(_ key: String, _ verdict: String) {
		lock.lock()
		defer { lock.unlock() }
		if verdictByKey[key] == nil {
			verdictOrder.append(key)
			if verdictOrder.count > rememberLimit {
				verdictByKey.removeValue(forKey: verdictOrder.removeFirst())
			}
		}
		verdictByKey[key] = verdict
	}

	/// Whether the current verdict of this call is non-pass. Read-only.
	static func isNonPassNow(callId: String, sessionId: String) -> Bool {
		lock.lock()
		defer { lock.unlock() }
		return nonPass.contains("\(callId)|\(sessionId)")
	}

	private static func markNonPass(_ key: String) {
		lock.lock()
		defer { lock.unlock() }
		guard !nonPass.contains(key) else { return }
		nonPass.insert(key)
		nonPassOrder.append(key)
		if nonPassOrder.count > rememberLimit {
			nonPass.remove(nonPassOrder.removeFirst())
		}
	}

	/// A passing verdict: clears the non-pass mark, the kept verdict and the handled mark, so a later non-pass closes the call again (L2).
	private static func clearNonPass(callId: String, sessionId: String) {
		let key = "\(callId)|\(sessionId)"
		lock.lock()
		nonPass.remove(key)
		nonPassOrder.removeAll { $0 == key }
		remembered.remove(key)
		rememberedOrder.removeAll { $0 == key }
		lock.unlock()
		forgetPendingVerdict(callId: callId, sessionId: sessionId)
	}

}
