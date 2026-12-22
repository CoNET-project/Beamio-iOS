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
