import Foundation

/// Peer camera on/off for the in-call screen. Same rules as the Android `BeamioPeerVideoGate` and the
/// PWA `voicePeerVideoGate.ts`.
///
/// `voice_video_disable_v1` / `voice_video_enable_v1` carry the peer's send time (`at`, peer clock);
/// video frames carry their capture time on the same clock. A frame from at or before the "off" time
/// is a late frame and never brings the picture back.
/// - A control older than the last one applied is stale (a repeated "off" that arrives after the
///   camera came back on) and is ignored.
/// - A frame from after the "off" time means the camera is on again, even if the "on" control was lost.
/// - Frames without a time are shown only while the camera is on.
nonisolated struct BeamioPeerVideoGate {
	/// Peer time of the newest enable/disable control applied (0 = none).
	private(set) var stateTs: Int64 = 0
	/// Peer time of the newest "camera off" (0 = never off).
	private(set) var offAt: Int64 = 0
	/// Camera currently off.
	private(set) var off = false

	/// When to send `voice_video_disable_v1` (ms after the camera went off). A single control can be dropped.
	static let offRepeatMs: [Int] = [0, 1_500, 4_000]

	/// Returns false when the control is stale, so the caller leaves the screen as it is.
	mutating func apply(enable: Bool, timestamp: Int64) -> Bool {
		let ts = max(0, timestamp)
		if ts > 0, ts < stateTs { return false }
		if ts > 0 { stateTs = ts }
		if enable {
			off = false
		} else {
			off = true
			if ts > offAt { offAt = ts }
		}
		return true
	}

	/// Late frame: from at or before the last "off", or without a time while off.
	func isStale(frameMs: Int64) -> Bool { frameMs > 0 ? frameMs <= offAt : off }

	/// Whether this arriving frame may be shown. A frame from after the last "off" also marks the camera as on again.
	mutating func accept(frameMs: Int64) -> Bool {
		if isStale(frameMs: frameMs) { return false }
		if frameMs > 0, off { off = false }
		return true
	}
}
