import AVFoundation
import ConetChatSDK
import Foundation

/// Host-side Opus path for one call. It wraps `BeamioVoiceOpusCallMedia` and owns the 16 kHz <-> 48 kHz
/// conversion with `AVAudioConverter`. The BPCM path never goes through this type.
///
/// Timeline (addendum-audio-timeline): a BOPU frame's audio time is the CVC2 header `captureMs`, a multiple of 60
/// that rises by exactly 60 per frame and only moves forward after an interruption. The transport sequence is never
/// used as audio time.
final class VoiceV4OpusMediaBridge {
    enum ConvertError: Error { case format, buffer, convert }

    struct Frame: Equatable {
        let container: Data
        let tickMs: UInt64
    }

    static let hostRate = 16_000
    static let sdkRate = 48_000
    /// One BOPU container per 60 ms: 960 host samples become 2880 SDK samples.
    static let hostFrameSamples = 960
    static let sdkFrameSamples = 2_880
    static let frameMs: UInt64 = 60
    static let bopuMagic = Data("BOPU".utf8)
    static let bpcmHeaderBytes = 8

    enum Route: Equatable { case bpcm, bopu }

    /// Route for one captured host chunk. Heartbeats are sent only while muted and always stay BPCM.
    static func captureRoute(bopuCommitted: Bool, muted: Bool) -> Route {
        bopuCommitted && !muted ? .bopu : .bpcm
    }

    /// Inbound kind 0 payloads are routed by magic. A BOPU payload must never reach the raw PCM path.
    static func isBOPU(_ payload: Data) -> Bool { payload.starts(with: bopuMagic) }

    /// Audio time for an inbound BOPU frame: its authenticated captureMs, only when it is a 60 ms multiple.
    /// nil means the frame is dropped and counted (no transport sequence is ever used here).
    static func inboundTick(captureMs: UInt64?) -> UInt64? {
        guard let captureMs, captureMs % frameMs == 0 else { return nil }
        return captureMs
    }

    /// Earliest multiple of 60 that is at or after `nowUnixMs` and strictly after `afterTick`.
    static func anchorTick(nowUnixMs: UInt64, afterTick: UInt64) -> UInt64 {
        let ceiling = ((nowUnixMs + frameMs - 1) / frameMs) * frameMs
        return max(ceiling, afterTick + frameMs)
    }

    /// Monotonic milliseconds for SDK `receive`/`pull`, which require a non-decreasing clock.
    static func monotonicMs() -> UInt64 { DispatchTime.now().uptimeNanoseconds / 1_000_000 }

    /// Wall-clock milliseconds for caps timestamps (the SDK accepts `at` within -60 s / +5 s).
    static func wallMs() -> Int64 { Int64(Date().timeIntervalSince1970 * 1_000) }

    let media: BeamioVoiceOpusCallMedia
    private let up: AVAudioConverter
    private let down: AVAudioConverter
    private let hostFormat: AVAudioFormat
    private let sdkFormat: AVAudioFormat
    private var hostCarry: [Int16] = []
    private var sdkCarry: [Int16] = []
    /// Next BOPU captureMs; nil until the first frame after start or an interruption (re-anchored from the clock).
    private var nextTickMs: UInt64?
    private(set) var lastTickMs: UInt64 = 0
    private(set) var droppedNoCaptureMs = 0
    private(set) var droppedMisaligned = 0
    /// Converter latency measured on the last 16 -> 48 -> 16 kHz pass, in host samples (diagnostic only).
    private(set) var lastRoundTripDelaySamples = 0

    init(generation: UInt64) throws {
        media = try BeamioVoiceOpusCallMedia(generation: generation)
        guard let hostFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(Self.hostRate),
                                             channels: 1, interleaved: true),
              let sdkFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(Self.sdkRate),
                                            channels: 1, interleaved: true),
              let up = AVAudioConverter(from: hostFormat, to: sdkFormat),
              let down = AVAudioConverter(from: sdkFormat, to: hostFormat) else { throw ConvertError.format }
        self.hostFormat = hostFormat
        self.sdkFormat = sdkFormat
        self.up = up
        self.down = down
    }

    var hasTimeline: Bool { nextTickMs != nil || lastTickMs > 0 }

    /// Interruption (mute, fallback to BPCM, capture restart): drop partial frames, re-anchor on the next frame.
    func resetTimeline() {
        nextTickMs = nil
        hostCarry.removeAll()
        sdkCarry.removeAll()
    }

    /// Splits one captured chunk (BPCM header already removed) into 60 ms BOPU containers with their audio time.
    func encodeCapture(_ pcm16: [Int16], nowUnixMs: UInt64 = UInt64(max(0, wallMs()))) throws -> [Frame] {
        hostCarry.append(contentsOf: pcm16)
        var frames: [Frame] = []
        while hostCarry.count >= Self.hostFrameSamples {
            let frame = Array(hostCarry.prefix(Self.hostFrameSamples))
            hostCarry.removeFirst(Self.hostFrameSamples)
            sdkCarry.append(contentsOf: try convert(frame, from: hostFormat, to: sdkFormat, using: up))
            while sdkCarry.count >= Self.sdkFrameSamples {
                let pcm48 = Array(sdkCarry.prefix(Self.sdkFrameSamples))
                sdkCarry.removeFirst(Self.sdkFrameSamples)
                let tick = nextTickMs ?? Self.anchorTick(nowUnixMs: nowUnixMs, afterTick: lastTickMs)
                let container = try media.offerPCM(pcm48, rate: Self.sdkRate, tickMs: tick)
                frames.append(Frame(container: container, tickMs: tick))
                lastTickMs = tick
                nextTickMs = tick + Self.frameMs
            }
        }
        return frames
    }

    /// Inbound BOPU frame with its authenticated captureMs. Frames without a usable 60 ms audio time are dropped and counted.
    @discardableResult
    func ingest(_ container: Data, captureMs: UInt64?, nowMs: UInt64) -> Bool {
        guard let tick = Self.inboundTick(captureMs: captureMs) else {
            if captureMs == nil { droppedNoCaptureMs += 1 } else { droppedMisaligned += 1 }
            return false
        }
        return media.receive(container, tickMs: tick, nowMs: nowMs)
    }

    /// One 60 ms of playout at 16 kHz, pulled from the SDK on its clock. Empty if nothing was produced.
    func playout(nowMs: UInt64) throws -> [Int16] {
        let pcm48 = try media.pull(Self.sdkFrameSamples, nowMs: nowMs)
        return try convert(pcm48, from: sdkFormat, to: hostFormat, using: down)
    }

    func close() {
        media.close()
        resetTimeline()
    }

    /// Measures converter delay with an impulse. Returns the 16 kHz sample offset of the echoed impulse.
    func measureRoundTripDelay() throws -> Int {
        var impulse = [Int16](repeating: 0, count: Self.hostFrameSamples * 4)
        impulse[0] = 16_000
        let up48 = try convert(impulse, from: hostFormat, to: sdkFormat, using: up)
        let back = try convert(up48, from: sdkFormat, to: hostFormat, using: down)
        let peak = back.indices.max { abs(Int(back[$0])) < abs(Int(back[$1])) } ?? 0
        lastRoundTripDelaySamples = peak
        return peak
    }

    private func convert(_ input: [Int16], from: AVAudioFormat, to: AVAudioFormat,
                         using converter: AVAudioConverter) throws -> [Int16] {
        guard !input.isEmpty else { return [] }
        guard let inBuffer = AVAudioPCMBuffer(pcmFormat: from, frameCapacity: AVAudioFrameCount(input.count)),
              let channel = inBuffer.int16ChannelData?[0] else { throw ConvertError.buffer }
        inBuffer.frameLength = AVAudioFrameCount(input.count)
        for (index, sample) in input.enumerated() { channel[index] = sample }
        let ratio = to.sampleRate / from.sampleRate
        let capacity = AVAudioFrameCount(Double(input.count) * ratio) + 64
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: to, frameCapacity: capacity) else { throw ConvertError.buffer }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: outBuffer, error: &error) { _, outStatus in
            if supplied { outStatus.pointee = .noDataNow; return nil }
            supplied = true
            outStatus.pointee = .haveData
            return inBuffer
        }
        guard error == nil, status != .error, let out = outBuffer.int16ChannelData?[0] else { throw ConvertError.convert }
        let count = Int(outBuffer.frameLength)
        return (0..<count).map { out[$0] }
    }
}

extension VoiceV4OpusMediaBridge {
    /// Int16 samples from little-endian bytes. A trailing odd byte is ignored.
    static func samples(fromLittleEndian data: Data) -> [Int16] {
        var out: [Int16] = []
        out.reserveCapacity(data.count / 2)
        var index = data.startIndex
        while index + 1 < data.endIndex {
            out.append(Int16(bitPattern: UInt16(data[index]) | (UInt16(data[index + 1]) << 8)))
            index += 2
        }
        return out
    }

    static func littleEndianData(_ samples: [Int16]) -> Data {
        var data = Data(capacity: samples.count * 2)
        for sample in samples {
            let bits = UInt16(bitPattern: sample)
            data.append(UInt8(bits & 0xFF))
            data.append(UInt8(bits >> 8))
        }
        return data
    }

    /// Payload handed to `VoiceV4Audio.play` for one decoded Opus playout block.
    static func playoutPayload(_ pcm: [Int16], rate: Int) -> Data {
        VoiceV4Audio.wire(littleEndianData(pcm), rate: rate)
    }
}
