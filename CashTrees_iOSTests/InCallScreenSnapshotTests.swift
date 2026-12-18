import SwiftUI
import UIKit
import XCTest
@testable import CashTrees_iOS

/// Renders the native call screen to PNG files so its layout can be reviewed without a live call.
/// Each test writes to the path named by its environment variable (falls back to the test sandbox temp directory).
final class InCallScreenSnapshotTests: XCTestCase {
	private static let address = "0x909f82221b1005c071db358d9d6d43f4cbc5bf50"

	private static func outputURL(_ env: String, fallback: String) throws -> URL {
		let path = ProcessInfo.processInfo.environment[env]
			?? FileManager.default.temporaryDirectory.appendingPathComponent("chat-sdk-accept/\(fallback)").path
		let url = URL(fileURLWithPath: path)
		try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
		return url
	}

	private static func assertPNG(_ url: URL) throws {
		let written = try Data(contentsOf: url)
		XCTAssertFalse(written.isEmpty, "the written PNG is not empty")
		XCTAssertEqual(Array(written.prefix(8)), [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A], "the written file is a PNG")
		XCTAssertGreaterThan(written.count, 10_000)
	}

	/// Mean brightness (0...1) of the top pixel row over the minimize-button columns, at 2x scale.
	static func topRowBrightness(_ image: UIImage, columns: Range<Int>) -> Double {
		guard let cg = image.cgImage else { return -1 }
		let w = cg.width
		let h = cg.height
		var pixels = [UInt8](repeating: 0, count: w * h * 4)
		guard let ctx = CGContext(
			data: &pixels, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
			space: CGColorSpaceCreateDeviceRGB(),
			bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
		) else { return -1 }
		ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
		var sum = 0.0
		var n = 0.0
		for x in columns where x < w {
			let i = x * 4
			sum += (0.299 * Double(pixels[i]) + 0.587 * Double(pixels[i + 1]) + 0.114 * Double(pixels[i + 2])) / 255.0
			n += 1
		}
		return n > 0 ? sum / n : -1
	}

	/// A 4:3 peer frame, as the PWA sends it (640×480, landscape).
	private static func remoteFrame() -> UIImage {
		let format = UIGraphicsImageRendererFormat()
		format.scale = 1
		return UIGraphicsImageRenderer(size: CGSize(width: 640, height: 480), format: format).image { ctx in
			UIColor(red: 0.18, green: 0.42, blue: 0.30, alpha: 1).setFill()
			ctx.fill(CGRect(x: 0, y: 0, width: 640, height: 480))
			UIColor(red: 0.85, green: 0.75, blue: 0.35, alpha: 1).setFill()
			ctx.fill(CGRect(x: 200, y: 140, width: 240, height: 200))
		}
	}

	@MainActor
	func testRenderCallScreen() throws {
		let model = BeamioInCallScreenModel.shared
		model.begin(callId: "snapshot-call", sessionId: "snapshot-session", tag: "@rrr01", address: Self.address)
		let view = BeamioInCallScreen(model: model).frame(width: 375, height: 667)
		let renderer = ImageRenderer(content: view)
		renderer.scale = 2
		guard let image = renderer.uiImage, let data = image.pngData() else {
			XCTFail("Could not render the call screen")
			return
		}
		let url = try Self.outputURL("IN_CALL_SNAPSHOT_PATH", fallback: "incall-render.png")
		try data.write(to: url)
		model.end(callId: "snapshot-call")
		try Self.assertPNG(url)
	}

	/// Landscape iPhone frame (844×390 points), compact vertical size class, tools expanded, no peer video.
	@MainActor
	func testRenderCallScreenLandscape() throws {
		let model = BeamioInCallScreenModel.shared
		model.begin(callId: "snapshot-call-landscape", sessionId: "snapshot-session-landscape", tag: "@rrr01", address: Self.address)
		let view = BeamioInCallScreen(model: model)
			.environment(\.verticalSizeClass, .compact)
			.frame(width: 844, height: 390)
		let renderer = ImageRenderer(content: view)
		renderer.scale = 2
		guard let image = renderer.uiImage, let data = image.pngData() else {
			XCTFail("Could not render the landscape call screen")
			return
		}
		let url = try Self.outputURL("IN_CALL_LANDSCAPE_SNAPSHOT_PATH", fallback: "incall-landscape-render.png")
		try data.write(to: url)
		model.end(callId: "snapshot-call-landscape")
		try Self.assertPNG(url)
		// Minimize button columns (2x pixels). A clipped top row shows the button fill (about 0.47); background is about 0.22.
		XCTAssertLessThan(Self.topRowBrightness(image, columns: 40..<100), 0.30, "the minimize button is cut at the top edge")
	}

	/// Portrait iPhone frame (390×844 points), regular vertical size class. Used to prove portrait is unchanged.
	@MainActor
	func testRenderCallScreenPortrait390x844() throws {
		let model = BeamioInCallScreenModel.shared
		model.begin(callId: "snapshot-call-portrait", sessionId: "snapshot-session-portrait", tag: "@rrr01", address: Self.address)
		let view = BeamioInCallScreen(model: model)
			.environment(\.verticalSizeClass, .regular)
			.frame(width: 390, height: 844)
		let renderer = ImageRenderer(content: view)
		renderer.scale = 2
		guard let image = renderer.uiImage, let data = image.pngData() else {
			XCTFail("Could not render the portrait call screen")
			return
		}
		let url = try Self.outputURL("IN_CALL_PORTRAIT_SNAPSHOT_PATH", fallback: "incall-portrait-render.png")
		try data.write(to: url)
		model.end(callId: "snapshot-call-portrait")
		try Self.assertPNG(url)
	}

	/// Tall landscape frame used only to measure the natural height of the expanded content (not a pass/fail check).
	@MainActor
	func testMeasureCallScreenLandscapeTall() throws {
		let model = BeamioInCallScreenModel.shared
		model.begin(callId: "snapshot-call-tall", sessionId: "snapshot-session-tall", tag: "@rrr01", address: Self.address)
		let view = BeamioInCallScreen(model: model)
			.environment(\.verticalSizeClass, .compact)
			.frame(width: 844, height: 620)
		let renderer = ImageRenderer(content: view)
		renderer.scale = 2
		guard let image = renderer.uiImage, let data = image.pngData() else {
			XCTFail("Could not render the tall measurement frame")
			return
		}
		let url = try Self.outputURL("IN_CALL_MEASURE_PATH", fallback: "incall-landscape-tall.png")
		try data.write(to: url)
		model.end(callId: "snapshot-call-tall")
		try Self.assertPNG(url)
	}

	/// Peer video full-screen with tools collapsed, in a hosted landscape window (the state the user actually sees).
	/// The peer frame arrives after the view is live, so the real hasPeerVideoBackground observer collapses the tools.
	/// The hosting view is black, as in the product call window. The capture uses layer.render: drawHierarchy returned
	/// a blank white image in this host (r4 run 1), while layer.render shows the screen.
	@MainActor
	func testRenderLandscapeRemoteCollapsed() async throws {
		let model = BeamioInCallScreenModel.shared
		model.begin(callId: "snapshot-call-remote", sessionId: "snapshot-session-remote", tag: "@rrr01", address: Self.address)
		let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 844, height: 390))
		if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
			window.windowScene = scene
		}
		let host = UIHostingController(
			rootView: BeamioInCallScreen(model: model).environment(\.verticalSizeClass, .compact)
		)
		host.view.backgroundColor = .black
		host.view.frame = window.bounds
		window.rootViewController = host
		window.backgroundColor = .black
		window.isHidden = false
		try await Task.sleep(nanoseconds: 400_000_000)
		BeamioNativeVoiceChannel.shared.deliverV4DecodedVideo(Self.remoteFrame())
		try await Task.sleep(nanoseconds: 1_200_000_000)
		host.view.setNeedsLayout()
		host.view.layoutIfNeeded()
		let format = UIGraphicsImageRendererFormat()
		format.scale = 2
		let image = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { ctx in
			window.layer.render(in: ctx.cgContext)
		}
		guard let data = image.pngData() else {
			XCTFail("Could not render the remote landscape call screen")
			return
		}
		let url = try Self.outputURL("IN_CALL_REMOTE_LANDSCAPE_PATH", fallback: "incall-remote-landscape.png")
		try data.write(to: url)
		window.isHidden = true
		model.end(callId: "snapshot-call-remote")
		try Self.assertPNG(url)
		let range = Self.lumaRange(image)
		XCTAssertGreaterThan(range.max - range.min, 0.20, "the remote landscape capture is not a single colour")
		XCTAssertLessThan(Self.topRowBrightness(image, columns: 40..<100), 0.30, "the minimize button is cut at the top edge")
		// The peer frame is drawn: the centre of the 640x480 test pattern is its yellow block (about 0.85, 0.75, 0.35).
		let centre = Self.meanRGB(image, x: 0.42..<0.58, y: 0.36..<0.56)
		XCTAssertGreaterThan(centre.r, 0.6, "the peer video frame is drawn over the call screen")
		XCTAssertLessThan(centre.b, 0.5, "the peer video frame is drawn over the call screen")
	}

	/// Min and max Rec.601 luma over a sparse grid of pixels, used to reject a blank or single-colour capture.
	private static func lumaRange(_ image: UIImage) -> (min: Double, max: Double) {
		guard let cg = image.cgImage else { return (0, 0) }
		let w = cg.width
		let h = cg.height
		var pixels = [UInt8](repeating: 0, count: w * h * 4)
		guard let ctx = CGContext(
			data: &pixels, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
			space: CGColorSpaceCreateDeviceRGB(),
			bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
		) else { return (0, 0) }
		ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
		var lo = 1.0
		var hi = 0.0
		for y in stride(from: 0, to: h, by: 8) {
			for x in stride(from: 0, to: w, by: 8) {
				let i = (y * w + x) * 4
				let l = (0.299 * Double(pixels[i]) + 0.587 * Double(pixels[i + 1]) + 0.114 * Double(pixels[i + 2])) / 255.0
				lo = min(lo, l)
				hi = max(hi, l)
			}
		}
		return (lo, hi)
	}

	/// Mean RGB (0...1) over a band given as fractions of width and height.
	private static func meanRGB(_ image: UIImage, x: Range<Double>, y: Range<Double>) -> (r: Double, g: Double, b: Double) {
		guard let cg = image.cgImage else { return (0, 0, 0) }
		let w = cg.width
		let h = cg.height
		var pixels = [UInt8](repeating: 0, count: w * h * 4)
		guard let ctx = CGContext(
			data: &pixels, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
			space: CGColorSpaceCreateDeviceRGB(),
			bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
		) else { return (0, 0, 0) }
		ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
		var r = 0.0, g = 0.0, b = 0.0, n = 0.0
		for py in Int(y.lowerBound * Double(h))..<Int(y.upperBound * Double(h)) {
			for px in Int(x.lowerBound * Double(w))..<Int(x.upperBound * Double(w)) {
				let i = (py * w + px) * 4
				r += Double(pixels[i]) / 255.0
				g += Double(pixels[i + 1]) / 255.0
				b += Double(pixels[i + 2]) / 255.0
				n += 1
			}
		}
		return n > 0 ? (r / n, g / n, b / n) : (0, 0, 0)
	}
}
