import Combine
import Foundation
import QuartzCore
import SwiftUI
import UIKit
import XCTest
@testable import CashTrees_iOS

/// Exit behaviour of the shell-answered call screen.
///
/// Display state is held for the exit animation, safety cleanup is immediate,
/// a call that starts during the exit window is not touched by the deferred
/// reset, and the removal is sampled frame by frame in a real window.
final class BeamioInCallExitTests: XCTestCase {
	private static let address = "0x909f82221b1005c071db358d9d6d43f4cbc5bf50"

	/// Longer than the 0.3 s exit animation, so the deferred reset has run.
	private static let settleWait: TimeInterval = 0.6

	private func waitForExitSettle() {
		let done = expectation(description: "exit settled")
		DispatchQueue.main.asyncAfter(deadline: .now() + Self.settleWait) { done.fulfill() }
		wait(for: [done], timeout: Self.settleWait + 2)
	}

	@MainActor
	func testEndKeepsDisplayStateUntilExitSettles() {
		let model = BeamioInCallScreenModel.shared
		model.begin(callId: "exit-display", sessionId: "exit-display-session", tag: "", address: Self.address, foregroundDial: true)
		model.syncMuted(true)

		model.end(callId: "exit-display")

		// Safety state is immediate.
		XCTAssertFalse(model.live, "live drops at once")
		XCTAssertFalse(model.presented, "presented drops at once so the exit can start")
		XCTAssertFalse(model.speakerOn, "speaker flag resets at once")
		// Display state is held for the exit animation.
		XCTAssertTrue(model.muted, "muted must not flip while the screen is leaving")

		waitForExitSettle()
		XCTAssertFalse(model.muted, "deferred reset runs after the exit")
		XCTAssertFalse(model.live)
	}

	/// An outgoing call that has not been answered yet keeps showing "calling" while it leaves.
	@MainActor
	func testUnansweredOutgoingCallStaysUnconnectedDuringExit() {
		let model = BeamioInCallScreenModel.shared
		// An empty address skips the tag lookup, so no network request is made.
		model.beginOutgoing(callId: "exit-outgoing", sessionId: "exit-outgoing-session", address: "")
		XCTAssertFalse(model.connected, "precondition: the dial is still ringing")

		model.end(callId: "exit-outgoing")
		XCTAssertFalse(model.connected, "the outgoing screen must not jump to a connected timer while it leaves")

		waitForExitSettle()
		XCTAssertTrue(model.connected, "connected is reset after the exit")
	}

	@MainActor
	func testPresentedChangesOnceAtEnd() {
		let model = BeamioInCallScreenModel.shared
		model.begin(callId: "exit-once", sessionId: "exit-once-session", tag: "", address: Self.address, foregroundDial: true)
		var seen: [Bool] = []
		let cancellable = model.$presented.dropFirst().sink { seen.append($0) }

		model.end(callId: "exit-once")
		waitForExitSettle()

		XCTAssertEqual(seen, [false], "presented changes exactly once, from true to false")
		cancellable.cancel()
	}

	@MainActor
	func testDeferredResetDoesNotTouchNextCall() {
		let model = BeamioInCallScreenModel.shared
		model.begin(callId: "exit-first", sessionId: "exit-first-session", tag: "", address: Self.address, foregroundDial: true)
		model.syncMuted(true)
		model.end(callId: "exit-first")

		// A new call starts while the previous exit is still settling.
		model.begin(callId: "exit-second", sessionId: "exit-second-session", tag: "", address: Self.address, foregroundDial: true)
		model.syncMuted(true)

		waitForExitSettle()
		XCTAssertTrue(model.live, "the new call is still live")
		XCTAssertEqual(model.callId, "exit-second")
		XCTAssertTrue(model.muted, "the deferred reset of the earlier exit must not clear the new call's state")

		model.end(callId: "exit-second")
		waitForExitSettle()
	}

	/// A prepare error from a call that ended must not cover the next call's status, even when the next call starts
	/// before the deferred reset has run.
	@MainActor
	func testPrepareErrorDoesNotCarryIntoNextOutgoingCall() {
		let model = BeamioInCallScreenModel.shared
		model.beginPrepared(prepareId: "exit-prep-1", address: "")
		XCTAssertTrue(model.failPrepared(prepareId: "exit-prep-1", message: "exit-prep-failure"))
		XCTAssertEqual(model.prepareError, "exit-prep-failure", "precondition: the dial failed")

		model.end(callId: "")
		model.beginOutgoing(callId: "exit-next-out", sessionId: "exit-next-out-session", address: "")

		XCTAssertEqual(model.prepareError, "", "the next call starts with no inherited error")
		XCTAssertFalse(model.connected, "the next outgoing call is still ringing")

		waitForExitSettle()
		XCTAssertEqual(model.prepareError, "", "the next call keeps no inherited error after the deferred reset")
		model.end(callId: "exit-next-out")
		waitForExitSettle()
	}

	@MainActor
	func testPrepareErrorDoesNotCarryIntoNextIncomingCall() {
		let model = BeamioInCallScreenModel.shared
		model.beginPrepared(prepareId: "exit-prep-2", address: "")
		XCTAssertTrue(model.failPrepared(prepareId: "exit-prep-2", message: "exit-prep-failure-2"))

		model.end(callId: "")
		model.begin(callId: "exit-next-in", sessionId: "exit-next-in-session", tag: "", address: Self.address, foregroundDial: true)

		XCTAssertEqual(model.prepareError, "", "the incoming call starts with no inherited error")
		XCTAssertTrue(model.live)

		model.end(callId: "exit-next-in")
		waitForExitSettle()
	}

	@MainActor
	func testMinimizedCallEndsCleanly() {
		let model = BeamioInCallScreenModel.shared
		model.begin(callId: "exit-min", sessionId: "exit-min-session", tag: "", address: Self.address, foregroundDial: true)
		model.minimize()
		model.syncMuted(true)

		model.end(callId: "exit-min")
		XCTAssertFalse(model.live)
		XCTAssertFalse(model.presented)

		waitForExitSettle()
		XCTAssertFalse(model.live)
		XCTAssertFalse(model.presented)
		XCTAssertFalse(model.muted)
	}

	// MARK: Real-window frame sampling of the product presentation transition
	//
	// Method: each frame is drawn from the real window and reduced to full-screen mean red and blue,
	// plus the mean blue of the left and right halves. Blue over red at opacity a gives blue = a and
	// red = 1 - a, so a uniform fade moves both means gradually. A horizontal slide makes the halves differ.

	private final class ExitHarnessState: ObservableObject {
		@Published var presented = true
	}

	private struct ExitHarnessView: View {
		@ObservedObject var state: ExitHarnessState

		var body: some View {
			ZStack {
				Color(red: 1, green: 0, blue: 0).ignoresSafeArea()
				if state.presented {
					Color(red: 0, green: 0, blue: 1)
						.ignoresSafeArea()
						.transition(BeamioInCallScreen.presentationTransition)
						// Same stacking as the product (ContentView: .transition(...).zIndex(100)). Without it a view that is being
						// removed sorts under the page and vanishes at once, so the fade could not be seen.
						.zIndex(100)
				}
			}
			.animation(BeamioInCallScreen.presentationAnimation, value: state.presented)
		}
	}

	/// One captured frame. All values are 0...1.
	private struct Sample {
		let ms: Double
		let red: Double
		let blue: Double
		let leftBlue: Double
		let rightBlue: Double
		/// Left/right difference of the half-screen blue means.
		var halfGap: Double { abs(leftBlue - rightBlue) }
	}

	@MainActor
	private func makeWindow(root: UIViewController) -> UIWindow? {
		guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
			return nil
		}
		let window = UIWindow(windowScene: scene)
		window.frame = scene.coordinateSpace.bounds
		window.rootViewController = root
		window.isHidden = false
		window.layoutIfNeeded()
		return window
	}

	@MainActor
	private func sample(_ window: UIWindow, startedAt t0: Double) -> Sample? {
		let bounds = window.bounds
		let format = UIGraphicsImageRendererFormat()
		format.scale = 1
		let image = UIGraphicsImageRenderer(bounds: bounds, format: format).image { _ in
			window.drawHierarchy(in: bounds, afterScreenUpdates: false)
		}
		guard let cg = image.cgImage else { return nil }
		let w = cg.width
		let h = cg.height
		var pixels = [UInt8](repeating: 0, count: w * h * 4)
		guard let ctx = CGContext(
			data: &pixels, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
			space: CGColorSpaceCreateDeviceRGB(),
			bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
		) else { return nil }
		ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))

		var r = 0.0, b = 0.0, n = 0.0
		var lb = 0.0, ln = 0.0, rb = 0.0, rn = 0.0
		for y in stride(from: 0, to: h, by: 4) {
			for x in stride(from: 0, to: w, by: 4) {
				let i = (y * w + x) * 4
				let pr = Double(pixels[i]) / 255, pb = Double(pixels[i + 2]) / 255
				r += pr; b += pb; n += 1
				if x < w / 2 { lb += pb; ln += 1 } else { rb += pb; rn += 1 }
			}
		}
		guard n > 0, ln > 0, rn > 0 else { return nil }
		return Sample(
			ms: (CACurrentMediaTime() - t0) * 1000,
			red: r / n, blue: b / n,
			leftBlue: lb / ln, rightBlue: rb / rn
		)
	}

	/// Runs `start`, then samples once per display tick for `span` seconds.
	@MainActor
	private func captureSequence(_ window: UIWindow, span: TimeInterval = 0.6, start: () -> Void) -> [Sample] {
		let t0 = CACurrentMediaTime()
		start()
		var out: [Sample] = []
		while CACurrentMediaTime() - t0 < span {
			RunLoop.main.run(until: Date().addingTimeInterval(1.0 / 60.0))
			if let s = sample(window, startedAt: t0) { out.append(s) }
		}
		return out
	}

	/// Frames strictly between fully shown and fully gone.
	private func midFrames(_ samples: [Sample]) -> [Sample] {
		samples.filter { $0.blue > 0.03 && $0.blue < 0.97 }
	}

	private func trace(_ samples: [Sample]) -> String {
		samples.map {
			String(format: "%.0fms:B%.3f/R%.3f/gap%.3f", $0.ms, $0.blue, $0.red, $0.halfGap)
		}.joined(separator: " ")
	}

	/// Baseline: a plain UIKit alpha animation over 0.3 s. Proves the sampler can see intermediate values.
	@MainActor
	func testFrameSamplerSeesIntermediateOpacity() {
		let root = UIViewController()
		root.view.backgroundColor = UIColor(red: 1, green: 0, blue: 0, alpha: 1)
		let blue = UIView(frame: root.view.bounds)
		blue.backgroundColor = UIColor(red: 0, green: 0, blue: 1, alpha: 1)
		blue.autoresizingMask = [.flexibleWidth, .flexibleHeight]
		root.view.addSubview(blue)
		guard let window = makeWindow(root: root) else {
			XCTFail("no window scene to sample in")
			return
		}
		defer { window.isHidden = true; window.rootViewController = nil }
		RunLoop.main.run(until: Date().addingTimeInterval(0.3))
		let samples = captureSequence(window) {
			UIView.animate(withDuration: 0.3, delay: 0, options: [.curveEaseOut]) { blue.alpha = 0 }
		}
		XCTAssertGreaterThanOrEqual(
			midFrames(samples).count, 2,
			"sampler limit: the UIKit baseline gave no intermediate frame; \(trace(samples))"
		)
	}

	@MainActor
	private func swiftUIExitSamples() -> [Sample] {
		let state = ExitHarnessState()
		let host = UIHostingController(rootView: ExitHarnessView(state: state))
		let root = UIViewController()
		root.addChild(host)
		root.view.addSubview(host.view)
		host.view.frame = root.view.bounds
		host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
		host.didMove(toParent: root)
		guard let window = makeWindow(root: root) else { return [] }
		defer { window.isHidden = true; window.rootViewController = nil }
		RunLoop.main.run(until: Date().addingTimeInterval(0.5))
		return captureSequence(window) { state.presented = false }
	}

	/// Product definition of the removal, sampled in a real window.
	@MainActor
	func testRemovalFadesInPlaceOverThePageInRealFrames() {
		let samples = swiftUIExitSamples()
		XCTAssertFalse(samples.isEmpty, "no frames captured")
		let mid = midFrames(samples)
		XCTAssertGreaterThanOrEqual(mid.count, 2, "fewer than two intermediate frames: \(trace(samples))")
		for s in samples where s.blue > 0.03 {
			XCTAssertLessThan(abs(s.leftBlue - s.rightBlue), 0.05, "horizontal drift: left/right half differ at \(String(format: "%.0f", s.ms))ms")
		}
		for pair in zip(samples, samples.dropFirst()) {
			XCTAssertLessThanOrEqual(pair.1.blue, pair.0.blue + 0.02, "blue must fall monotonically")
			XCTAssertGreaterThanOrEqual(pair.1.red, pair.0.red - 0.02, "red must rise monotonically")
		}
		for s in samples {
			XCTAssertGreaterThan(s.red + s.blue, 0.2, "no black frame while the screen leaves")
		}
		guard let last = samples.last else { return }
		XCTAssertLessThan(last.blue, 0.01, "after the exit no call-screen colour remains")
		XCTAssertGreaterThan(last.red, 0.99, "after the exit the page is fully visible")
	}

	@MainActor
	func testEntrySlidesInFromTheTrailingEdgeInRealFrames() {
		let state = ExitHarnessState()
		state.presented = false
		let host = UIHostingController(rootView: ExitHarnessView(state: state))
		let root = UIViewController()
		root.addChild(host)
		root.view.addSubview(host.view)
		host.view.frame = root.view.bounds
		host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
		host.didMove(toParent: root)
		guard let window = makeWindow(root: root) else {
			XCTFail("no window scene to sample in")
			return
		}
		defer { window.isHidden = true; window.rootViewController = nil }
		RunLoop.main.run(until: Date().addingTimeInterval(0.5))
		let samples = captureSequence(window) { state.presented = true }
		XCTAssertGreaterThanOrEqual(midFrames(samples).count, 2, "no intermediate entry frame: \(trace(samples))")
		guard let first = samples.first, let last = samples.last else {
			XCTFail("no entry frames")
			return
		}
		XCTAssertLessThan(first.leftBlue, 0.1, "entry starts off the trailing side, not at the left edge")
		XCTAssertGreaterThan(last.leftBlue, 0.95, "entry finishes covering the left half")
	}
}
