import CoreGraphics
import Testing
@testable import CashTrees_iOS

/// Chat call guide clause 65: the peer video fills the call screen whatever the frame orientation.
/// The decision takes the frame size only; the screen orientation does not enter it.
struct BeamioInCallRemoteFitTests {
	@Test func landscapeFrameFills() {
		#expect(BeamioInCallRemoteFit.decide(frame: CGSize(width: 640, height: 480)) == .aspectFill)
	}

	@Test func portraitFrameFills() {
		#expect(BeamioInCallRemoteFit.decide(frame: CGSize(width: 480, height: 854)) == .aspectFill)
	}

	@Test func squareFrameFills() {
		#expect(BeamioInCallRemoteFit.decide(frame: CGSize(width: 512, height: 512)) == .aspectFill)
	}
}
