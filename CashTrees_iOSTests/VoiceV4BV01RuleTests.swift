import XCTest
@testable import CashTrees_iOS

/// BV01 rules for the V4 path (r3b): receive routing, slot admission, all-or-nothing sealing, and the 8904-byte packet.
final class VoiceV4BV01RuleTests: XCTestCase {
    func testBV01MagicRoutesOnlyBV01Payloads() {
        XCTAssertTrue(VoiceV4VideoFrameRule.isBV01(Data([0x42, 0x56, 0x30, 0x31, 0x01])))
        XCTAssertFalse(VoiceV4VideoFrameRule.isBV01(Data([0xFF, 0xD8, 0xFF, 0xE0])), "JPEG stays on the JPEG path")
        XCTAssertFalse(VoiceV4VideoFrameRule.isBV01(Data([0x42, 0x56])), "a short payload is not BV01")
    }

    func testMayEncodeNeedsNegotiatedBV01AndAWholeFrame() {
        XCTAssertFalse(VoiceV4VideoFrameRule.mayEncode(videoUsesBV01: false, freeSlots: 4),
                       "no BV01 send without negotiated h264")
        XCTAssertFalse(VoiceV4VideoFrameRule.mayEncode(videoUsesBV01: true, freeSlots: 3),
                       "a partial frame is not admitted, so nothing is encoded")
        XCTAssertTrue(VoiceV4VideoFrameRule.mayEncode(videoUsesBV01: true, freeSlots: 4))
    }

    func testVideoSlotsTakeWholeFrameOrNothing() {
        let slots = VoiceV4VideoSlots(limit: 4)
        XCTAssertTrue(slots.reserve(4))
        XCTAssertFalse(slots.reserve(1))
        slots.release(4)
        XCTAssertTrue(slots.reserve(3))
        XCTAssertFalse(slots.reserve(2), "a refused reservation takes nothing")
        XCTAssertEqual(slots.free, 1)
    }

    func testSealAllKeepsEveryPacketOrNone() {
        let packets = [Data([1]), Data([2]), Data([3])]
        XCTAssertEqual(VoiceV4VideoFrameRule.sealAll(packets) { $0 }?.count, 3, "every packet of a frame is sent")
        var calls = 0
        let failed = VoiceV4VideoFrameRule.sealAll(packets) { _ -> Data? in
            calls += 1
            return calls == 2 ? nil : Data([0])
        }
        XCTAssertNil(failed, "one failed seal drops the whole frame")
    }

    /// The largest BV01 packet (8904 bytes) passes the V4 chunk length check; one byte more is refused.
    func testMaxBV01PacketPassesChunkLengthCheck() throws {
        let locator = Data(repeating: 0x11, count: 16)
        let key = Data(repeating: 0x22, count: 32)
        let wk = Data(repeating: 0x33, count: 32)
        func frame(_ size: Int) -> BeamioVoiceV4Chunk.Opened {
            BeamioVoiceV4Chunk.Opened(kind: 1, role: 0, flags: 0, seq: 1, captureMs: 1, frameId: 1, fragIdx: 0,
                                      fragCnt: 1, data: Data(repeating: 0x44, count: size))
        }
        XCTAssertNoThrow(try BeamioVoiceV4Chunk.seal(locator: locator, key: key, wk: wk, frame: frame(8_904)))
        XCTAssertThrowsError(try BeamioVoiceV4Chunk.seal(locator: locator, key: key, wk: wk, frame: frame(8_905)))
    }

    /// The keyframe request text reaches the send function only when the SDK returned one (r3c).
    func testForwardSendsTheSDKTextOnlyWhenPresent() {
        var sent: [String] = []
        VoiceV4BV01Control.forward("{\"type\":\"voice_video_pli_v1\"}") { sent.append($0) }
        VoiceV4BV01Control.forward(nil) { sent.append($0) }
        XCTAssertEqual(sent, ["{\"type\":\"voice_video_pli_v1\"}"])
    }
}
