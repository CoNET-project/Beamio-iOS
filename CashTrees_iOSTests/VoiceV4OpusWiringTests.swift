import ConetChatSDK
import Foundation
import Testing
@testable import CashTrees_iOS

/// Host wiring for the BOPU path (fable-opus-20261215). Timeline rules follow addendum-audio-timeline.
@Suite(.serialized)
struct VoiceV4OpusWiringTests {
    private let callId = "0123456789abcdef0123456789abcdef"
    private let sessionId = "fedcba9876543210fedcba9876543210"
    private let local = "0x1111111111111111111111111111111111111111"
    private let peer = "0x2222222222222222222222222222222222222222"

    private func wall() -> Int64 { VoiceV4OpusMediaBridge.wallMs() }

    private func remoteCaps(opus: Bool, at: Int64, legacy: Bool = false) -> String {
        if legacy {
            return "{\"type\":\"voice_media_caps_v1\",\"callId\":\"\(callId)\",\"sessionId\":\"\(sessionId)\",\"from\":\"\(peer)\",\"video\":2,\"timestamp\":\(at)}"
        }
        let audio = opus ? "[{\"codec\":\"opus\"},{\"codec\":\"bpcm\"}]" : "[{\"codec\":\"bpcm\"}]"
        return "{\"type\":\"voice_media_caps_v1\",\"callId\":\"\(callId)\",\"sessionId\":\"\(sessionId)\",\"from\":\"\(peer)\",\"at\":\(at),\"audioCodecs\":\(audio),\"videoCodecs\":[{\"codec\":\"bjp2\"}],\"video\":2}"
    }

    /// Active bridge whose peer advertised opus and whose codec decision is committed.
    private func committedBridge() throws -> VoiceV4OpusMediaBridge {
        let bridge = try VoiceV4OpusMediaBridge(generation: 1)
        bridge.media.markActive(callId: callId, sessionId: sessionId, localAddress: local, nowMs: wall())
        _ = bridge.media.applyPeerCaps(remoteCaps(opus: true, at: wall()), peerFrom: peer, nowMs: wall())
        #expect(bridge.media.frameBoundary())
        return bridge
    }

    private func bpcmHeartbeat() -> Data {
        var rate = UInt32(16_000).littleEndian
        var data = Data("BPCM".utf8)
        withUnsafeBytes(of: &rate) { data.append(contentsOf: $0) }
        data.append(Data(count: 640))
        return data
    }

    private let now: UInt64 = 1_800_000_000_000 // fixed Unix ms, multiple of 60 is not required for "now"

    // Rule: BPCM stays the route until opus is committed; a muted host never sends BOPU.
    @Test func captureRouteStaysBPCMUntilCommittedAndWhileMuted() {
        #expect(VoiceV4OpusMediaBridge.captureRoute(bopuCommitted: false, muted: false) == .bpcm)
        #expect(VoiceV4OpusMediaBridge.captureRoute(bopuCommitted: true, muted: false) == .bopu)
        #expect(VoiceV4OpusMediaBridge.captureRoute(bopuCommitted: true, muted: true) == .bpcm)
    }

    // Rule: the muted heartbeat is a BPCM frame and never classified as BOPU.
    @Test func heartbeatIsBPCMAndNotBOPU() {
        let heartbeat = bpcmHeartbeat()
        #expect(!VoiceV4OpusMediaBridge.isBOPU(heartbeat))
        #expect(heartbeat.starts(with: Data("BPCM".utf8)))
        #expect(heartbeat.count == 8 + 640)
    }

    // Rule: inbound kind 0 is routed by magic; BOPU is never raw PCM.
    @Test func inboundRoutingUsesMagic() throws {
        let bridge = try committedBridge()
        #expect(try bridge.encodeCapture([Int16](repeating: 1_000, count: 960), nowUnixMs: now).isEmpty)
        let frames = try bridge.encodeCapture([Int16](repeating: 1_000, count: 960), nowUnixMs: now)
        #expect(frames.count == 1)
        #expect(VoiceV4OpusMediaBridge.isBOPU(frames[0].container))
        #expect(!VoiceV4OpusMediaBridge.isBOPU(bpcmHeartbeat()))
    }

    // Rule: no BOPU container before the codec decision is committed.
    @Test func encodeRefusesBeforeCommit() throws {
        let bridge = try VoiceV4OpusMediaBridge(generation: 2)
        #expect(!bridge.media.audioUsesBOPU)
        #expect(try bridge.encodeCapture([Int16](repeating: 0, count: 960), nowUnixMs: now).isEmpty)
        #expect(throws: (any Error).self) { try bridge.encodeCapture([Int16](repeating: 0, count: 960), nowUnixMs: now) }
    }

    // Rule: 160 ms captured chunks are cut into 60 ms frames; the remainder carries over.
    @Test func captureIsCutInto60msFrames() throws {
        let bridge = try committedBridge()
        #expect(try bridge.encodeCapture([Int16](repeating: 0, count: 2_560), nowUnixMs: now).count == 1)
        #expect(try bridge.encodeCapture([Int16](repeating: 0, count: 640), nowUnixMs: now).count == 1)
    }

    // Sender (addendum S1): frames carry captureMs that are 60 multiples and rise by exactly 60.
    @Test func senderFramesRiseByExactly60() throws {
        let bridge = try committedBridge()
        let frames = try bridge.encodeCapture([Int16](repeating: 0, count: 960 * 4), nowUnixMs: now)
        #expect(frames.count == 3)
        #expect(frames.allSatisfy { $0.tickMs % 60 == 0 })
        #expect(frames[0].tickMs >= now)
        #expect(frames[1].tickMs == frames[0].tickMs + 60)
        #expect(frames[2].tickMs == frames[1].tickMs + 60)
    }

    // Sender (addendum S2): after an interruption the time moves forward only, still on 60 multiples.
    @Test func senderInterruptionMovesForwardOnly() throws {
        let bridge = try committedBridge()
        let first = try bridge.encodeCapture([Int16](repeating: 0, count: 2_880 * 2), nowUnixMs: now)
        let last = first[1].tickMs
        bridge.resetTimeline()
        let resumed = try bridge.encodeCapture([Int16](repeating: 0, count: 2_880), nowUnixMs: now + 1_000)
        #expect(resumed[0].tickMs > last)
        #expect(resumed[0].tickMs % 60 == 0)
        #expect(resumed[0].tickMs >= now + 1_000)
    }

    // Sender (addendum S3): no wall-clock reading per frame inside one run; a clock jump does not move ticks.
    @Test func senderDoesNotReadClockPerFrame() throws {
        let bridge = try committedBridge()
        let frames = try bridge.encodeCapture([Int16](repeating: 0, count: 960 * 4), nowUnixMs: now)
        let jumped = try bridge.encodeCapture([Int16](repeating: 0, count: 2_880), nowUnixMs: now + 5_000)
        #expect(jumped[0].tickMs == frames[2].tickMs + 60)
    }

    // Receiver (addendum R1, rule level): contiguous captureMs frames are accepted with no drops.
    @Test func receiverAcceptsContiguousCaptureMs() throws {
        let bridge = try committedBridge()
        let frames = try bridge.encodeCapture([Int16](repeating: 0, count: 2_880 * 3), nowUnixMs: now)
        for frame in frames {
            #expect(bridge.ingest(frame.container, captureMs: frame.tickMs, nowMs: VoiceV4OpusMediaBridge.monotonicMs()))
        }
        #expect(bridge.droppedMisaligned == 0)
        #expect(bridge.droppedNoCaptureMs == 0)
    }

    // Receiver (addendum R2, rule level): a real gap of one frame (captureMs +120) is accepted; the SDK conceals it.
    @Test func receiverAcceptsGapOfOneFrame() throws {
        let bridge = try committedBridge()
        let frames = try bridge.encodeCapture([Int16](repeating: 0, count: 2_880 * 3), nowUnixMs: now)
        #expect(bridge.ingest(frames[0].container, captureMs: frames[0].tickMs, nowMs: 1_000))
        #expect(bridge.ingest(frames[2].container, captureMs: frames[2].tickMs, nowMs: 1_060))
        #expect(bridge.droppedMisaligned == 0)
    }

    // Receiver (addendum R3): captureMs not on a 60 ms multiple is dropped and counted, not delivered.
    @Test func misalignedCaptureMsIsDroppedAndCounted() throws {
        let bridge = try committedBridge()
        let frames = try bridge.encodeCapture([Int16](repeating: 0, count: 2_880), nowUnixMs: now)
        #expect(!bridge.ingest(frames[0].container, captureMs: frames[0].tickMs + 1, nowMs: 1_000))
        #expect(bridge.droppedMisaligned == 1)
        #expect(bridge.droppedNoCaptureMs == 0)
    }

    // Receiver (addendum R4): no captureMs available (SDK does not expose it yet) is dropped and counted.
    @Test func missingCaptureMsIsDroppedAndCounted() throws {
        let bridge = try committedBridge()
        let frames = try bridge.encodeCapture([Int16](repeating: 0, count: 2_880), nowUnixMs: now)
        #expect(!bridge.ingest(frames[0].container, captureMs: nil, nowMs: 1_000))
        #expect(bridge.droppedNoCaptureMs == 1)
    }

    // Rule: inbound tick is the captureMs itself, and only when it is a 60 multiple.
    @Test func inboundTickIsCaptureMsOnly() {
        #expect(VoiceV4OpusMediaBridge.inboundTick(captureMs: 0) == 0)
        #expect(VoiceV4OpusMediaBridge.inboundTick(captureMs: 120) == 120)
        #expect(VoiceV4OpusMediaBridge.inboundTick(captureMs: 61) == nil)
        #expect(VoiceV4OpusMediaBridge.inboundTick(captureMs: nil) == nil)
    }

    // Converter priming (measured): the first 960-sample block gives 2832 samples, every later block 2880.
    // So frame k appears after block k+1 and then one frame per 960-sample block (60 ms of audio).
    @Test func converterPrimingDelaysTheFirstFrameOnlyOnce() throws {
        let bridge = try committedBridge()
        var counts: [Int] = []
        for _ in 0..<6 { counts.append(try bridge.encodeCapture([Int16](repeating: 0, count: 960), nowUnixMs: now).count) }
        #expect(counts == [0, 1, 1, 1, 1, 1])
    }

    // Rule: closed bridge refuses late work.
    @Test func closedBridgeRejectsLateWork() throws {
        let bridge = try committedBridge()
        bridge.close()
        #expect(!bridge.media.frameBoundary())
        #expect(try bridge.encodeCapture([Int16](repeating: 0, count: 960), nowUnixMs: now).isEmpty)
        #expect(throws: (any Error).self) { try bridge.encodeCapture([Int16](repeating: 0, count: 960), nowUnixMs: now) }
        #expect(!bridge.ingest(Data("BOPU".utf8), captureMs: 60, nowMs: 1))
        #expect(throws: (any Error).self) { try bridge.playout(nowMs: 1) }
    }

    // Rule: a legacy-format caps declaration is recognised and keeps the call on BPCM.
    @Test func legacyCapsKeepsBPCM() throws {
        let bridge = try VoiceV4OpusMediaBridge(generation: 3)
        bridge.media.markActive(callId: callId, sessionId: sessionId, localAddress: local, nowMs: wall())
        let reply = bridge.media.applyPeerCaps(remoteCaps(opus: false, at: wall(), legacy: true),
                                               peerFrom: peer, nowMs: wall())
        #expect(reply != nil)
        #expect(!bridge.media.frameBoundary())
        #expect(!bridge.media.audioUsesBOPU)
    }

    // Rule: a local Opus failure re-announces caps without opus and returns the call to BPCM.
    @Test func opusFailureFallsBackToBPCM() throws {
        let bridge = try committedBridge()
        let text = bridge.media.localAudioCodecFailed(nowMs: wall())
        #expect(text != nil)
        #expect(!(text ?? "").contains("\"codec\":\"opus\""))
        #expect(!bridge.media.frameBoundary())
    }

    // Rule: the SDK generates local caps; the first valid peer caps gets one reply that offers opus.
    @Test func capsReplyOffersOpusOnce() throws {
        let bridge = try VoiceV4OpusMediaBridge(generation: 4)
        bridge.media.markActive(callId: callId, sessionId: sessionId, localAddress: local, nowMs: wall())
        let first = bridge.media.applyPeerCaps(remoteCaps(opus: true, at: wall()), peerFrom: peer, nowMs: wall())
        #expect((first ?? "").contains("\"codec\":\"opus\""))
        #expect(bridge.media.applyPeerCaps(remoteCaps(opus: true, at: wall()), peerFrom: peer, nowMs: wall()) == nil)
    }

    // Converter delay is measured, not assumed. The value is reported in the receipt.
    @Test func converterRoundTripDelayIsMeasured() throws {
        let bridge = try VoiceV4OpusMediaBridge(generation: 5)
        let delay = try bridge.measureRoundTripDelay()
        #expect(delay >= 0 && delay < 960)
    }
}

/// Decoded Opus playout must reach `VoiceV4Audio.play` as a BPCM frame at the bridge's real output rate.
@Suite(.serialized)
struct VoiceV4OpusPlayoutBPCMTests {
    /// One 60 ms block of a 440 Hz sine at the bridge's output rate, standing in for decoded Opus output.
    private func synthesizedPlayout() -> [Int16] {
        let rate = Double(VoiceV4OpusMediaBridge.hostRate)
        return (0..<VoiceV4OpusMediaBridge.hostFrameSamples).map { i in
            Int16((sin(2 * Double.pi * 440 * Double(i) / rate) * 8_000).rounded())
        }
    }

    @Test func opusPlayoutFrameIsAcceptedByThePlayerGuard() throws {
        let pcm = synthesizedPlayout()
        let payload = VoiceV4OpusMediaBridge.playoutPayload(pcm, rate: VoiceV4OpusMediaBridge.hostRate)
        // The same guard as VoiceV4Audio.play: BPCM magic first, then decodable PCM.
        #expect(payload.starts(with: Data("BPCM".utf8)))
        let rateBytes = withUnsafeBytes(of: UInt32(VoiceV4OpusMediaBridge.hostRate).littleEndian) { Array($0) }
        #expect(Array(payload.dropFirst(4).prefix(4)) == rateBytes)
        let frames = BeamioNativeVoiceChannel.decodeWirePcm(payload).map { $0.count / 2 } ?? 0
        #expect(frames > 0)
        #expect(frames == pcm.count)
    }

    /// Indirect pair: the fixed payload passes the play() guard with all frames, the pre-fix raw
    /// payload from `littleEndianData` does not pass the BPCM guard, so it would be dropped with 0 frames buffered.
    /// This does not call play(); the player is private and created only by start(), which needs the microphone.
    @Test func fixedPlayoutPayloadPassesGuardAndRawPayloadIsDropped() throws {
        let pcm = synthesizedPlayout()
        let fixed = VoiceV4OpusMediaBridge.playoutPayload(pcm, rate: VoiceV4OpusMediaBridge.hostRate)
        let raw = VoiceV4OpusMediaBridge.littleEndianData(pcm)
        let bpcm = Data("BPCM".utf8)
        let fixedFrames = fixed.starts(with: bpcm)
            ? (BeamioNativeVoiceChannel.decodeWirePcm(fixed).map { $0.count / 2 } ?? 0) : 0
        let rawFrames = raw.starts(with: bpcm)
            ? (BeamioNativeVoiceChannel.decodeWirePcm(raw).map { $0.count / 2 } ?? 0) : 0
        #expect(fixedFrames == pcm.count)
        #expect(rawFrames == 0)
    }
}
