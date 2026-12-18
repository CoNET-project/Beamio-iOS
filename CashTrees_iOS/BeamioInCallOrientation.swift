import UIKit

/// Orientation policy for the in-call video page (Chat call guide, clause 63).
///
/// iPhone may rotate only while the call page is on screen and a video is in use,
/// local or remote. Every other screen, and voice-only calls, stay portrait. iPad is unchanged.
/// This enum is the one place that decides the iPhone orientation mask; AppDelegate reads
/// `phoneMask` and the call model calls `refresh` on each state change that can affect it.
enum BeamioInCallOrientation {
	/// Portrait plus both landscapes. Upside-down is excluded on purpose.
	static let videoPageMask: UIInterfaceOrientationMask = [.portrait, .landscapeLeft, .landscapeRight]

	/// Pure decision. A local or remote video in use keeps the page rotatable.
	static func mask(isPad: Bool, live: Bool, presented: Bool, localVideoOn: Bool, remoteVideoOn: Bool) -> UIInterfaceOrientationMask {
		if isPad { return .all }
		if live && presented && (localVideoOn || remoteVideoOn) { return videoPageMask }
		return .portrait
	}

	/// The iPhone mask AppDelegate returns. Written only on the main thread.
	private(set) static var phoneMask: UIInterfaceOrientationMask = .portrait

	private static var foregroundObserver: NSObjectProtocol?

	/// Recomputes the mask, then asks the system to re-evaluate orientation when it changed.
	/// Leaving the video page restores `.portrait` through the same path.
	static func refresh(
		live: Bool,
		presented: Bool,
		localVideoOn: Bool,
		remoteVideoOn: Bool,
		scene: UIWindowScene?,
		source: String
	) {
		if UIDevice.current.userInterfaceIdiom == .pad { return }
		installForegroundObserverIfNeeded()
		let next = mask(
			isPad: false,
			live: live,
			presented: presented,
			localVideoOn: localVideoOn,
			remoteVideoOn: remoteVideoOn
		)
		if next == phoneMask { return }
		phoneMask = next
		NSLog("[BeamioInCall] phone orientation mask landscape=%@ source=%@", next.contains(.landscapeLeft) ? "yes" : "no", source)
		for case let windowScene as UIWindowScene in UIApplication.shared.connectedScenes {
			for window in windowScene.windows {
				window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
			}
		}
		guard let scene else {
			NSLog("[BeamioInCall] orientation request skipped (no scene) source=%@", source)
			return
		}
		scene.requestGeometryUpdate(.iOS(interfaceOrientations: next)) { error in
			NSLog("[BeamioInCall] orientation request failed source=%@ error=%@", source, error.localizedDescription)
		}
	}

	/// Foreground reset: when the policy is portrait but a scene is still landscape (for example after
	/// a call ended in the background and the earlier request failed), ask for portrait once more.
	private static func installForegroundObserverIfNeeded() {
		if foregroundObserver != nil { return }
		foregroundObserver = NotificationCenter.default.addObserver(
			forName: UIApplication.didBecomeActiveNotification,
			object: nil,
			queue: .main
		) { _ in
			restorePortraitIfNeededOnForeground()
		}
	}

	static func restorePortraitIfNeededOnForeground() {
		if UIDevice.current.userInterfaceIdiom == .pad { return }
		guard phoneMask == .portrait else { return }
		for case let scene as UIWindowScene in UIApplication.shared.connectedScenes
		where scene.activationState == .foregroundActive {
			guard scene.effectiveGeometry.interfaceOrientation.isLandscape else { continue }
			NSLog("[BeamioInCall] foreground portrait reset")
			scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { error in
				NSLog("[BeamioInCall] foreground portrait reset failed error=%@", error.localizedDescription)
			}
		}
	}
}
