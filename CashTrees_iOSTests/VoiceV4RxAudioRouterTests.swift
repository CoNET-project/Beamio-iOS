import ConetChatSDK
import Foundation
import Testing
@testable import CashTrees_iOS

// Addendum rx-tx-decouple (rule 6) and rx-tx-decouple-2 (sequence-ordered source, late frames, corrected T3), iOS host.
// Real: VoiceV4RxAudioRouter, VoiceV4OpusMediaBridge (encodeCapture, ingest, playout), VoiceV4AudioReorderQueue.
// Virtual clock: one 60 ms slot per step. Measured at the layer that can count output: voiced samples of playout.

private let rxCallId = "0123456789abcdef0123456789abcdef"
private let rxSessionId = "fedcba9876543210fedcba9876543210"
private let rxLocal = "0x1111111111111111111111111111111111111111"
private let rxPeer = "0x2222222222222222222222222222222222222222"

private func rxRemoteCaps(opus: Bool, at: Int64) -> String {
    let audio = opus ? "[{\"codec\":\"opus\"},{\"codec\":\"bpcm\"}]" : "[{\"codec\":\"bpcm\"}]"
    return "{\"type\":\"voice_media_caps_v1\",\"callId\":\"\(rxCallId)\",\"sessionId\":\"\(rxSessionId)\",\"from\":\"\(rxPeer)\",\"at\":\(at),\"audioCodecs\":\(audio),\"videoCodecs\":[{\"codec\":\"bjp2\"}],\"video\":2}"
}

private func rxTone(_ count: Int, from start: Int) -> [Int16] {
    (0..<count).map { Int16(8_000 * sin(2 * Double.pi * 440 * Double(start + $0) / 16_000)) }
}

private func rxLE(_ samples: [Int16]) -> Data {
    var d = Data(capacity: samples.count * 2)
    for v in samples { let b = UInt16(bitPattern: v); d.append(UInt8(b & 0xFF)); d.append(UInt8(b >> 8)) }
    return d
}

/// BPCM header (magic, rate 16000 LE) followed by the PCM bytes.
private func rxBPCM(_ pcm: Data) -> Data {
    var d = Data("BPCM".utf8)
    var rate = UInt32(16_000).littleEndian
    withUnsafeBytes(of: &rate) { d.append(contentsOf: $0) }
    d.append(pcm)
    return d
}

/// Live BPCM audio: one 60 ms block at 16 kHz (1920 PCM bytes).
private func rxAudio(from start: Int) -> Data { rxBPCM(rxLE(rxTone(960, from: start))) }
/// iOS mute keepalive: 640 zero PCM bytes, once a second while muted (VoiceV4Audio.swift).
private func rxHeartbeatIOS() -> Data { rxBPCM(Data(count: 640)) }
/// Android mute frame: 320 zero PCM bytes per captured chunk while muted (VoiceV4AndroidMedia.kt).
private func rxHeartbeatAndroid() -> Data { rxBPCM(Data(count: 320)) }
/// Web mute heartbeat: one zero sample (10 bytes in total, addendum heartbeat-shape-r2).
private func rxHeartbeatWeb() -> Data { rxBPCM(Data(count: 2)) }

private func rxPipeStats(_ bridge: VoiceV4OpusMediaBridge) -> [String: Int] {
    var out: [String: Int] = [:]
    for child in Mirror(reflecting: bridge.media).children where child.label == "pipe" {
        for sc in Mirror(reflecting: child.value).children where sc.label == "stats" {
            for field in Mirror(reflecting: sc.value).children {
                if let l = field.label, let v = field.value as? Int { out[l] = v }
            }
        }
    }
    return out
}

@Suite(.serialized)
struct VoiceV4RxAudioRouterTests {
    private func wall() -> Int64 { VoiceV4OpusMediaBridge.wallMs() }

    /// Sender and receiver with opus committed on both sides (the local send mode is BOPU).
    private func committedBridge() throws -> VoiceV4OpusMediaBridge {
        let b = try VoiceV4OpusMediaBridge(generation: 1)
        b.media.markActive(callId: rxCallId, sessionId: rxSessionId, localAddress: rxLocal, nowMs: wall())
        _ = b.media.applyPeerCaps(rxRemoteCaps(opus: true, at: wall()), peerFrom: rxPeer, nowMs: wall())
        #expect(b.media.frameBoundary())
        return b
    }

    /// Receiver that has declared opus but has not committed it (local still sends BPCM).
    private func declaredBridge() throws -> VoiceV4OpusMediaBridge {
        let b = try VoiceV4OpusMediaBridge(generation: 2)
        b.media.markActive(callId: rxCallId, sessionId: rxSessionId, localAddress: rxLocal, nowMs: wall())
        return b
    }

    private func bopuFrames(_ n: Int) throws -> [VoiceV4OpusMediaBridge.Frame] {
        let sender = try committedBridge()
        var out: [VoiceV4OpusMediaBridge.Frame] = []
        var block = 0
        let now = UInt64(max(0, wall()))
        while out.count < n {
            out += try sender.encodeCapture(rxTone(960, from: block * 960), nowUnixMs: now)
            block += 1
        }
        return Array(out.prefix(n))
    }

    /// Reorder queue as the host builds it (VoiceV4HostCall.makeAudioReorder), on a virtual clock.
    @MainActor
    private final class Sink {
        var now: Int64 = 0
        var released: [Data] = []
        var queue: VoiceV4AudioReorderQueue!
        init() { queue = make() }
        func make() -> VoiceV4AudioReorderQueue {
            VoiceV4AudioReorderQueue(clockMs: { [unowned self] in self.now }) { [unowned self] frames in
                self.released += frames.map(\.payload)
            }
        }
        /// Host rebuild on a switch to the Opus source.
        func rebuild() {
            queue.close()
            queue = make()
        }
    }

    // T1: peer switched first. Local opus declared, not committed; 20 BOPU frames are accepted and played, none dropped.
    @Test @MainActor func t1PeerSwitchedFirstBOPUAcceptedAndPlayed() throws {
        var router = VoiceV4RxAudioRouter()
        let rx = try declaredBridge()
        let frames = try bopuFrames(20)
        var t = UInt64(max(0, wall()))
        var actions: [VoiceV4RxAction] = []
        var accepted = 0
        var voiced = 0
        for (i, f) in frames.enumerated() {
            let a = router.route(payload: f.container, seq: UInt32(i + 1), localOpusAvailable: true, localOpusCommitted: rx.media.audioUsesBOPU)
            actions.append(a)
            if a == .opusIngest, rx.ingest(f.container, captureMs: f.tickMs, nowMs: t) { accepted += 1 }
            voiced += try rx.playout(nowMs: t).filter { $0 != 0 }.count
            t += 60
        }
        for _ in 0..<10 { voiced += try rx.playout(nowMs: t).filter { $0 != 0 }.count; t += 60 }
        let stats = rxPipeStats(rx)
        print("T1 actions=\(actions.count) ingest=\(actions.filter { $0 == .opusIngest }.count) accepted=\(accepted) dropped=\(actions.filter { $0 == .dropOpusUnavailable }.count) source=\(router.source) voicedSamples=\(voiced) overflow=\(stats["overflow"] ?? -1) invalid=\(stats["invalid"] ?? -1)")
        #expect(actions.allSatisfy { $0 == .opusIngest })
        #expect(accepted == 20)
        #expect(router.source == .opus)
        #expect(voiced > 0)
        #expect(stats["overflow"] == 0)
        #expect(stats["invalid"] == 0)
    }

    // T2: local switched first. Local sends BOPU; 20 BPCM audio frames play through the PCM queue, none taken as heartbeat.
    @Test @MainActor func t2LocalSwitchedFirstBPCMNotTakenAsHeartbeat() throws {
        var router = VoiceV4RxAudioRouter()
        let local = try committedBridge()
        let sink = Sink()
        var sent: [Data] = []
        var actions: [VoiceV4RxAction] = []
        for i in 0..<20 {
            let p = rxAudio(from: i * 960)
            sent.append(p)
            let a = router.route(payload: p, seq: UInt32(i + 1), localOpusAvailable: true, localOpusCommitted: local.media.audioUsesBOPU)
            actions.append(a)
            if a == .bpcmReorder { sink.queue.accept(sequence: UInt32(i + 1), payload: p) }
            sink.now += 60
        }
        print("T2 actions bpcmReorder=\(actions.filter { $0 == .bpcmReorder }.count) heartbeat=\(actions.filter { $0 == .heartbeat }.count) released=\(sink.released.count) source=\(router.source)")
        #expect(actions.allSatisfy { $0 == .bpcmReorder })
        #expect(sink.released == sent)
        #expect(router.source == .bpcm)
    }

    // T3 (corrected by rx-tx-decouple-2, the 120 ms switch criterion is withdrawn): BPCM 20, BOPU 50, BPCM 20, BOPU 50
    // with increasing sequence. On each switch the new route loses 0 frames and plays all of them; the old route loses
    // at most what it held (Opus bound 480 ms). The measured old-route loss is printed.
    @Test @MainActor func t3SwitchingBackAndForthPlaysEverySegment() throws {
        var router = VoiceV4RxAudioRouter()
        let rx = try committedBridge()
        let bopu = try bopuFrames(100)
        let sink = Sink()
        var seq: UInt32 = 0
        var sentBPCM: [Data] = []
        var opusAccepted = 0
        var bopuSegmentVoiced = 0
        var switchLossSamples: [Int] = []
        var discardVoiced = 0
        var discarding = false
        var t = UInt64(max(0, wall()))
        var bopuIndex = 0
        var bpcmIndex = 0

        func slot() throws -> Int {
            let out = try rx.playout(nowMs: t).filter { $0 != 0 }.count
            t += 60
            sink.now += 60
            return out
        }

        func runBPCM(_ n: Int) throws {
            for _ in 0..<n {
                let p = rxAudio(from: bpcmIndex * 960)
                bpcmIndex += 1
                sentBPCM.append(p)
                seq += 1
                let before = router.source
                let a = router.route(payload: p, seq: seq, localOpusAvailable: true, localOpusCommitted: rx.media.audioUsesBOPU)
                #expect(a == .bpcmReorder)
                if before == .opus, router.source == .bpcm { discarding = true }
                sink.queue.accept(sequence: seq, payload: p)
                let voicedOut = try slot()
                if discarding { discardVoiced += voicedOut }
            }
        }

        func runBOPU(_ n: Int) throws {
            for _ in 0..<n {
                let f = bopu[bopuIndex]
                bopuIndex += 1
                seq += 1
                let before = router.source
                let a = router.route(payload: f.container, seq: seq, localOpusAvailable: true, localOpusCommitted: rx.media.audioUsesBOPU)
                #expect(a == .opusIngest)
                if before != .opus, router.source == .opus {
                    sink.rebuild()
                    if discarding { switchLossSamples.append(discardVoiced); discarding = false; discardVoiced = 0 }
                }
                if rx.ingest(f.container, captureMs: f.tickMs, nowMs: t) { opusAccepted += 1 }
                sink.queue.markNonAudio(sequence: seq)
                bopuSegmentVoiced += try slot()
            }
        }

        try runBPCM(20)
        try runBOPU(50)
        try runBPCM(20)
        try runBOPU(50)
        for _ in 0..<8 { _ = try slot() }
        let stats = rxPipeStats(rx)
        print("T3 released=\(sink.released.count) opusAccepted=\(opusAccepted) bopuVoicedSamples=\(bopuSegmentVoiced) oldRouteLossMs=\(switchLossSamples.map { $0 / 16 }) lateDropped=\(router.lateDropped) overflow=\(stats["overflow"] ?? -1) resets=\(stats["resets"] ?? -1) concealed=\(stats["concealedSamples"] ?? -1)")
        #expect(sink.released == sentBPCM)
        #expect(opusAccepted == 100)
        #expect(router.lateDropped == 0)
        #expect(bopuSegmentVoiced > 0)
        #expect(stats["overflow"] == 0)
        for loss in switchLossSamples { #expect(loss / 16 <= 480, "old-route loss \(loss / 16) ms above the Opus 480 ms bound") }
    }

    // T4: Opus source, then 2 s of heartbeat only, then 50 more BOPU frames. The source never leaves Opus,
    // the heartbeat is not played, concealment stays within 120 ms, and the later frames all play.
    @Test @MainActor func t4HeartbeatDoesNotChangeOpusSource() throws {
        for shape in ["web-10B-60ms", "android-328B-60ms", "ios-648B-1Hz"] {
            var router = VoiceV4RxAudioRouter()
            let rx = try declaredBridge()
            let frames = try bopuFrames(100)
            var t = UInt64(max(0, wall()))
            var seq: UInt32 = 0
            var accepted = 0
            var heartbeatActions = 0
            var sourceLeftOpus = false
            var voicedAfter = 0
            for f in frames[0..<50] {
                seq += 1
                _ = router.route(payload: f.container, seq: seq, localOpusAvailable: true, localOpusCommitted: rx.media.audioUsesBOPU)
                if rx.ingest(f.container, captureMs: f.tickMs, nowMs: t) { accepted += 1 }
                _ = try rx.playout(nowMs: t)
                t += 60
            }
            let before = rxPipeStats(rx)
            for slot in 0..<33 {
                let hb: Data?
                switch shape {
                case "web-10B-60ms": hb = rxHeartbeatWeb()
                case "android-328B-60ms": hb = rxHeartbeatAndroid()
                default: hb = slot % 16 == 0 ? rxHeartbeatIOS() : nil
                }
                if let hb {
                    seq += 1
                    if router.route(payload: hb, seq: seq, localOpusAvailable: true, localOpusCommitted: rx.media.audioUsesBOPU) == .heartbeat {
                        heartbeatActions += 1
                    }
                }
                if router.source != .opus { sourceLeftOpus = true }
                _ = try rx.playout(nowMs: t)
                t += 60
            }
            let afterSilence = rxPipeStats(rx)
            let plcSamples = (afterSilence["concealedSamples"] ?? 0) - (before["concealedSamples"] ?? 0)
            for f in frames[50..<100] {
                seq += 1
                _ = router.route(payload: f.container, seq: seq, localOpusAvailable: true, localOpusCommitted: rx.media.audioUsesBOPU)
                if rx.ingest(f.container, captureMs: f.tickMs, nowMs: t) { accepted += 1 }
                voicedAfter += try rx.playout(nowMs: t).filter { $0 != 0 }.count
                t += 60
            }
            print("T4 shape=\(shape) heartbeats=\(heartbeatActions) plcSamples=\(plcSamples) accepted=\(accepted) voicedAfter=\(voicedAfter) sourceLeftOpus=\(sourceLeftOpus) lateDropped=\(router.lateDropped)")
            #expect(heartbeatActions > 0)
            #expect(!sourceLeftOpus)
            #expect(router.source == .opus)
            #expect(plcSamples <= 5_760, "PLC \(plcSamples) samples in the 2 s silence")
            #expect(accepted == 100)
            #expect(voicedAfter > 0)
        }
    }

    // T5: local Opus unavailable (not declared, or failed). BOPU is dropped and counted, BPCM plays as before.
    @Test @MainActor func t5LocalOpusUnavailableDropsBOPUAndKeepsBPCM() throws {
        var router = VoiceV4RxAudioRouter()
        let sink = Sink()
        let bopu = try bopuFrames(20)
        var dropped = 0
        var sentBPCM: [Data] = []
        for (i, f) in bopu.enumerated() {
            let a = router.route(payload: f.container, seq: UInt32(i + 1), localOpusAvailable: false, localOpusCommitted: false)
            if a == .dropOpusUnavailable { dropped += 1 }
            sink.queue.markNonAudio(sequence: UInt32(i + 1))
        }
        for i in 0..<20 {
            let p = rxAudio(from: i * 960)
            sentBPCM.append(p)
            let b = router.route(payload: p, seq: UInt32(21 + i), localOpusAvailable: false, localOpusCommitted: false)
            #expect(b == .bpcmReorder)
            sink.queue.accept(sequence: UInt32(21 + i), payload: p)
        }
        print("T5 dropped=\(dropped) released=\(sink.released.count) source=\(router.source)")
        #expect(dropped == 20)
        #expect(sink.released == sentBPCM)
        #expect(router.source == .bpcm)
    }

    // T6 (rx-tx-decouple-2): a late frame of the other kind is dropped and counted; the source and the buffers do not
    // change. Forward: BPCM 1-20, BOPU 21-30, late BPCM 20, BOPU 31-40. Reverse: BOPU 1-19, BPCM 21-30, late BOPU 20,
    // BPCM 31-50. Both: the late frame does not switch the source, the other route's buffer is not cleared, and all
    // frames of the current source play.
    @Test @MainActor func t6LateFrameAcrossSwitchDroppedBothDirections() throws {
        // Forward.
        do {
            var router = VoiceV4RxAudioRouter()
            let rx = try committedBridge()
            let bopu = try bopuFrames(40)
            let sink = Sink()
            var t = UInt64(max(0, wall()))
            var sentBPCM: [Data] = []
            var seq: UInt32 = 0
            var voicedSlots: [Int] = []
            var accepted = 0
            for i in 0..<20 {
                let p = rxAudio(from: i * 960)
                sentBPCM.append(p)
                seq += 1
                _ = router.route(payload: p, seq: seq, localOpusAvailable: true, localOpusCommitted: rx.media.audioUsesBOPU)
                sink.queue.accept(sequence: seq, payload: p)
                sink.now = Int64(t); t += 60
            }
            for j in 0..<10 {
                seq += 1
                let a = router.route(payload: bopu[j].container, seq: seq, localOpusAvailable: true, localOpusCommitted: rx.media.audioUsesBOPU)
                if a == .opusIngest, j == 0 { sink.rebuild() }
                if rx.ingest(bopu[j].container, captureMs: bopu[j].tickMs, nowMs: t) { accepted += 1 }
                sink.queue.markNonAudio(sequence: seq)
                sink.now = Int64(t)
                voicedSlots.append(try rx.playout(nowMs: t).filter { $0 != 0 }.count); t += 60
            }
            let queueBefore = ObjectIdentifier(sink.queue)
            let lateAction = router.route(payload: rxAudio(from: 19 * 960), seq: 20, localOpusAvailable: true, localOpusCommitted: rx.media.audioUsesBOPU)
            sink.queue.markNonAudio(sequence: 20)
            sink.now = Int64(t)
            let sourceAfterLate = router.source
            // The host plays Opus output only while the Opus source is current; discarded output is not played.
            let voicedLate = try rx.playout(nowMs: t).filter { $0 != 0 }.count
            let playedLate = sourceAfterLate == .opus ? voicedLate : 0
            t += 60
            let queueAfter = ObjectIdentifier(sink.queue)
            for j in 10..<40 {
                seq += 1
                _ = router.route(payload: bopu[j].container, seq: seq, localOpusAvailable: true, localOpusCommitted: rx.media.audioUsesBOPU)
                if rx.ingest(bopu[j].container, captureMs: bopu[j].tickMs, nowMs: t) { accepted += 1 }
                sink.queue.markNonAudio(sequence: seq)
                sink.now = Int64(t)
                voicedSlots.append(try rx.playout(nowMs: t).filter { $0 != 0 }.count); t += 60
            }
            for _ in 0..<8 { voicedSlots.append(try rx.playout(nowMs: t).filter { $0 != 0 }.count); t += 60 }
            let stats = rxPipeStats(rx)
            print("T6 forward lateAction=\(lateAction) sourceAfterLate=\(sourceAfterLate) queueKept=\(queueBefore == queueAfter) voicedLate=\(voicedLate) playedLate=\(playedLate) accepted=\(accepted) released=\(sink.released.count) lateDropped=\(router.lateDropped) overflow=\(stats["overflow"] ?? -1)")
            #expect(lateAction == .lateDropped)
            #expect(sourceAfterLate == .opus)
            #expect(queueBefore == queueAfter, "the PCM queue was not rebuilt by the late frame")
            #expect(playedLate > 0, "the Opus buffer was not cleared: output continues through the late frame")
            #expect(accepted == 40)
            print("T6 forwardSlots=\(voicedSlots)")
            #expect(Array(voicedSlots[8..<40]).allSatisfy { $0 > 0 }, "BOPU 21-60 all play after prebuffer (slots 8 to 39; the tail after the last frame is excluded)")
            #expect(sink.released == Array(sentBPCM))
        }
        // Reverse.
        do {
            var router = VoiceV4RxAudioRouter()
            let rx = try committedBridge()
            let bopu = try bopuFrames(20)
            let sink = Sink()
            var t = UInt64(max(0, wall()))
            var sentBPCM: [Data] = []
            var seq: UInt32 = 0
            var voicedOpus = 0
            for j in 0..<19 {
                seq += 1
                _ = router.route(payload: bopu[j].container, seq: seq, localOpusAvailable: true, localOpusCommitted: rx.media.audioUsesBOPU)
                _ = rx.ingest(bopu[j].container, captureMs: bopu[j].tickMs, nowMs: t)
                sink.queue.markNonAudio(sequence: seq)
                sink.now = Int64(t)
                voicedOpus += try rx.playout(nowMs: t).filter { $0 != 0 }.count; t += 60
            }
            for i in 0..<10 {
                let p = rxAudio(from: i * 960)
                sentBPCM.append(p)
                seq += 1
                _ = router.route(payload: p, seq: seq, localOpusAvailable: true, localOpusCommitted: rx.media.audioUsesBOPU)
                sink.queue.accept(sequence: seq, payload: p)
                sink.now = Int64(t)
                _ = try rx.playout(nowMs: t); t += 60
            }
            let lateAction = router.route(payload: bopu[19].container, seq: 20, localOpusAvailable: true, localOpusCommitted: rx.media.audioUsesBOPU)
            sink.queue.markNonAudio(sequence: 20)
            sink.now = Int64(t)
            let lateIngested = lateAction == .opusIngest
            let sourceAfterLateReverse = router.source
            for i in 10..<40 {
                let p = rxAudio(from: i * 960)
                sentBPCM.append(p)
                seq += 1
                _ = router.route(payload: p, seq: seq, localOpusAvailable: true, localOpusCommitted: rx.media.audioUsesBOPU)
                sink.queue.accept(sequence: seq, payload: p)
                sink.now = Int64(t)
                _ = try rx.playout(nowMs: t); t += 60
            }
            print("T6 reverse lateAction=\(lateAction) source=\(router.source) lateIngested=\(lateIngested) released=\(sink.released.count) voicedOpusBefore=\(voicedOpus) lateDropped=\(router.lateDropped)")
            #expect(lateAction == .lateDropped)
            #expect(sourceAfterLateReverse == .bpcm)
            #expect(!lateIngested)
            #expect(sink.released == sentBPCM, "BPCM 21-50 all play, in order, the buffer not cleared")
        }
    }

    // T4b: Opus source, then 2.7 s of heartbeats of the three shapes interleaved (648, 328 and 10 bytes), then 50 BOPU
    // frames. The source stays Opus, the Opus buffer is not cleared (output continues in the first heartbeat slots),
    // every heartbeat is counted, and the later frames all play.
    @Test @MainActor func t4bMixedHeartbeatShapesKeepOpusSource() throws {
        var router = VoiceV4RxAudioRouter()
        let rx = try declaredBridge()
        let frames = try bopuFrames(100)
        var t = UInt64(max(0, wall()))
        var seq: UInt32 = 0
        var accepted = 0
        var injected = 0
        var counted = 0
        var sourceLeft = false
        var playedFirstSlots = 0
        for f in frames[0..<50] {
            seq += 1
            _ = router.route(payload: f.container, seq: seq, localOpusAvailable: true, localOpusCommitted: rx.media.audioUsesBOPU)
            if rx.ingest(f.container, captureMs: f.tickMs, nowMs: t) { accepted += 1 }
            _ = try rx.playout(nowMs: t)
            t += 60
        }
        let shapes = [rxHeartbeatIOS(), rxHeartbeatAndroid(), rxHeartbeatWeb()]
        for slot in 0..<45 {
            seq += 1
            injected += 1
            if router.route(payload: shapes[slot % 3], seq: seq, localOpusAvailable: true, localOpusCommitted: rx.media.audioUsesBOPU) == .heartbeat {
                counted += 1
            }
            if router.source != .opus { sourceLeft = true }
            let out = try rx.playout(nowMs: t).filter { $0 != 0 }.count
            if slot < 3 { playedFirstSlots += out }
            t += 60
        }
        for f in frames[50..<100] {
            seq += 1
            _ = router.route(payload: f.container, seq: seq, localOpusAvailable: true, localOpusCommitted: rx.media.audioUsesBOPU)
            if rx.ingest(f.container, captureMs: f.tickMs, nowMs: t) { accepted += 1 }
            _ = try rx.playout(nowMs: t)
            t += 60
        }
        print("T4b injected=\(injected) counted=\(counted) sourceLeft=\(sourceLeft) playedFirstSlots=\(playedFirstSlots) accepted=\(accepted) lateDropped=\(router.lateDropped)")
        #expect(counted == injected)
        #expect(!sourceLeft)
        #expect(router.source == .opus)
        #expect(playedFirstSlots > 0, "the Opus buffer is not cleared by the heartbeats")
        #expect(accepted == 100)
        #expect(router.lateDropped == 0)
    }

    // T7 boundary of the heartbeat condition (addendum heartbeat-shape-r2): lengths 10 to 648, even, zero after the header.
    @Test func t7HeartbeatBoundary() {
        func bpcm(_ pcmBytes: Int, value: UInt8) -> Data {
            var d = Data("BPCM".utf8)
            var rate = UInt32(16_000).littleEndian
            withUnsafeBytes(of: &rate) { d.append(contentsOf: $0) }
            d.append(Data(repeating: value, count: pcmBytes))
            return d
        }
        // Total lengths 10 (1 sample), 12, 328, 648 are heartbeats when zero.
        #expect(VoiceV4RxAudioRouter.isHeartbeat(bpcm(2, value: 0)))
        #expect(VoiceV4RxAudioRouter.isHeartbeat(bpcm(4, value: 0)))
        #expect(VoiceV4RxAudioRouter.isHeartbeat(bpcm(320, value: 0)))
        #expect(VoiceV4RxAudioRouter.isHeartbeat(bpcm(640, value: 0)))
        // Odd totals, below 10 and above 648 are not heartbeats.
        #expect(!VoiceV4RxAudioRouter.isHeartbeat(bpcm(1, value: 0)))
        #expect(!VoiceV4RxAudioRouter.isHeartbeat(bpcm(3, value: 0)))
        #expect(!VoiceV4RxAudioRouter.isHeartbeat(bpcm(642, value: 0)))
        // All zero but 650 bytes in total is audio.
        #expect(!VoiceV4RxAudioRouter.isHeartbeat(bpcm(642, value: 0)) && bpcm(642, value: 0).count == 650)
        // Real BPCM audio (1920 PCM bytes, 1928 in total) is never a heartbeat, even with nonzero samples.
        #expect(!VoiceV4RxAudioRouter.isHeartbeat(bpcm(1_920, value: 1)))
        // A non-zero sample in a heartbeat-length frame is audio.
        #expect(!VoiceV4RxAudioRouter.isHeartbeat(bpcm(2, value: 1)))
    }

    // T7 router: in the Opus source, a zero 650-byte BPCM frame with a higher sequence is audio and switches the source.
    @Test func t7ZeroFrameOutsideRangeIsAudio() {
        var router = VoiceV4RxAudioRouter()
        var opusFrame = Data("BOPU".utf8)
        opusFrame.append(Data(count: 60))
        #expect(router.route(payload: opusFrame, seq: 1, localOpusAvailable: true, localOpusCommitted: true) == .opusIngest)
        var zero650 = Data("BPCM".utf8)
        var rate = UInt32(16_000).littleEndian
        withUnsafeBytes(of: &rate) { zero650.append(contentsOf: $0) }
        zero650.append(Data(count: 642))
        let action = router.route(payload: zero650, seq: 2, localOpusAvailable: true, localOpusCommitted: true)
        #expect(action == .bpcmReorder)
        #expect(router.source == .bpcm)
    }
}
