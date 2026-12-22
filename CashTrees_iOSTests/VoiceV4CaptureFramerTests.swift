import Foundation
import Testing
@testable import CashTrees_iOS

/// Virtual clock for the capture framer: wake-ups booked through it run in time order when the test advances time.
@MainActor
final class CaptureTestClock {
    var ms: UInt64 = 0
    private var pending: [(at: UInt64, work: () -> Void)] = []

    func booked(_ delayMs: Int, _ work: @escaping () -> Void) {
        pending.append((ms + UInt64(delayMs), work))
    }

    /// Runs the wake-ups due up to `t` in time order, then leaves the clock at `t`.
    func run(until t: UInt64) {
        while let i = pending.indices.min(by: { pending[$0].at < pending[$1].at }), pending[i].at <= t {
            let item = pending.remove(at: i)
            ms = item.at
            item.work()
        }
        ms = t
    }
}

/// Wires a `VoiceV4CaptureFramer` to the virtual clock and records every packet with its emit time.
@MainActor
final class CaptureTestHarness {
    let clock = CaptureTestClock()
    let framer: VoiceV4CaptureFramer
    var opus = false
    private(set) var emits: [(at: UInt64, bytes: Data)] = []

    init() {
        let c = clock
        framer = VoiceV4CaptureFramer(nowMs: { c.ms }, wake: { ms, work in c.booked(ms, work) })
        framer.opusActive = { [unowned self] in self.opus }
        framer.emit = { [unowned self] data in self.emits.append((self.clock.ms, data)) }
    }

    var emitTimes: [UInt64] { emits.map(\.at) }
    var emittedBytes: Data { emits.reduce(into: Data()) { $0.append($1.bytes) } }
}

/// H45 §切帧：captured audio is cut into 1920-byte Opus frames paced 60 ms apart, BPCM keeps 5120-byte packets,
/// and no sample is lost, duplicated or reordered.
@MainActor
@Suite struct VoiceV4CaptureFramerTests {
    private func bytes(_ count: Int, from start: Int = 0) -> Data {
        Data((start..<(start + count)).map { UInt8($0 & 0xFF) })
    }

    @Test func bpcmPacketsLeaveWhenFullAndKeepTheRemainder() {
        let h = CaptureTestHarness()
        h.framer.append(bytes(2_560))
        #expect(h.emits.isEmpty)
        h.framer.append(bytes(2_560, from: 2_560))
        #expect(h.emits.count == 1)
        #expect(h.emits.first?.bytes.count == 5_120)
        #expect(h.framer.buffered.isEmpty)
        h.framer.append(bytes(3_000, from: 5_120))
        #expect(h.emits.count == 1)
        #expect(h.framer.buffered.count == 3_000)
    }

    /// Reference sequence from the seam notes: 3200 bytes every 100 ms while Opus is active.
    @Test func opusFramesFollowTheSixtyMsScheduleWithTheReferenceStart() {
        let h = CaptureTestHarness()
        h.opus = true
        var appended = Data()
        for t in 0...1_000 {
            h.clock.run(until: UInt64(t))
            if t % 100 == 0 && t < 1_000 {
                let chunk = bytes(3_200, from: appended.count)
                appended.append(chunk)
                h.framer.append(chunk)
            }
        }
        #expect(Array(h.emitTimes.prefix(11)) == [0, 100, 160, 220, 280, 340, 400, 460, 520, 580, 640])
        #expect(h.emits.allSatisfy { $0.bytes.count == 1_920 })
        #expect(h.emittedBytes + h.framer.buffered == appended)
    }

    /// Three whole frames waiting: the next frames follow at the 40 ms catch-up spacing, and the backlog drains
    /// instead of staying at three frames.
    @Test func backlogDrainsAtCatchUpSpacing() {
        let h = CaptureTestHarness()
        h.opus = true
        h.framer.append(bytes(5_760))
        #expect(h.emitTimes == [0])
        for t in stride(from: 0, through: 400, by: 1) {
            h.clock.run(until: UInt64(t))
            if t > 0 && t % 60 == 0 { h.framer.append(bytes(1_920, from: 5_760 + t * 10)) }
        }
        h.clock.run(until: 400)
        #expect(h.emitTimes.count >= 2)
        #expect(h.emitTimes[1] - h.emitTimes[0] == 40)
        #expect(h.framer.buffered.count <= 2 * 1_920)
    }

    /// More than three frames waiting are sent at once, so the added delay stays bounded: 19200 bytes at time 0
    /// leave seven frames immediately and three frames remain.
    @Test func overflowAboveThreeFramesIsSentAtOnce() {
        let h = CaptureTestHarness()
        h.opus = true
        h.framer.append(bytes(10 * 1_920))
        #expect(h.emits.count == 7)
        #expect(h.emits.allSatisfy { $0.at == 0 && $0.bytes.count == 1_920 })
        #expect(h.framer.buffered.count == 3 * 1_920)
    }

    /// A remainder stays in the same buffer across a BPCM -> Opus -> BPCM switch.
    @Test func modeSwitchKeepsTheRemainderAndCutsWholeFramesOnly() {
        let h = CaptureTestHarness()
        h.framer.append(bytes(3_000))
        #expect(h.emits.isEmpty)
        h.opus = true
        h.framer.append(Data())
        #expect(h.emits.map(\.bytes.count) == [1_920])
        h.opus = false
        h.framer.append(bytes(4_000, from: 3_000))
        #expect(h.emits.count == 1)
        h.framer.append(bytes(100, from: 7_000))
        #expect(h.emits.map(\.bytes.count) == [1_920, 5_120])
        #expect(h.emittedBytes + h.framer.buffered == bytes(7_100))
    }

    /// Mute, stop and hang-up call reset: a wake-up booked before it does nothing, and nothing is sent after it.
    @Test func resetCancelsTheBookedWakeAndDropsTheRemainder() {
        let h = CaptureTestHarness()
        h.opus = true
        h.framer.append(bytes(1_920))
        #expect(h.emitTimes == [0])
        h.clock.run(until: 10)
        h.framer.append(bytes(1_920, from: 1_920))
        h.framer.reset()
        h.clock.run(until: 500)
        #expect(h.emitTimes == [0])
        #expect(h.framer.buffered.isEmpty)
    }

    /// A packet emitted that calls reset stops the cutting loop at once.
    @Test func resetInsideEmitStopsTheCutLoop() {
        let h = CaptureTestHarness()
        var count = 0
        h.framer.emit = { [unowned h] _ in
            count += 1
            h.framer.reset()
        }
        h.framer.append(bytes(3 * 5_120))
        #expect(count == 1)
        #expect(h.framer.buffered.isEmpty)
    }
}
