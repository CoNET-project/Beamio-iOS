import Testing
import UIKit
@testable import CashTrees_iOS

/// Chat call guide clause 63: iPhone rotates only on the in-call page while a local or remote video is in use.
/// Voice-only, minimized, ended and idle states stay portrait. iPad is unchanged.
struct BeamioInCallOrientationTests {
	@Test func localVideoOnPhoneAllowsBothLandscapes() {
		let mask = BeamioInCallOrientation.mask(isPad: false, live: true, presented: true, localVideoOn: true, remoteVideoOn: false)
		#expect(mask == [.portrait, .landscapeLeft, .landscapeRight])
	}

	@Test func remoteVideoOnlyPhoneAllowsBothLandscapes() {
		let mask = BeamioInCallOrientation.mask(isPad: false, live: true, presented: true, localVideoOn: false, remoteVideoOn: true)
		#expect(mask == [.portrait, .landscapeLeft, .landscapeRight])
	}

	@Test func voiceOnlyCallStaysPortrait() {
		let mask = BeamioInCallOrientation.mask(isPad: false, live: true, presented: true, localVideoOn: false, remoteVideoOn: false)
		#expect(mask == .portrait)
	}

	@Test func minimizedVideoCallStaysPortrait() {
		let mask = BeamioInCallOrientation.mask(isPad: false, live: true, presented: false, localVideoOn: true, remoteVideoOn: true)
		#expect(mask == .portrait)
	}

	@Test func endedVideoCallStaysPortrait() {
		let mask = BeamioInCallOrientation.mask(isPad: false, live: false, presented: true, localVideoOn: true, remoteVideoOn: true)
		#expect(mask == .portrait)
	}

	@Test func idleAppStaysPortrait() {
		let mask = BeamioInCallOrientation.mask(isPad: false, live: false, presented: false, localVideoOn: false, remoteVideoOn: false)
		#expect(mask == .portrait)
	}

	@Test func iPadIsUnchangedByCallState() {
		let mask = BeamioInCallOrientation.mask(isPad: true, live: false, presented: false, localVideoOn: false, remoteVideoOn: false)
		#expect(mask == .all)
	}

	@Test func defaultPhoneMaskIsPortrait() {
		#expect(BeamioInCallOrientation.phoneMask == .portrait)
	}
}
