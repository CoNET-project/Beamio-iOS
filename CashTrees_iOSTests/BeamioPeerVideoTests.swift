@testable import ConetChatSDK
import CoreVideo
import Foundation
import Security
import Testing
import UIKit
@testable import CashTrees_iOS

/// The late-frame rules on their own. The same cases as the Android and PWA gates.
struct BeamioPeerVideoGateTests {
    @Test func dropsFramesFromBeforeOffShowsLaterOnes() {
        var g = BeamioPeerVideoGate()
        let r1 = g.accept(frameMs: 1000)
        #expect(r1)
        let r2 = g.apply(enable: false, timestamp: 2000)
        #expect(r2)
        #expect(g.off)
        let r3 = g.accept(frameMs: 1900)
        #expect(!r3)
        let r4 = g.accept(frameMs: 2000)
        #expect(!r4)
        let r5 = g.accept(frameMs: 2600)
        #expect(r5)
        #expect(!g.off)
        let r6 = g.accept(frameMs: 1950)
        #expect(!r6)
    }

    @Test func repeatedOffAfterOnIsIgnored() {
        var g = BeamioPeerVideoGate()
        _ = g.apply(enable: false, timestamp: 2000)
        _ = g.apply(enable: true, timestamp: 3000)
        let r7 = g.apply(enable: false, timestamp: 2000)
        #expect(!r7)
        #expect(!g.off)
        var k = BeamioPeerVideoGate()
        _ = k.apply(enable: false, timestamp: 2000)
        let r8 = k.apply(enable: false, timestamp: 2000)
        #expect(r8)
        #expect(k.off)
        #expect(k.offAt == 2000)
    }

    @Test func framesWithoutTimeOnlyWhileOn() {
        var g = BeamioPeerVideoGate()
        let r9 = g.accept(frameMs: 0)
        #expect(r9)
        _ = g.apply(enable: false, timestamp: 2000)
        let r10 = g.accept(frameMs: 0)
        #expect(!r10)
        _ = g.apply(enable: true, timestamp: 3000)
        let r11 = g.accept(frameMs: 0)
        #expect(r11)
    }

    @Test func offRepeatTimes() {
        #expect(BeamioPeerVideoGate.offRepeatMs == [0, 1_500, 4_000])
    }
}

/// The peer camera switch and late pictures on a connected `VoiceV4HostCall`, fed with transport events.
@MainActor
@Suite(.serialized)
struct BeamioPeerVideoHostTests {
    private final class BundleToken {}

    /// BV01 pictures handed to the transport call, recorded on the encoder queue.
    nonisolated private final class BV01Log: @unchecked Sendable {
        private let lock = NSLock()
        private var sentTimes: [Int64] = []
        private var written: [UInt64] = []
        /// Send time given to the transport call, one per picture.
        var times: [Int64] { lock.lock(); defer { lock.unlock() }; return sentTimes }
        /// Capture time written into each packet header (8 bytes little endian at offset 16).
        var headerTimes: [UInt64] { lock.lock(); defer { lock.unlock() }; return written }
        func add(_ payloads: [Data], _ captureMs: Int64) {
            lock.lock()
            defer { lock.unlock() }
            sentTimes.append(captureMs)
            written += payloads.map { packet in
                [UInt8](packet)[16..<24].reversed().reduce(0) { $0 << 8 | UInt64($1) }
            }
        }
    }

    @MainActor private final class Screen {
        var states: [Bool] = []
        var pictures: [Data] = []
        var decoded = 0
        var sent: [String] = []
        /// Send times given to the BJPG transport call.
        var bjpg: [Int64] = []
        let bv01 = BV01Log()
        /// A frozen camera clock; nil uses the real one.
        var clockMs: Int64?
        var later: [(ms: Int, work: () -> Void)] = []

        func runLater() {
            let due = later
            later = []
            due.forEach { $0.work() }
        }

        var sentObjects: [[String: Any]] {
            sent.compactMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] }
        }
        var sentTypes: [String] { sentObjects.compactMap { $0["type"] as? String } }
    }

    private struct Ids {
        let callId: String
        let sessionId: String
        let peer: String
    }

    private static let callerKey = [UInt8](repeating: 0x11, count: 32)

    nonisolated private static func randomHex32() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    nonisolated private static func address(_ key: [UInt8]) -> String {
        BeamioNativeEthSigner.address(privateKey: key)!.lowercased()
    }

    /// Same construction as `freshCallerOffer` in VoiceV4PeerCancelAfterAnswerTests (private there). The offer is signed
    /// by the caller key, addressed to the callee, and valid for 120 s from `nowMs`.
    nonisolated private static func freshCallerOffer(to: String, nowMs: Int64, callId: String, sessionId: String,
                                                     key: [UInt8]) -> [String: Any] {
        let from = address(key)
        let expires = nowMs + 120_000
        let temp = "0x" + String(repeating: "d", count: 40)
        let armor: String = {
            if let url = Bundle(for: BundleToken.self).url(forResource: "offer-accept", withExtension: "json"),
               let root = try? JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any],
               let offer = root["offer"] as? [String: Any],
               let cv = offer["cv"] as? [String: Any],
               let a = cv["relayArmor"] as? String { return a }
            return ""
        }()
        func channel(_ role: String, sid: String) -> [String: Any] {
            var ch: [String: Any] = ["sid": sid, "key": "AAAA", "wk": "AAAA", "temp": temp, "tempPgpFpr": "",
                                     "relayArmor": armor]
            var auth: [String: Any] = ["from": from, "validUntil": expires]
            ch["auth"] = auth
            let canonical = BeamioVoiceV4.authCanonical(callId: callId, sessionId: sessionId, role: role, channel: ch)!
            auth["sig"] = BeamioNativeEthSigner.signEip191(privateKey: key, message: canonical)!
            ch["auth"] = auth
            return ch
        }
        var offer: [String: Any] = [
            "type": "voice_call_offer_v1", "proto": 4, "callId": callId, "sessionId": sessionId,
            "from": from, "to": to, "codec": "opus", "createdAt": nowMs, "expiresAt": expires,
            "timestamp": nowMs, "cv": channel("cv", sid: String(repeating: "3", count: 32)),
            "cV": channel("cV", sid: String(repeating: "4", count: 32)),
        ]
        let canonical = BeamioVoiceV4.offerCanonical(offer)!
        offer["sig"] = BeamioNativeEthSigner.signEip191(privateKey: key, message: canonical)!
        return offer
    }

    private func nowMs() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    /// Retains and answers a verified offer on the host. The transport is not opened.
    private func ring(_ host: VoiceV4HostCall) async throws -> Ids {
        let ids = Ids(callId: Self.randomHex32(), sessionId: Self.randomHex32(), peer: Self.address(Self.callerKey))
        let offer = Self.freshCallerOffer(to: VoiceV4FixtureGuardian.calleeEoa, nowMs: nowMs(),
                                          callId: ids.callId, sessionId: ids.sessionId, key: Self.callerKey)
        host.retainIncoming(offer)
        for _ in 0..<100 where !host.owns(callId: ids.callId, sessionId: ids.sessionId) {
            try await Task.sleep(for: .milliseconds(25))
        }
        try #require(host.owns(callId: ids.callId, sessionId: ids.sessionId))
        try #require(host.answered(callId: ids.callId, sessionId: ids.sessionId))
        return ids
    }

    private func withHost(_ body: (VoiceV4HostCall, Screen) async throws -> Void) async throws {
        let screen = Screen()
        let eoa = VoiceV4FixtureGuardian.calleeEoa
        try await VoiceHostPointerGate.run {
            let savedAccount = BeamioNativeAccountPointer.get()
            var system = VoiceV4HostCall.SystemIO(
                hasCall: { false }, isRinging: { _, _ in false },
                report: { _, _, done in done(nil) }, start: { _, _, _ in },
                connected: { _, _, _ in }, closeSurface: { _ in }, deactivateAudio: {},
                end: { _, _ in }, legacyEnded: { _, _ in },
                mediaReceived: { kind, payload in if kind == 1 { screen.pictures.append(payload) } })
            system.peerVideo = { screen.states.append($0) }
            system.decodedVideo = { _ in screen.decoded += 1 }
            system.videoControl = { _, text in screen.sent.append(text) }
            system.videoClock = { screen.clockMs ?? VoiceV4OpusMediaBridge.wallMs() }
            system.sendBJPG = { _, _, captureMs in screen.bjpg.append(captureMs) }
            let slots = VoiceV4VideoSlots(limit: VoiceV4VideoFrameRule.frameMaxPackets * 4)
            let log = screen.bv01
            system.bv01Output = { _, _ in
                VoiceV4HostCall.SystemIO.BV01Output(slots: slots) { payloads, captureMs, _ in
                    log.add(payloads, captureMs)
                    slots.release(payloads.count)
                }
            }
            system.repeatLater = { screen.later.append(($0, $1)) }
            let audio = VoiceV4HostCall.AudioIO(start: { _ in }, stop: {}, setMuted: { _ in }, play: { _ in })
            let host = VoiceV4HostCall(verification: VoiceV4FixtureGuardian.verification, system: system, audio: audio)
            try await VoiceV4FixtureGuardian.withInstalledAsync {
                BeamioNativeAccountPointer.set(eoa)
                BeamioNativeAccountPointer.acceptRun(eoa)
                defer {
                    host.systemReset()
                    BeamioNativeAccountPointer.dropRun()
                    if savedAccount.isEmpty { BeamioNativeAccountPointer.clear() }
                    else { BeamioNativeAccountPointer.set(savedAccount) }
                }
                try await body(host, screen)
            }
        }
    }

    private func connect(_ host: VoiceV4HostCall, _ ids: Ids) {
        host.receive(.active, callId: ids.callId, sessionId: ids.sessionId)
    }

    private func control(_ host: VoiceV4HostCall, _ ids: Ids, enabled: Bool, at: Int64, callId: String? = nil,
                         sessionId: String? = nil) {
        var object: [String: Any] = [
            "type": enabled ? "voice_video_enable_v1" : "voice_video_disable_v1",
            "callId": callId ?? ids.callId, "sessionId": sessionId ?? ids.sessionId, "from": ids.peer, "at": at,
        ]
        if enabled { object["v"] = 3 }
        let text = String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        host.receive(.unsignedControl(text: text), callId: ids.callId, sessionId: ids.sessionId)
    }

    private func picture(_ host: VoiceV4HostCall, _ ids: Ids, _ payload: Data, capturedAt: Int64) {
        host.receive(.media(kind: 1, sequence: 1, captureMs: UInt64(capturedAt), payload: payload),
                     callId: ids.callId, sessionId: ids.sessionId)
    }

    private static let jpeg = Data([0x42, 0x4A, 0x50, 0x32, 0x01])

    @Test func offClearsAndLatePicturesStayOutUntilOnAgain() async throws {
        try await withHost { host, screen in
            let ids = try await ring(host)
            connect(host, ids)
            let off = nowMs()
            picture(host, ids, Self.jpeg, capturedAt: off - 500)
            #expect(screen.pictures.count == 1)
            control(host, ids, enabled: false, at: off)
            #expect(screen.states == [false])
            picture(host, ids, Self.jpeg, capturedAt: off - 100)
            picture(host, ids, Self.jpeg, capturedAt: off)
            #expect(screen.pictures.count == 1)
            control(host, ids, enabled: true, at: off + 200)
            #expect(screen.states == [false, true])
            picture(host, ids, Self.jpeg, capturedAt: off + 300)
            #expect(screen.pictures.count == 2)
            // A repeat of the old "off" arrives after the camera came back on.
            control(host, ids, enabled: false, at: off)
            #expect(screen.states == [false, true])
            picture(host, ids, Self.jpeg, capturedAt: off + 400)
            #expect(screen.pictures.count == 3)
        }
    }

    @Test func controlOfAnotherCallOrSessionIsRefused() async throws {
        try await withHost { host, screen in
            let ids = try await ring(host)
            connect(host, ids)
            let off = nowMs()
            control(host, ids, enabled: false, at: off, callId: Self.randomHex32())
            control(host, ids, enabled: false, at: off, sessionId: Self.randomHex32())
            host.receive(.media(kind: 1, sequence: 1, captureMs: UInt64(off), payload: Self.jpeg),
                         callId: Self.randomHex32(), sessionId: ids.sessionId)
            #expect(screen.states.isEmpty)
            #expect(screen.pictures.isEmpty)
            picture(host, ids, Self.jpeg, capturedAt: off - 100)
            #expect(screen.pictures.count == 1)
        }
    }

    @Test func theNextCallStartsWithTheCameraOpen() async throws {
        try await withHost { host, screen in
            let first = try await ring(host)
            connect(host, first)
            let off = nowMs()
            control(host, first, enabled: false, at: off)
            host.systemReset()
            let second = try await ring(host)
            connect(host, second)
            picture(host, second, Self.jpeg, capturedAt: off - 100)
            #expect(screen.pictures.count == 1)
        }
    }

    private func greyPicture() throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, 320, 240, kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        let pixel = try #require(buffer)
        CVPixelBufferLockBaseAddress(pixel, [])
        memset(CVPixelBufferGetBaseAddress(pixel), 0x7F, CVPixelBufferGetDataSize(pixel))
        CVPixelBufferUnlockBaseAddress(pixel, [])
        return pixel
    }

    /// One BV01 keyframe of a 320x240 grey picture, as this many transport payloads.
    private func bv01Keyframe(captureMs: Int64) throws -> [Data] {
        let pixel = try greyPicture()
        let packets = try BeamioVoiceBV01VideoSender().packets(for: pixel, captureMs: UInt64(captureMs),
                                                               nowMs: captureMs)
        try #require(!packets.isEmpty)
        return packets.map { Data($0) }
    }

    @Test func aDecodedPictureIsShown() async throws {
        try await withHost { host, screen in
            let ids = try await ring(host)
            connect(host, ids)
            let at = nowMs()
            for packet in try bv01Keyframe(captureMs: at) { picture(host, ids, packet, capturedAt: at) }
            for _ in 0..<200 where screen.decoded == 0 { try await Task.sleep(for: .milliseconds(10)) }
            #expect(screen.decoded == 1)
        }
    }

    @Test func aPictureStillInDecodeWhenOffArrivesIsNotShown() async throws {
        try await withHost { host, screen in
            let ids = try await ring(host)
            connect(host, ids)
            let at = nowMs()
            // No suspension between the packets and the "off": the decode result cannot reach main before it.
            for packet in try bv01Keyframe(captureMs: at) { picture(host, ids, packet, capturedAt: at) }
            control(host, ids, enabled: false, at: at + 1)
            try await Task.sleep(for: .seconds(2))
            #expect(screen.decoded == 0)
        }
    }

    @Test func offIsSentThreeTimesWithOneTimeAndOnCancelsTheRest() async throws {
        try await withHost { host, screen in
            let ids = try await ring(host)
            host.localVideoChanged(enabled: false)
            #expect(screen.sent.isEmpty, "nothing is sent before the call is connected")
            connect(host, ids)

            host.localVideoChanged(enabled: false)
            #expect(screen.later.map { $0.ms } == [1_500, 4_000])
            screen.runLater()
            #expect(screen.sentTypes == Array(repeating: "voice_video_disable_v1", count: 3))
            #expect(Set(screen.sent).count == 1)
            for text in screen.sent {
                #expect(BeamioVoiceV4.admitUnsignedMediaControl(text: text, callId: ids.callId, sessionId: ids.sessionId,
                    peerFrom: VoiceV4FixtureGuardian.calleeEoa.lowercased(), active: true, nowMs: nowMs())
                    == .accepted(type: "voice_video_disable_v1"))
            }

            screen.sent = []
            host.localVideoChanged(enabled: false)
            host.localVideoChanged(enabled: true)
            screen.runLater()
            #expect(screen.sentTypes == ["voice_video_disable_v1", "voice_video_enable_v1"])
            #expect((screen.sentObjects.last?["v"] as? Int) == 2)
        }
    }

    /// Waits for the encoder queue to hand over this many BV01 pictures.
    private func bv01Pictures(_ screen: Screen, _ count: Int) async throws {
        for _ in 0..<300 where screen.bv01.times.count < count { try await Task.sleep(for: .milliseconds(10)) }
    }

    /// With the clock frozen: the send time reaches both transport calls unchanged, nothing leaves after "off", and
    /// pictures after "on" are stamped after "off" although the clock has not moved.
    @Test func noLocalPictureLeavesAfterOffAndBothKindsLeaveAgainAfterOn() async throws {
        try await withHost { host, screen in
            let ids = try await ring(host)
            connect(host, ids)
            let clock: Int64 = 5_000_000
            screen.clockMs = clock
            let pixel = try greyPicture()
            host.sendVideo(Self.jpeg)
            #expect(screen.bjpg == [clock], "the BJPG send time reaches the transport call unchanged")
            host.sendVideoPixelBuffer(pixel)
            try await bv01Pictures(screen, 1)
            #expect(screen.bv01.times == [clock], "the BV01 send time reaches the transport call unchanged")
            #expect(!screen.bv01.headerTimes.isEmpty)
            #expect(screen.bv01.headerTimes.allSatisfy { $0 == UInt64(clock) }, "the packets carry the same time")

            host.sendVideoPixelBuffer(pixel) // queued by the camera, not yet run when it goes off
            host.localVideoChanged(enabled: false)
            host.sendVideo(Self.jpeg)
            host.sendVideoPixelBuffer(pixel)
            try await Task.sleep(for: .milliseconds(700))
            #expect(screen.bjpg == [clock], "no BJPG after off")
            #expect(screen.bv01.times == [clock], "no BV01 after off")
            #expect((screen.sentObjects.last?["at"] as? NSNumber)?.int64Value == clock)

            host.localVideoChanged(enabled: true)
            #expect((screen.sentObjects.last?["at"] as? NSNumber)?.int64Value == clock + 1)
            host.sendVideo(Self.jpeg)
            host.sendVideoPixelBuffer(pixel)
            try await bv01Pictures(screen, 2)
            #expect(screen.bjpg == [clock, clock + 1])
            #expect(screen.bv01.times == [clock, clock + 1])
        }
    }

    @Test func endingTheCallCancelsThePendingRepeatsAlsoForTheNextCall() async throws {
        try await withHost { host, screen in
            let first = try await ring(host)
            connect(host, first)
            host.localVideoChanged(enabled: false)
            host.systemReset()
            let second = try await ring(host)
            connect(host, second)
            screen.runLater()
            #expect(screen.sentTypes == ["voice_video_disable_v1"])
        }
    }
}

/// The camera button cannot be driven without a camera, so the two calls that tell a V4 peer are checked in the
/// source: without either one the V4 switch has no effect.
struct BeamioPeerVideoWiringTests {
    private func code(from start: String, to end: String) throws -> String {
        let source = ProductSourceReader.read("BeamioInCallScreen.swift")
        let lower = try #require(source.range(of: start)?.lowerBound)
        let upper = try #require(source.range(of: end)?.lowerBound)
        try #require(lower < upper)
        return source[lower..<upper].split(separator: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }

    @Test func cameraOnTellsTheV4Peer() throws {
        let body = try code(from: "func toggleFaceTime()", to: "private func stopLocalVideo(")
        #expect(body.contains("VoiceV4HostCall.shared.localVideoChanged(enabled: true)"))
    }

    @Test func cameraOffTellsTheV4Peer() throws {
        let body = try code(from: "private func stopLocalVideo(", to: "private extension Color")
        #expect(body.contains("VoiceV4HostCall.shared.localVideoChanged(enabled: false)"))
    }
}
