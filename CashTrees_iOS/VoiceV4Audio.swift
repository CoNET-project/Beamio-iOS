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
    private static let packetBytes = 5_120
    private static let pcm = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000,
                                           channels: 1, interleaved: true)!
    private static let playback = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!

    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var routeObserver: NSObjectProtocol?
    private var keepalive: DispatchSourceTimer?
    private var outgoing = Data()
    private var playbackFrames = 0
    private var generation = UUID()
    private var muted = false
    private var emit: ((Data) -> Void)?

    func start(emit: @escaping (Data) -> Void) {
        guard engine == nil else { return }
        self.emit = emit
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
        outgoing.removeAll()
        playbackFrames = 0
        heldBlocks = []
        heldFrames = 0
        prefilling = true
        holdToken += 1
        emit = nil
    }

    func setMuted(_ value: Bool) {
        muted = value
        if value { outgoing.removeAll() }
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
        outgoing.append(pcm)
        while outgoing.count >= Self.packetBytes {
            emit?(Self.wire(Data(outgoing.prefix(Self.packetBytes))))
            outgoing.removeFirst(Self.packetBytes)
        }
    }

    static func wire(_ pcm: Data, rate sampleRate: Int = VoiceV4Audio.rate) -> Data {
        var rate = UInt32(sampleRate).littleEndian
        var payload = Data("BPCM".utf8)
        withUnsafeBytes(of: &rate) { payload.append(contentsOf: $0) }
        payload.append(pcm)
        return payload
    }
}
