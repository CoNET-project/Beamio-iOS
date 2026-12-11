import ConetChatSDK
import Foundation

/// Busy judgement for the device, answered to the chat SDK (contract G1) and used by the
/// ringing gate in `BeamioNativeVoiceSignaling.sendRingingIfNeeded`.
///
/// The rule is a pure function of an immutable snapshot. The main-queue owner
/// (`BeamioCallKitManager`) builds the snapshot from its state and publishes it through
/// `BeamioBusyLedger`; readers on any thread copy the value under a short lock and
/// evaluate the rule outside it. No reader waits for the main queue.
struct BeamioBusySnapshot: Equatable {
	/// A CallKit call that has not ended. `ids` is empty for a call this process did not map.
	struct Live: Equatable {
		let uuid: UUID
		let ids: Set<String>
	}

	/// A report or dial that is still in progress (booked before CallKit lists the call).
	struct Pending: Equatable {
		let ids: Set<String>
		let startedAt: CFAbsoluteTime
	}

	/// The sticky ringing call that CallKit no longer lists, kept for the ringing window.
	struct Ghost: Equatable {
		let ids: Set<String>
		let since: CFAbsoluteTime
	}

	var live: [Live] = []
	var inFlight: [Pending] = []
	var ghost: Ghost?
	/// Busy-reject placeholder calls. Unmapped live calls in this set do not count as busy.
	var ignoredLive: Set<UUID> = []
	/// Outgoing dials reserved by the host before the page sends an offer.
	var reservations: [Pending] = []
}

/// Identifiers of one mapped call, as stored by the manager.
struct BeamioBusyIdentity: Equatable {
	let callId: String
	let sessionId: String
}

/// Raw inputs the manager reads on the main queue before building a snapshot.
struct BeamioBusyInputs {
	var cxCalls: [(uuid: UUID, hasEnded: Bool)] = []
	var mapped: [UUID: BeamioBusyIdentity] = [:]
	var owned: [UUID: String] = [:]
	var pendingStartedAt: [UUID: CFAbsoluteTime] = [:]
	var inflightByCallId: [String: CFAbsoluteTime] = [:]
	var startingOutgoing: [UUID: CFAbsoluteTime] = [:]
	var preparedDialReservations: [String: CFAbsoluteTime] = [:]
	var stickyPrimaryUUID: UUID?
	var stickyPrimaryCallId: String = ""
	var stickyRingingSnapshot: BeamioBusyIdentity?
	var stickyRingingSince: CFAbsoluteTime?
	var lastReportedUUID: UUID?
	var lastReportedCallId: String = ""
	var ignoredLiveUUIDs: Set<UUID> = []
	/// UUIDs the host has already reported ended to CallKit (`reportHostEnded`). CallKit may still list them
	/// until its own end arrives; such a call is not live for the busy rule.
	var hostEndedUUIDs: Set<UUID> = []
}

enum BeamioBusyRule {
	/// Same window as a same-call redelivery in flight (see `BeamioSameCallRedelivery`).
	static let inflightWindow: CFAbsoluteTime = BeamioSameCallRedelivery.inflightWindow
	/// Ringing window (60 s) plus the 15 s tolerance the ringing check already allows.
	static let ghostWindow: CFAbsoluteTime = 60 + 15

	/// A call is the excluded one when any of its identifiers equals the query's callId or sessionId.
	static func isSame(_ ids: Set<String>, callId: String, sessionId: String) -> Bool {
		if !callId.isEmpty, ids.contains(callId) { return true }
		if !sessionId.isEmpty, ids.contains(sessionId) { return true }
		return false
	}

	/// True when another call holds the device at `now`.
	static func isBusy(
		_ snapshot: BeamioBusySnapshot,
		excludingCallId: String,
		excludingSessionId: String,
		now: CFAbsoluteTime
	) -> Bool {
		for call in snapshot.live {
			if call.ids.isEmpty, snapshot.ignoredLive.contains(call.uuid) { continue }
			if isSame(call.ids, callId: excludingCallId, sessionId: excludingSessionId) { continue }
			return true
		}
		for pending in snapshot.inFlight + snapshot.reservations {
			guard now - pending.startedAt < inflightWindow else { continue }
			if isSame(pending.ids, callId: excludingCallId, sessionId: excludingSessionId) { continue }
			return true
		}
		// An orphan ghost (no callId or sessionId) cannot be matched, so it never counts as busy.
		if let ghost = snapshot.ghost,
		   !ghost.ids.isEmpty,
		   now - ghost.since < ghostWindow,
		   !isSame(ghost.ids, callId: excludingCallId, sessionId: excludingSessionId)
		{
			return true
		}
		return false
	}

	/// Builds the snapshot from the manager's state. Orphan mappings (a mapped identity that
	/// CallKit does not list and that is not in progress) are left out, so they never count as busy.
	static func build(from inputs: BeamioBusyInputs) -> BeamioBusySnapshot {
		var snapshot = BeamioBusySnapshot()
		var liveUUIDs = Set<UUID>()
		for call in inputs.cxCalls where !call.hasEnded {
			liveUUIDs.insert(call.uuid)
			// The host already reported this call ended, so it does not count as live while CallKit lags.
			if inputs.hostEndedUUIDs.contains(call.uuid) { continue }
			var ids = Set<String>()
			if let mapped = inputs.mapped[call.uuid] {
				if !mapped.callId.isEmpty { ids.insert(mapped.callId) }
				if !mapped.sessionId.isEmpty { ids.insert(mapped.sessionId) }
			}
			if let owned = inputs.owned[call.uuid], !owned.isEmpty { ids.insert(owned) }
			if inputs.lastReportedUUID == call.uuid, !inputs.lastReportedCallId.isEmpty {
				ids.insert(inputs.lastReportedCallId)
			}
			if inputs.stickyPrimaryUUID == call.uuid, !inputs.stickyPrimaryCallId.isEmpty {
				ids.insert(inputs.stickyPrimaryCallId)
			}
			snapshot.live.append(BeamioBusySnapshot.Live(uuid: call.uuid, ids: ids))
		}
		for (uuid, startedAt) in inputs.pendingStartedAt {
			snapshot.inFlight.append(BeamioBusySnapshot.Pending(ids: mappedIds(uuid, inputs), startedAt: startedAt))
		}
		for (uuid, startedAt) in inputs.startingOutgoing {
			snapshot.inFlight.append(BeamioBusySnapshot.Pending(ids: mappedIds(uuid, inputs), startedAt: startedAt))
		}
		for (callId, startedAt) in inputs.inflightByCallId {
			snapshot.inFlight.append(BeamioBusySnapshot.Pending(ids: [callId], startedAt: startedAt))
		}
		for (prepareId, startedAt) in inputs.preparedDialReservations {
			snapshot.reservations.append(BeamioBusySnapshot.Pending(ids: [prepareId], startedAt: startedAt))
		}
		if let sticky = inputs.stickyRingingSnapshot,
		   let since = inputs.stickyRingingSince,
		   inputs.stickyPrimaryUUID.map({ !liveUUIDs.contains($0) }) ?? true
		{
			var ids = Set<String>()
			if !sticky.callId.isEmpty { ids.insert(sticky.callId) }
			if !sticky.sessionId.isEmpty { ids.insert(sticky.sessionId) }
			snapshot.ghost = BeamioBusySnapshot.Ghost(ids: ids, since: since)
		}
		snapshot.ignoredLive = inputs.ignoredLiveUUIDs
		return snapshot
	}

	private static func mappedIds(_ uuid: UUID, _ inputs: BeamioBusyInputs) -> Set<String> {
		var ids = Set<String>()
		if let mapped = inputs.mapped[uuid] {
			if !mapped.callId.isEmpty { ids.insert(mapped.callId) }
			if !mapped.sessionId.isEmpty { ids.insert(mapped.sessionId) }
		}
		return ids
	}
}

/// Holds the published snapshot and the host-side silent-call memory. Thread-safe.
final class BeamioBusyLedger {
	static let shared = BeamioBusyLedger()
	/// Oldest silent keys are dropped past this count. The memory lives in memory only.
	static let silentLimit = 256

	private let snapshotLock = NSLock()
	private var snapshot = BeamioBusySnapshot()
	/// Serialises the busy answer with the silent-key record, so the SDK answer and the
	/// ringing gate see the same result for the same call.
	private let decisionLock = NSLock()
	private var silentKeys: [String] = []
	private var silentKeySet: Set<String> = []

	/// Replaces the snapshot. Holds the lock only for the assignment.
	func publish(_ next: BeamioBusySnapshot) {
		snapshotLock.lock()
		snapshot = next
		snapshotLock.unlock()
	}

	/// Copies the current snapshot value. Holds the lock only for the copy.
	func read() -> BeamioBusySnapshot {
		snapshotLock.lock()
		defer { snapshotLock.unlock() }
		return snapshot
	}

	/// The answer for the chat SDK's busy query (contract G1). Never waits for the main queue.
	func answerForSDK(
		excludingCallId: String,
		excludingSessionId: String,
		now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
	) -> Bool {
		decide(callId: excludingCallId, sessionId: excludingSessionId, now: now)
	}

	/// The sendRingingIfNeeded gate: true when this call must not ring because another call holds the device.
	func ringingSilenced(
		callId: String,
		sessionId: String,
		now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
	) -> Bool {
		decide(callId: callId, sessionId: sessionId, now: now)
	}

	/// The closure handed to the chat SDK.
	func providerClosure() -> (String, String) -> Bool {
		{ [self] callId, sessionId in
			answerForSDK(excludingCallId: callId, excludingSessionId: sessionId)
		}
	}

	private func decide(callId: String, sessionId: String, now: CFAbsoluteTime) -> Bool {
		decisionLock.lock()
		defer { decisionLock.unlock() }
		let key = Self.silentKey(callId: callId, sessionId: sessionId)
		if silentKeySet.contains(key) { return true }
		guard BeamioBusyRule.isBusy(
			read(),
			excludingCallId: callId,
			excludingSessionId: sessionId,
			now: now
		) else { return false }
		remember(key)
		return true
	}

	private func remember(_ key: String) {
		guard !key.isEmpty, !silentKeySet.contains(key) else { return }
		silentKeys.append(key)
		silentKeySet.insert(key)
		while silentKeys.count > Self.silentLimit {
			let oldest = silentKeys.removeFirst()
			silentKeySet.remove(oldest)
		}
	}

	private static func silentKey(callId: String, sessionId: String) -> String {
		guard !callId.isEmpty else { return "" }
		return callId.lowercased() + ":" + sessionId
	}
}

/// Hands the busy provider to the chat SDK at install. `sink` is replaceable so tests can capture the closure.
enum BeamioBusyProviderBinding {
	static var sink: (@escaping (String, String) -> Bool) -> Void = { provider in
		BeamioConetChatModule.setNativeBusyProvider(provider)
	}

	static func install() {
		sink(BeamioBusyLedger.shared.providerClosure())
	}
}
