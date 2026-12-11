import Foundation

struct BeamioVoiceRxReorderBuffer {
    struct Frame {
        let sequence: UInt32
        let payload: Data
    }

    private struct Slot {
        let payload: Data
        let arrivedAtMs: Int64
    }

    static let windowFramesDefault = 8
    static let windowFramesMax = 12
    static let defaultHoldMs: Int64 = 640

    private(set) var nextSequence: UInt64?
    private(set) var highestSequence: UInt64?
    private(set) var skippedByWindow = 0
    private(set) var skippedByTimeout = 0
    private(set) var released = 0
    private(set) var duplicates = 0
    private(set) var lateBeyondWindow = 0
    private var held: [UInt64: Slot] = [:]
    private var fillers = Set<UInt64>()

    let windowN: Int
    let maxAhead: Int
    let holdMs: Int64

    init(windowN: Int = Self.windowFramesDefault, maxAhead: Int = Self.windowFramesMax,
         holdMs: Int64 = Self.defaultHoldMs) {
        self.windowN = min(Self.windowFramesMax, max(1, windowN))
        self.maxAhead = min(Self.windowFramesMax, max(self.windowN, maxAhead))
        self.holdMs = max(0, holdMs)
    }

    var skippedHoles: Int { skippedByWindow + skippedByTimeout }
    var heldCount: Int { held.count }

    func nextHoldDeadlineMs() -> Int64? { held.values.map(\.arrivedAtMs).min().map { $0 + holdMs } }

    mutating func reset() {
        nextSequence = nil
        highestSequence = nil
        held.removeAll()
        fillers.removeAll()
        skippedByWindow = 0
        skippedByTimeout = 0
        released = 0
        duplicates = 0
        lateBeyondWindow = 0
    }

    @discardableResult mutating func accept(sequence: UInt32, payload: Data, nowMs: Int64) -> [Frame] {
        insert(sequence: UInt64(sequence), payload: payload, nowMs: nowMs)
    }

    @discardableResult mutating func markNonAudio(sequence: UInt32) -> [Frame] {
        let value = UInt64(sequence)
        if nextSequence == nil { nextSequence = value }
        guard let nextSequence else { return [] }
        if value < nextSequence { lateBeyondWindow += 1; return [] }
        if held[value] != nil || fillers.contains(value) { duplicates += 1; return [] }
        fillers.insert(value)
        highestSequence = max(highestSequence ?? value, value)
        var output: [Frame] = []
        drain(into: &output)
        forceWindowSkips(into: &output)
        return output
    }

    @discardableResult mutating func onHoldTimeout(nowMs: Int64) -> [Frame] {
        guard let deadline = nextHoldDeadlineMs(), nowMs >= deadline,
              let nextSequence, let firstHeld = held.keys.min(), firstHeld > nextSequence else {
            return []
        }
        let fillersInGap = fillers.filter { $0 >= nextSequence && $0 < firstHeld }.count
        skippedByTimeout += max(0, Int(firstHeld - nextSequence) - fillersInGap)
        fillers = fillers.filter { $0 < nextSequence || $0 >= firstHeld }
        self.nextSequence = firstHeld
        var output: [Frame] = []
        drain(into: &output)
        forceWindowSkips(into: &output)
        return output
    }

    private mutating func insert(sequence: UInt64, payload: Data, nowMs: Int64) -> [Frame] {
        if nextSequence == nil { nextSequence = sequence }
        guard let nextSequence else { return [] }
        if sequence < nextSequence { lateBeyondWindow += 1; return [] }
        if held[sequence] != nil || fillers.contains(sequence) { duplicates += 1; return [] }
        held[sequence] = Slot(payload: payload, arrivedAtMs: nowMs)
        highestSequence = max(highestSequence ?? sequence, sequence)
        var output: [Frame] = []
        drain(into: &output)
        forceWindowSkips(into: &output)
        return output
    }

    private mutating func drain(into output: inout [Frame]) {
        while let nextSequence {
            if fillers.remove(nextSequence) != nil {
                self.nextSequence = nextSequence + 1
                continue
            }
            guard let slot = held.removeValue(forKey: nextSequence) else { return }
            output.append(Frame(sequence: UInt32(truncatingIfNeeded: nextSequence), payload: slot.payload))
            released += 1
            self.nextSequence = nextSequence + 1
        }
    }

    private mutating func forceWindowSkips(into output: inout [Frame]) {
        while let nextSequence, !held.isEmpty || !fillers.isEmpty {
            let high = max(highestSequence ?? 0, max(held.keys.max() ?? 0, fillers.max() ?? 0))
            let ahead = high - nextSequence
            guard ahead >= UInt64(windowN) || ahead >= UInt64(maxAhead) else { return }
            let minHeld = min(held.keys.min() ?? UInt64.max, fillers.min() ?? UInt64.max)
            guard minHeld != UInt64.max else { return }
            if minHeld <= nextSequence { drain(into: &output); continue }
            let target = min(high - UInt64(windowN) + 1, minHeld)
            guard target > nextSequence else { return }
            let fillerCount = fillers.filter { $0 >= nextSequence && $0 < target }.count
            skippedByWindow += max(0, Int(target - nextSequence) - fillerCount)
            fillers = fillers.filter { $0 < nextSequence || $0 >= target }
            self.nextSequence = target
            drain(into: &output)
        }
    }
}

@MainActor
final class VoiceV4AudioReorderQueue {
    private var buffer: BeamioVoiceRxReorderBuffer
    private let clockMs: () -> Int64
    private let onReleased: ([BeamioVoiceRxReorderBuffer.Frame]) -> Void
    private var timer: DispatchSourceTimer?
    private(set) var armedDeadlineMs: Int64?
    private var closed = false

    init(buffer: BeamioVoiceRxReorderBuffer = BeamioVoiceRxReorderBuffer(),
         clockMs: @escaping () -> Int64 = {
            Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000)
         },
         onReleased: @escaping ([BeamioVoiceRxReorderBuffer.Frame]) -> Void) {
        self.buffer = buffer
        self.clockMs = clockMs
        self.onReleased = onReleased
    }

    var skippedByWindow: Int { buffer.skippedByWindow }
    var skippedByTimeout: Int { buffer.skippedByTimeout }
    var skippedHoles: Int { buffer.skippedHoles }
    var hasArmedTimer: Bool { timer != nil }
    var isClosed: Bool { closed }

    func accept(sequence: UInt32, payload: Data) {
        guard !closed else { return }
        emit(buffer.accept(sequence: sequence, payload: payload, nowMs: clockMs()))
        alignTimer()
    }

    func markNonAudio(sequence: UInt32) {
        guard !closed else { return }
        emit(buffer.markNonAudio(sequence: sequence))
        alignTimer()
    }

    func close() {
        guard !closed else { return }
        closed = true
        timer?.setEventHandler {}
        timer?.cancel()
        timer = nil
        armedDeadlineMs = nil
        buffer.reset()
    }

    private func onTimeout() {
        guard !closed else { return }
        timer?.setEventHandler {}
        timer?.cancel()
        timer = nil
        armedDeadlineMs = nil
        emit(buffer.onHoldTimeout(nowMs: clockMs()))
        alignTimer()
    }

    private func emit(_ frames: [BeamioVoiceRxReorderBuffer.Frame]) {
        if !frames.isEmpty { onReleased(frames) }
    }

    private func alignTimer() {
        timer?.setEventHandler {}
        timer?.cancel()
        timer = nil
        armedDeadlineMs = nil
        guard !closed, let deadline = buffer.nextHoldDeadlineMs() else { return }
        let delay = max(0, deadline - clockMs())
        armedDeadlineMs = deadline
        let timer = DispatchSource.makeTimerSource(queue: .main)
        self.timer = timer
        timer.schedule(deadline: .now() + .milliseconds(Int(delay)))
        timer.setEventHandler { [weak self] in self?.onTimeout() }
        timer.resume()
    }
}
