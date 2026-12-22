import AVFoundation
import Foundation

/// Start rules for call audio. Pure state with no AVFoundation.
/// The engine starts at most once per call, whichever of CallKit's didActivate or an in-app
/// foreground answer activates the session first. After a call ends, nothing starts until the next call begins.
struct VoiceV4AudioStartGate {
    private(set) var sessionActive = false
    private(set) var started = false
    private(set) var ended = false

    /// The call session is active, from CallKit didActivate or from the in-app answer.
    mutating func sessionActivated() { sessionActive = true }

    /// The session was deactivated. A later activation may start the engine again.
    mutating func sessionDeactivated() {
        sessionActive = false
        started = false
    }

    /// True exactly once per call: only when the session is active, the call is live, and the engine has not started.
    mutating func claimStart(callActive: Bool) -> Bool {
        guard sessionActive, callActive, !started, !ended else { return false }
        started = true
        return true
    }

    /// A new call begins: the end guard lifts and the start claim is fresh.
    mutating func callBegan() {
        started = false
        ended = false
    }

    /// The call ended: the session is no longer ours and no start may follow.
    mutating func callEnded() {
        sessionActive = false
        started = false
        ended = true
    }
}

/// Who activates the call session and who releases it. Pure decisions.
enum VoiceV4InAppAudioPolicy {
    /// In-app activation only when CallKit did not answer this call and didActivate has not arrived yet.
    static func shouldActivateInApp(answeredByCallKit: Bool, sessionActive: Bool) -> Bool {
        !answeredByCallKit && !sessionActive
    }

    /// Release only a session this app activated itself.
    static func shouldReleaseOwnSession(appActivated: Bool) -> Bool {
        appActivated
    }

    /// The system audio session is deactivated at hang-up when the call started, or when its
    /// session was already active (CallKit didActivate before call.started). Idempotent: `BeamioVoipIncomingBootstrap.deactivateV4Audio`
    /// returns early once the pre-call audio snapshot is cleared.
    static func shouldDeactivateSystemAudio(started: Bool, sessionActive: Bool) -> Bool {
        started || sessionActive
    }
}

/// Cuts captured PCM into send packets. No audio hardware: the clock and the wake-up are injected.
///
/// BPCM keeps 160 ms packets, sent as soon as they are full. While Opus is active each packet is one 60 ms frame and
/// frames leave one interval apart, so a capture callback that carries several frames does not send them
/// as a burst. Samples that do not fill a packet stay for the next one, also across a BPCM/Opus switch.
final class VoiceV4CaptureFramer {
    static let bpcmPacketBytes = 5_120
    static let opusFrameBytes = 1_920
    static let opusIntervalMs: UInt64 = 60
    /// Spacing while frames are piling up: at the frame length itself a backlog would never drain.
    static let opusCatchUpMs: UInt64 = 40
    /// More whole frames than this waiting are sent at once, so the added delay stays bounded.
    static let maxPendingOpusFrames = 3

    /// Asked before every packet is cut.
    var opusActive: () -> Bool = { false }
    /// Raw PCM of one packet, without a header.
    var emit: (Data) -> Void = { _ in }
    private(set) var buffered = Data()

    private let nowMs: () -> UInt64
    private let wake: (Int, @escaping () -> Void) -> Void
    /// Earliest time of the next Opus frame.
    private var dueMs: UInt64 = 0
    /// A full frame is held for `dueMs`: the next due time follows the schedule, not the send time.
    private var holding = false
    private var wakePending = false
    /// Moves on `reset`: a wake-up booked before it does nothing.
    private var epoch = 0

    init(nowMs: @escaping () -> UInt64 = { DispatchTime.now().uptimeNanoseconds / 1_000_000 },
         wake: @escaping (Int, @escaping () -> Void) -> Void = { ms, work in
             DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(ms), execute: work)
         }) {
        self.nowMs = nowMs
        self.wake = wake
    }

    func append(_ pcm: Data) {
        buffered.append(pcm)
        drain()
    }

    /// Drops the remainder and any booked wake-up (mute, stop).
    func reset() {
        epoch += 1
        buffered.removeAll()
        dueMs = 0
        holding = false
        wakePending = false
    }

    private func drain() {
        let current = epoch
        while current == epoch {
            let opus = opusActive()
            let size = opus ? Self.opusFrameBytes : Self.bpcmPacketBytes
            guard buffered.count >= size else {
                holding = false
                return
            }
            if opus {
                let now = nowMs()
                if now >= dueMs {
                    // A late timer does not add up; a frame that arrived late starts a new schedule.
                    let onSchedule = holding && now - dueMs < Self.opusIntervalMs
                    // Two more whole frames wait behind this one: close the gap a late spell left.
                    let interval = buffered.count >= 3 * size ? Self.opusCatchUpMs : Self.opusIntervalMs
                    dueMs = (onSchedule ? dueMs : now) + interval
                } else if buffered.count <= Self.maxPendingOpusFrames * size {
                    holding = true
                    bookWake(after: Int(dueMs - now))
                    return
                }
                holding = false
            }
            let packet = Data(buffered.prefix(size))
            buffered.removeFirst(size)
            emit(packet)
        }
    }

    private func bookWake(after ms: Int) {
        guard !wakePending else { return }
        wakePending = true
        let current = epoch
        wake(ms) { [weak self] in
            guard let self, self.epoch == current else { return }
            self.wakePending = false
            self.drain()
        }
    }
}

/// BPCM is shared with the PWA. CallKit owns AVAudioSession activation for the CallKit path.
/// The in-app answer path activates the same session with the same category (see `configureAndActivateCallSession`).
final class VoiceV4Audio {
    /// The call category and mode that CallKit's path configures before answer (BeamioVoipIncomingBootstrap).
    static func configureCallCategory() throws {
        try AVAudioSession.sharedInstance().setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetoothHFP])
    }

    /// In-app foreground answer: CallKit never reports didActivate for it, so activate the session explicitly.
    static func configureAndActivateCallSession() throws {
        try configureCallCategory()
        try AVAudioSession.sharedInstance().setActive(true)
    }

    /// Release a session this app activated itself (in-app path). CallKit-activated sessions are released by didDeactivate.
    static func releaseOwnCallSession() {
        do {
            try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        } catch {
            NSLog("[VoiceV4Audio] own call session release failed: %@", error.localizedDescription)
        }
    }

    private static let rate = 16_000
    private static let pcm = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000,
                                           channels: 1, interleaved: true)!
    private static let playback = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!

    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var routeObserver: NSObjectProtocol?
    private var keepalive: DispatchSourceTimer?
    private let framer = VoiceV4CaptureFramer()
    /// True while the call sends Opus. Set by the host; it stays across a capture restart.
    private var opusActive: () -> Bool = { false }
    private var playbackFrames = 0
    private var generation = UUID()
    private var muted = false
    private var emit: ((Data) -> Void)?

    func start(emit: @escaping (Data) -> Void) {
        guard engine == nil else { return }
        self.emit = emit
        framer.opusActive = { [weak self] in self?.opusActive() ?? false }
        framer.emit = { [weak self] pcm in self?.emit?(Self.wire(pcm)) }
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        let input = engine.inputNode
        try? input.setVoiceProcessingEnabled(true)
        let source = input.outputFormat(forBus: 0)
        guard source.channelCount > 0, source.sampleRate > 0,
              let converter = AVAudioConverter(from: source, to: Self.pcm) else { return }
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: Self.playback)
        let current = generation
        input.installTap(onBus: 0, bufferSize: 1024, format: source) { [weak self] buffer, _ in
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * Double(Self.rate) / source.sampleRate) + 32
            guard let converted = AVAudioPCMBuffer(pcmFormat: Self.pcm, frameCapacity: capacity) else { return }
            var consumed = false
            var error: NSError?
            converter.convert(to: converted, error: &error) { _, status in
                status.pointee = consumed ? .noDataNow : .haveData
                defer { consumed = true }
                return consumed ? nil : buffer
            }
            guard error == nil, let ptr = converted.int16ChannelData?[0], converted.frameLength > 0 else { return }
            let data = Data(bytes: ptr, count: 2 * Int(converted.frameLength))
            DispatchQueue.main.async { self?.capture(data, generation: current) }
        }
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            return
        }
        self.engine = engine
        self.player = player
        player.play()
        routeObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
            object: engine, queue: .main) { [weak self] _ in
            guard let self, self.generation == current, let restart = self.emit else { return }
            self.stop()
            self.start(emit: restart)
        }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        keepalive = timer
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in
            guard let self, self.muted else { return }
            self.emit?(Self.wire(Data(count: 640)))
        }
        timer.resume()
    }

    func stop() {
        generation = UUID()
        keepalive?.cancel()
        keepalive = nil
        if let routeObserver { NotificationCenter.default.removeObserver(routeObserver) }
        routeObserver = nil
        engine?.inputNode.removeTap(onBus: 0)
        player?.stop()
        engine?.stop()
        engine = nil
        player = nil
        framer.reset()
        playbackFrames = 0
        heldBlocks = []
        heldFrames = 0
        prefilling = true
        holdToken += 1
        emit = nil
    }

    func setMuted(_ value: Bool) {
        muted = value
        if value { framer.reset() }
    }

    func setOpusActive(_ active: @escaping () -> Bool) {
        opusActive = active
    }

    private let prefillFrames = 3840
    private var heldBlocks: [(buffer: AVAudioPCMBuffer, frames: Int)] = []
    private var heldFrames = 0
    private var holdToken = 0
    private var prefilling = true

    func play(_ payload: Data) {
        guard player != nil, payload.starts(with: Data("BPCM".utf8)),
              let pcm = BeamioNativeVoiceChannel.decodeWirePcm(payload) else { return }
        let frames = pcm.count / 2
        guard frames > 0, playbackFrames + frames <= 16_000,
              let buffer = AVAudioPCMBuffer(pcmFormat: Self.playback, frameCapacity: AVAudioFrameCount(frames)),
              let output = buffer.floatChannelData?[0] else { return }
        buffer.frameLength = AVAudioFrameCount(frames)
        let bytes = [UInt8](pcm)
        for i in 0..<frames {
            let sample = UInt16(bytes[2 * i]) | UInt16(bytes[2 * i + 1]) << 8
            output[i] = Float(Int16(bitPattern: sample)) / 32768
        }
        playbackFrames += frames
        guard prefilling else {
            enqueue(buffer, frames: frames)
            return
        }
        if heldBlocks.isEmpty { startHoldDeadline() }
        heldBlocks.append((buffer: buffer, frames: frames))
        heldFrames += frames
        if heldFrames >= prefillFrames { releaseHeld() }
    }

    private func startHoldDeadline() {
        holdToken += 1
        let token = holdToken
        let current = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(160)) { [weak self] in
            guard let self, self.generation == current, self.holdToken == token, self.prefilling else { return }
            self.releaseHeld()
        }
    }

    private func releaseHeld() {
        holdToken += 1
        prefilling = false
        let blocks = heldBlocks
        heldBlocks = []
        heldFrames = 0
        for block in blocks { enqueue(block.buffer, frames: block.frames) }
    }

    private func enqueue(_ buffer: AVAudioPCMBuffer, frames: Int) {
        guard let player else { return }
        let current = generation
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, self.generation == current else { return }
                self.playbackFrames = max(0, self.playbackFrames - frames)
                if self.playbackFrames == self.heldFrames { self.prefilling = true }
            }
        }
    }

    private func capture(_ pcm: Data, generation: UUID) {
        guard self.generation == generation, !muted else { return }
        framer.append(pcm)
    }

    static func wire(_ pcm: Data, rate sampleRate: Int = VoiceV4Audio.rate) -> Data {
        var rate = UInt32(sampleRate).littleEndian
        var payload = Data("BPCM".utf8)
        withUnsafeBytes(of: &rate) { payload.append(contentsOf: $0) }
        payload.append(pcm)
        return payload
    }
}
