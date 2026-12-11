import Foundation
import Testing
@testable import CashTrees_iOS

@MainActor
@Suite(.serialized)
struct VoiceV4CallRuntimeReorderTests {
    @Test func audioSequenceWaitsForAdmittedNonAudioSequence() {
        var now: Int64 = 10_000
        var released: [UInt32] = []
        let queue = VoiceV4AudioReorderQueue(
            buffer: BeamioVoiceRxReorderBuffer(windowN: 8, maxAhead: 12, holdMs: 640),
            clockMs: { now },
            onReleased: { released.append(contentsOf: $0.map(\.sequence)) })

        queue.accept(sequence: 20, payload: Data([20]))
        queue.accept(sequence: 22, payload: Data([22]))
        #expect(released == [20])
        queue.markNonAudio(sequence: 21)
        #expect(released == [20, 22])
        #expect(queue.skippedHoles == 0)
        queue.close()
        now += 1_000
        queue.accept(sequence: 23, payload: Data([23]))
        queue.markNonAudio(sequence: 24)
        queue.accept(sequence: 25, payload: Data([25]))
        queue.accept(sequence: 27, payload: Data([27]))
        #expect(released == [20, 22])
        #expect(queue.isClosed)
        #expect(!queue.hasArmedTimer)
    }

    @Test func audioHoldTimeoutReleasesTheNextArrivedFrame() async {
        var released: [UInt32] = []
        let queue = VoiceV4AudioReorderQueue(
            buffer: BeamioVoiceRxReorderBuffer(windowN: 8, maxAhead: 12, holdMs: 640),
            onReleased: { released.append(contentsOf: $0.map(\.sequence)) })

        queue.accept(sequence: 30, payload: Data([30]))
        queue.accept(sequence: 32, payload: Data([32]))
        #expect(released == [30])
        for _ in 0..<20 where released.count < 2 {
            try? await Task.sleep(for: .milliseconds(50))
        }
        #expect(released == [30, 32])
        #expect(queue.skippedByTimeout == 1)
        queue.close()
    }
}
