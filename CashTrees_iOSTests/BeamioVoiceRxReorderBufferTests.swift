import Foundation
import Testing
@testable import CashTrees_iOS

@MainActor
@Suite(.serialized)
struct BeamioVoiceRxReorderBufferTests {
    @Test func a2_releasesAudioInSequenceAndSkipsControlSlots() {
        var buffer = BeamioVoiceRxReorderBuffer()
        #expect(buffer.accept(sequence: 10, payload: Data([10]), nowMs: 0).map(\.sequence) == [10])
        #expect(buffer.accept(sequence: 12, payload: Data([12]), nowMs: 1).isEmpty)
        #expect(buffer.markNonAudio(sequence: 11).map(\.sequence) == [12])
        #expect(buffer.nextSequence == 13)
    }

    @Test func a2_headGapChangeResetsHoldTimer() {
        var now: Int64 = 100
        let queue = VoiceV4AudioReorderQueue(clockMs: { now }) { _ in }
        queue.accept(sequence: 0, payload: Data([0]))
        queue.accept(sequence: 2, payload: Data([2]))
        #expect(queue.armedDeadlineMs == 740)

        now = 200
        queue.accept(sequence: 1, payload: Data([1]))
        #expect(queue.armedDeadlineMs == nil)

        now = 300
        queue.accept(sequence: 4, payload: Data([4]))
        #expect(queue.armedDeadlineMs == 940)
        queue.close()
    }

    @Test func a2_timeoutSkipsOnlyExpiredHeadGap() {
        var buffer = BeamioVoiceRxReorderBuffer()
        _ = buffer.accept(sequence: 0, payload: Data([0]), nowMs: 0)
        _ = buffer.accept(sequence: 2, payload: Data([2]), nowMs: 100)
        _ = buffer.accept(sequence: 4, payload: Data([4]), nowMs: 500)
        let firstRelease = buffer.onHoldTimeout(nowMs: 740)
        #expect(firstRelease.map(\.sequence) == [2])
        #expect(buffer.skippedByTimeout == 1)
        #expect(buffer.nextSequence == 3)
        #expect(buffer.nextHoldDeadlineMs() == 1_140)
        let secondRelease = buffer.onHoldTimeout(nowMs: 1_140)
        #expect(secondRelease.map(\.sequence) == [4])
        #expect(buffer.skippedByTimeout == 2)
    }

    @Test func a2_windowAndTimeoutCountersSplit() {
        var buffer = BeamioVoiceRxReorderBuffer()
        _ = buffer.accept(sequence: 0, payload: Data([0]), nowMs: 0)
        _ = buffer.accept(sequence: 2, payload: Data([2]), nowMs: 10)
        _ = buffer.accept(sequence: 10, payload: Data([10]), nowMs: 20)
        #expect(buffer.skippedByWindow > 0)
        #expect(buffer.skippedByTimeout == 0)
        let deadline = buffer.nextHoldDeadlineMs() ?? 0
        _ = buffer.onHoldTimeout(nowMs: deadline)
        #expect(buffer.skippedByTimeout > 0)
        #expect(buffer.skippedHoles == buffer.skippedByWindow + buffer.skippedByTimeout)
    }

    @Test func a2_windowDefaultsMatchContract() {
        let buffer = BeamioVoiceRxReorderBuffer()
        #expect(buffer.windowN == 8)
        #expect(buffer.maxAhead == 12)
        #expect(buffer.holdMs == 640)
    }
}
