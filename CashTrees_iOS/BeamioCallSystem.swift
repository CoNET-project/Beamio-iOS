import CallKit
import UIKit

/// The part of `CXCall` the CallKit manager reads. `CXCallObserver` lists every call on the
/// device (cellular and other apps too), so a listed call is not necessarily a Beamio call.
nonisolated protocol BeamioObservedCall {
	var uuid: UUID { get }
	var isOutgoing: Bool { get }
	var hasConnected: Bool { get }
	var hasEnded: Bool { get }
}

nonisolated extension CXCall: BeamioObservedCall {}

/// UUIDs this app creates for its own CallKit calls. The fixed first six bytes let a later process recognise a call
/// an earlier one left in CallKit. It is still a random version 4 UUID (74 random bits).
nonisolated enum BeamioCallUUID {
	static let prefix = "BEA31000-CA11-"

	static func make() -> UUID {
		var bytes = UUID().uuid
		(bytes.0, bytes.1, bytes.2, bytes.3, bytes.4, bytes.5) = (0xBE, 0xA3, 0x10, 0x00, 0xCA, 0x11)
		return UUID(uuid: bytes)
	}

	static func hasPrefix(_ uuid: UUID) -> Bool { uuid.uuidString.hasPrefix(prefix) }
}

/// Platform calls used by the CallKit manager. A member left nil uses the real system.
nonisolated struct BeamioCallSystem {
	/// Every call the system observer lists.
	var calls: (() -> [any BeamioObservedCall])?
	/// Submits a CallKit transaction.
	var request: ((CXTransaction, @escaping (Error?) -> Void) -> Void)?
	/// Sends the app to the background so the system call surface shows.
	var suspendApp: (() -> Void)?
	var appState: (() -> UIApplication.State)?
	/// Receives the busy snapshot.
	var publishBusy: ((BeamioBusySnapshot) -> Void)?
}
