import CallKit
import ConetChatSDK
import CoreImage
import Foundation
import UIKit

/// Classifies a CallKit end of an incoming ring. Pure: the caller supplies the ring length and whether the end was a
/// silent local end, so no CallKit state is read here.
enum VoiceV4RingEndClassifier {
    /// True when the ring reached the system ring time, which is treated as a timeout and sends no reject.
    static func isRingTimeout(ringSeconds: TimeInterval) -> Bool {
        ringSeconds >= BeamioNativeVoiceSignaling.systemRingTimeoutSeconds
    }

    /// True for a user decline on the system surface or the lock screen: not a silent local end and not a ring timeout.
    static func isUserDecline(silentLocalEnd: Bool, ringSeconds: TimeInterval) -> Bool {
        !silentLocalEnd && !isRingTimeout(ringSeconds: ringSeconds)
    }
}

/// Owns the live V4 call independently of the WebView. All entry points are
/// called on the main queue, including CallKit's delegate callbacks.
/// Pure admission rule for a post-connect voice_end_v1 (《通话协议》§5A, post-connect exception).
/// All four must hold; any one failing drops the signal silently:
/// 1. the verified sender is this call's peer;
/// 2. callId and sessionId are this call's;
/// 3. `to` is the local EOA;
/// 4. the time window, the same as accept: createdAt is at most 300 s ahead of now, and now is not past expiresAt.
enum VoiceV4PeerEndRule {
    static func admit(callId: String, sessionId: String, from: String, inner: [String: Any],
                      call: (callId: String, sessionId: String, peer: String, local: String), nowMs: Int64) -> Bool {
        // 1
        guard from.lowercased() == call.peer.lowercased() else { return false }
        // 2
        guard callId == call.callId, sessionId == call.sessionId,
              inner["callId"] as? String == call.callId, inner["sessionId"] as? String == call.sessionId
        else { return false }
        // 3
        guard let to = (inner["to"] as? String)?.lowercased(), to == call.local.lowercased() else { return false }
        // 4
        guard let createdAt = OfferV4Verifier.integer(inner["createdAt"]), createdAt <= nowMs + 300_000,
              let expiresAt = OfferV4Verifier.integer(inner["expiresAt"]), nowMs <= expiresAt
        else { return false }
        return true
    }
}

/// Caller-side rule for a verified refusal of this device's own V4 ring before connect: a reject (declined or busy) or a
/// timeout from the callee. Pure, so each condition is testable. All must hold; any one failing leaves the line unhandled.
/// 1. this call has not connected (`active` is false);
/// 2. the inner message carries one of the refusal reasons for its type. Its protocol is 4 when the key is present: a
///    refusal (`voice_call_reject_v1`) may omit the key, any other type must carry 4. A present key must be the integer 4
///    (null, a string, 3, a fraction or a boolean are refused);
/// 3. callId and sessionId are this call's;
/// 4. the verified sender, the inner `from` are this call's peer, and the inner `to` is the local EOA.
enum VoiceV4OutgoingRefusalRule {
    /// Runs before any decryption: only a pre-connect ring on this device's caller side is inspected at all. A connected
    /// call, or a call this device received, never tries to open a chat line here.
    static func inspects(isCaller: Bool, active: Bool) -> Bool {
        isCaller && !active
    }

    static func admit(inner: [String: Any], lineFrom: String,
                      call: (callId: String, sessionId: String, peer: String, local: String, active: Bool)) -> Bool {
        // 1
        guard !call.active else { return false }
        // 2
        guard let type = inner["type"] as? String else { return false }
        if inner.keys.contains("proto") {
            guard OfferV4Verifier.integer(inner["proto"]) == 4 else { return false }
        } else {
            guard type == "voice_call_reject_v1" else { return false }
        }
        let reason = inner["reason"] as? String
        switch type {
        case "voice_call_reject_v1":
            guard reason == "declined" || reason == "busy" else { return false }
        case "voice_call_timeout_v1":
            guard reason == "timeout" else { return false }
        default:
            return false
        }
        // 3
        guard inner["callId"] as? String == call.callId, inner["sessionId"] as? String == call.sessionId else { return false }
        // 4
        guard lineFrom.lowercased() == call.peer.lowercased(),
              (inner["from"] as? String)?.lowercased() == call.peer.lowercased(),
              (inner["to"] as? String)?.lowercased() == call.local.lowercased()
        else { return false }
        return true
    }
}

extension VoiceV4OutgoingRefusalRule {
    /// The page event for a refusal that `admit` has accepted: declined → callRejected, busy → callBusy, timeout →
    /// callTimedOut. Only read after admission, so it never widens what is admitted.
    static func outcomeEvent(inner: [String: Any]) -> String? {
        let type = inner["type"] as? String
        let reason = inner["reason"] as? String
        if type == "voice_call_reject_v1" {
            if reason == "declined" { return "callRejected" }
            if reason == "busy" { return "callBusy" }
        }
        if type == "voice_call_timeout_v1", reason == "timeout" { return "callTimedOut" }
        return nil
    }
}

final class VoiceV4HostCall {
    static let shared = VoiceV4HostCall(verification: CashTrees_iOSApp.voiceV4Verification)

    struct CallScreenIdentity: Equatable {
        let tag: String
        let address: String
    }

    /// CallKit and the device media can be substituted together in the SI
    /// fixture. The host ledger, signer, bridge events and transports stay live.
    struct SystemIO {
        var hasCall: () -> Bool
        var isRinging: (String, String) -> Bool
        var report: (String, String, @escaping (Error?) -> Void) -> Void
        var start: (String, String, String) -> Void
        var connected: (String, String, Bool) -> Void
        var closeSurface: (String) -> Void
        var deactivateAudio: () -> Void
        var end: (String, String) -> Void
        /// Ends the system call as failed (CXCallEndedReason.failed). The default is the production CallKit primitive.
        var endFailed: (String, String) -> Void = { BeamioVoipIncomingBootstrap.shared.callKit.endV4(callId: $0, sessionId: $1, reason: .failed) }
        var legacyEnded: (String, String) -> Void
        /// Page event for an outcome the page must show (callRejected, callBusy, callTimedOut). Goes through the page
        /// bridge only, so no CallKit or uplink side effect.
        var outcomeEvent: (String, String, String) -> Void = { BeamioVoipIncomingBootstrap.shared.emitToWeb($0, callId: $1, sessionId: $2) }
        /// The peer's camera switch, on the same ordered path as the pictures.
        var peerVideo: (Bool) -> Void = { BeamioNativeVoiceChannel.shared.deliverV4PeerVideo(enabled: $0) }
        /// One decoded BV01 picture of the peer.
        var decodedVideo: (UIImage) -> Void = { BeamioNativeVoiceChannel.shared.deliverV4DecodedVideo($0) }
        /// The local camera switch: one unsigned kind=2 control text on this call's transport.
        var videoControl: (VoiceV4RelayTransport?, String) -> Void = { $0?.sendVideoSwitch(Data($1.utf8)) }
        /// Where the BV01 packets of one picture go: the slots they take and the call that sends them.
        nonisolated struct BV01Output: @unchecked Sendable {
            let slots: VoiceV4VideoSlots
            /// Called on the encoder queue, as the transport call it stands for was before.
            let send: ([Data], Int64, @escaping () -> Void) -> Void
        }
        /// Clock (ms) of the local camera switch and of its pictures.
        var videoClock: () -> Int64 = { VoiceV4OpusMediaBridge.wallMs() }
        /// The transport call of one local BJPG picture, with its send time.
        var sendBJPG: (VoiceV4RelayTransport?, Data, Int64) -> Void = { $0?.sendMedia($1, kind: 1, captureMs: $2) }
        /// The BV01 output of this call's transport; nil when it cannot take a picture now.
        var bv01Output: (VoiceV4RelayTransport?, Bool) -> BV01Output? = { transport, usesBV01 in
            guard let transport,
                  VoiceV4VideoFrameRule.mayEncode(videoUsesBV01: usesBV01, freeSlots: transport.videoSlots.free)
            else { return nil }
            return BV01Output(slots: transport.videoSlots) {
                transport.sendReservedVideoFrame($0, captureMs: $1, onDropped: $2)
            }
        }
        /// Delay (ms) before a repeated camera-off control.
        var repeatLater: (Int, @escaping () -> Void) -> Void = { ms, work in
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(ms), execute: work)
        }
        var mediaReceived: (UInt8, Data) -> Void

        static let callKit = SystemIO(
            hasCall: { BeamioVoipIncomingBootstrap.shared.callKit.isBusyExcluding(callId: "", sessionId: "") },
            isRinging: { BeamioVoipIncomingBootstrap.shared.callKit.hasLiveIncoming(forCallId: $0, sessionId: $1) },
            report: { callId, sid, done in
                BeamioVoipIncomingBootstrap.shared.reportIncomingCallKit(callId: callId, sessionId: sid,
                    peerAddress: "", displayName: "Beamio", completion: done)
            },
            start: { callId, sid, peer in
                BeamioVoipIncomingBootstrap.shared.callKit.startOutgoing(callId: callId, handle: "Beamio", sessionId: sid)
                BeamioInCallScreenModel.shared.beginOutgoing(callId: callId, sessionId: sid, address: peer)
            },
            connected: { callId, sid, outgoing in
                if outgoing {
                    BeamioVoipIncomingBootstrap.shared.callKit.markOutgoingConnected(callId: callId, sessionId: sid)
                }
                BeamioCallTonePlayer.shared.stopRingback(reason: "voice-v4-ready")
                BeamioInCallScreenModel.shared.markConnected(callId: callId)
            },
            closeSurface: { BeamioInCallScreenModel.shared.end(callId: $0, waitForVideo: true) },
            deactivateAudio: { BeamioVoipIncomingBootstrap.shared.callKit.deactivateV4Audio() },
            end: { BeamioVoipIncomingBootstrap.shared.callKit.endV4(callId: $0, sessionId: $1) },
            legacyEnded: { BeamioVoipIncomingBootstrap.shared.emitCallActionToWeb("callEnded", callId: $0, sessionId: $1) },
            outcomeEvent: { BeamioVoipIncomingBootstrap.shared.emitToWeb($0, callId: $1, sessionId: $2) },
            mediaReceived: { kind, payload in
                if kind == 1 { BeamioNativeVoiceChannel.shared.deliverV4Video(payload) }
            }
        )
    }

    struct AudioIO {
        let start: (@escaping (Data) -> Void) -> Void
        let stop: () -> Void
        let setMuted: (Bool) -> Void
        let play: (Data) -> Void
        /// Tells capture how to cut: true while this call sends Opus.
        var setOpusActive: (@escaping () -> Bool) -> Void = { _ in }

        static func device() -> Self {
            let audio = VoiceV4Audio()
            return Self(start: audio.start, stop: audio.stop, setMuted: audio.setMuted, play: audio.play,
                        setOpusActive: audio.setOpusActive)
        }
    }

    private final class Authorization {
        private let lock = NSLock()
        private var valid = true

        func cancel() { lock.lock(); defer { lock.unlock() }; valid = false }
        func isValid() -> Bool { lock.lock(); defer { lock.unlock() }; return valid }
    }

    private final class Call {
        let offer: [String: Any]
        let eoa: String
        let peer: String
        let callId: String
        let sessionId: String
        let role: VoiceV4RuntimeSession.Role
        var deadline: Int64
        var generation: String?
        var started = false
        /// rx_first_audio is logged once per call.
        var firstAudioLogged = false
        /// Set when CallKit's answer path (answered) started this call. Used to keep in-app audio activation off CallKit calls.
        var answeredByCallKit = false
        var shown = false
        var unlocked = false
        var authorized = false
        /// H38 §7.1/§7.2, H43: this call's accept is sent natively (answered while the app was not active, key usable).
        /// Native owns it from then on; a page, mounted or not, has no part in it.
        var coldNative = false
        /// H43 B1: the native accept has left this device, so an end of this call before active has to reach the caller.
        var coldAcceptPosted = false
        let authorization = Authorization()
        var unlockRequests = Set<Int>()
        var unlockInFlight: Int?
        var transport: VoiceV4RelayTransport?
        var bv01Sender: BeamioVoiceBV01VideoSender?
        var bv01Receiver: BeamioVoiceBV01VideoReceiver?
        /// Peer camera state of this call only.
        var peerVideoGate = BeamioPeerVideoGate()
        /// Moves on every applied peer "camera off": a picture decoded for an earlier value is not shown.
        var peerVideoEpoch = 0
        /// Moves on every local camera switch: a pending "off" repeat of an earlier value is not sent.
        var localVideoGeneration = 0
        /// This end's camera is off: no picture of this call is sent. Main queue only, as the two times below.
        var localVideoOff = false
        /// Send time of the newest local picture, and of the newest local "off".
        var lastPictureMs: Int64 = 0
        var lastVideoOffMs: Int64 = 0
        var opus: VoiceV4OpusMediaBridge?
        var opusPump: DispatchSourceTimer?
        /// Inbound audio routing (addendum rx-tx-decouple, rule 6). Receive depends on local Opus readiness, not the send mode.
        var rxAudio = VoiceV4RxAudioRouter()
        var opusFailed = false
        var heartbeatsSeen = 0
        var bopuDroppedUnavailable = 0
        var active = false
        var acceptSignature: String?
        let ringingTitleGeneration = UUID()
        var verifiedTag = ""
        var shortAddress = ""
        var finished = false
        var clearOwnOffer: (() -> Void)?
        var fetchedOffer: (armor: String, line: String)?
        /// Callee accept held until both own listens are ready (relay announce §5.2).
        var pendingAccept: [String: Any]?
        /// Declined reject pre-sealed while the call rings. It lives with this call object only, so it is dropped
        /// when the call ends.
        var preparedDeclined: VoiceV4PreparedReject?

        init?(offer: [String: Any], role: VoiceV4RuntimeSession.Role, generation: String? = nil) {
            guard let from = offer["from"] as? String, let to = offer["to"] as? String,
                  let callId = offer["callId"] as? String, let sessionId = offer["sessionId"] as? String,
                  let created = OfferV4Verifier.integer(offer["createdAt"]),
                  let expires = OfferV4Verifier.integer(offer["expiresAt"]) else { return nil }
            self.offer = offer
            // Account pointer compares lowercased; normalize so JSON-reparsed / mixed-case EOAs still match.
            self.eoa = (role == .caller ? from : to).lowercased()
            self.peer = (role == .caller ? to : from).lowercased()
            self.callId = callId
            self.sessionId = sessionId
            self.role = role
            self.deadline = min(expires, created + 60_000)
            self.generation = generation
        }

        var identity: [String: Any]? {
            guard let generation else { return nil }
            return ["callId": callId, "sessionId": sessionId, "eoa": eoa, "generation": generation]
        }

        func matches(_ body: [String: Any]) -> Bool {
            guard let identity else { return false }
            return identity.allSatisfy { body[$0.key] as? String == $0.value as? String }
        }
    }

    private let audio: AudioIO
    private let verification: VoiceV4VerificationDependency
    private let answerFactory: VoiceV4HostAnswerFactory
    private let ringingSender: VoiceV4RingingSender
    private var call: Call?
    private var audioGate = VoiceV4AudioStartGate()
    /// True while the session this app activated for an in-app answer is ours to release.
    private var appActivatedSession = false
    private var audioReorder: VoiceV4AudioReorderQueue?
    private var captureMuted = false
    private var opusGeneration: UInt64 = 0
    private var deadlineTimer: DispatchSourceTimer?
    /// Verified pre-answer cancels held until their ring window closes, keyed by "callId:sessionId".
    private var pendingCancels: [String: (from: String, until: Int64)] = [:]
    private var emit: (([String: Any], (() -> Void)?) -> Void)?
    private var readyEoa: String?
    private let system: SystemIO
    private let relayIO: (String, String) -> VoiceV4RelayTransport.IO
    private let updateVerifiedIdentity: (String, String, String, String) -> Void
    private let fetchExactTag: (String, @escaping (String?) -> Void) -> Void

    init(verification: VoiceV4VerificationDependency,
         system: SystemIO = .callKit,
         audio: AudioIO = .device(),
         relayIO: @escaping (String, String) -> VoiceV4RelayTransport.IO = VoiceV4RelayTransport.liveIO,
         ringingSender: VoiceV4RingingSender? = nil,
         updateVerifiedIdentity: @escaping (String, String, String, String) -> Void = { callId, sessionId, _, _ in
             BeamioVoipIncomingBootstrap.shared.callKit.refreshVerifiedV4RingingTitle(
                 callId: callId, sessionId: sessionId)
         },
         fetchExactTag: @escaping (String, @escaping (String?) -> Void) -> Void = { address, completion in
             BeamioTagAddressLookup.fetchExactTag(for: address, completion: completion)
         }) {
        self.verification = verification
        self.system = system
        self.audio = audio
        self.relayIO = relayIO
        self.updateVerifiedIdentity = updateVerifiedIdentity
        self.fetchExactTag = fetchExactTag
        self.answerFactory = VoiceV4HostAnswerFactory(verification: verification)
        self.ringingSender = ringingSender ?? VoiceV4RingingSender(verification: verification)
    }

    func pageReady(eoa: String, emit: @escaping ([String: Any], (() -> Void)?) -> Void) {
        guard Self.current(eoa) else { return }
        if let call, call.eoa != eoa { finish(call, cause: nil) }
        if let old = readyEoa, old != eoa { self.emit?(["action": "voiceV4NativeReady", "eoa": old, "ready": false], nil) }
        self.emit = emit
        readyEoa = eoa
        send(["action": "voiceV4NativeReady", "eoa": eoa, "ready": true]) { [weak self] in
            guard let self, let call = self.call, call.eoa == eoa else { return }
            self.admitFetchedOffer(call)
            self.sendUnlock(call)
        }
    }

    func runtimeReady(eoa: String) -> Bool {
        readyEoa == eoa && Self.current(eoa)
    }

    static func mayAwaitColdOffer(callId: String, sessionId: String) -> Bool {
        OfferV4Verifier.hex32(callId) && OfferV4Verifier.hex32(sessionId) &&
            !hasEnded(callId: callId, sessionId: sessionId)
    }

    static func hasEnded(callId: String, sessionId: String) -> Bool {
        OfferV4Verifier.hex32(callId) && OfferV4Verifier.hex32(sessionId) &&
            BeamioNativeVoiceSignaling.wasStrictEnded(callId: callId, sessionId: sessionId)
    }

    func pageGone() {
        emit = nil
        readyEoa = nil
        guard let call else { return }
        if call.role == .callee, call.started, !call.authorized, call.generation != nil {
            call.generation = VoiceV4UnlockWaits.freshGeneration()
            call.shown = false
            call.unlocked = false
            call.unlockRequests.removeAll()
            call.unlockInFlight = nil
            if call.generation == nil { finish(call, cause: nil) }
        } else if call.role == .caller || (call.authorized && !call.coldNative) {
            // H43: a natively accepted call does not depend on the page, so losing the page does not end it.
            finish(call, cause: nil)
        }
    }

    @discardableResult func retainOutgoing(_ ack: [String: Any], reset: @escaping () -> Void) -> Bool {
        guard call == nil, let generation = ack["generation"] as? String,
              let result = ack["result"] as? [String: Any], let offer = result["offer"] as? [String: Any],
              let next = Call(offer: offer, role: .caller, generation: generation),
              runtimeReady(eoa: next.eoa), Self.now() < next.deadline else { return false }
        next.clearOwnOffer = reset
        call = next
        audioGate.callBegan()
        startDeadline(for: next)
        return true
    }

    func startOutgoing(_ body: [String: Any]) -> Bool {
        guard let call, call.role == .caller, !call.started, runtimeReady(eoa: call.eoa),
              Self.now() < call.deadline, !system.hasCall(),
              let offer = VoiceV4SystemCallOffer.verifyOutbound(body, localEoa: call.eoa, nowMs: Self.now(),
                                                                 verification: verification),
              NSDictionary(dictionary: offer).isEqual(to: call.offer) else { return false }
        call.started = true
        system.start(call.callId, call.sessionId, call.peer)
        return true
    }

    func accept(_ body: [String: Any]) -> Bool {
        guard let call, call.role == .caller, call.started, call.matches(body),
              runtimeReady(eoa: call.eoa), Self.now() < call.deadline,
              let accept = body["accept"] as? [String: Any], let signature = accept["sig"] as? String else { return false }
        if let first = call.acceptSignature { return first == signature }
        // H38 item 3: the accept verified (RuntimeSession) and the transport opened, so the caller stops ringing now.
        // A forged or cross-call accept never reaches here. The call timer and media still wait for active.
        guard openTransport(for: call, accept: accept) else { return false }
        Self.stopCallerRingback()
        return true
    }

    /// Test seam for the caller's ringback stop. Production stops the ringback tone with a fixed reason.
    static var stopCallerRingback: () -> Void = { BeamioCallTonePlayer.shared.stopRingback(reason: "voice-v4-accept-verified") }

    func reportFromPage(_ body: [String: Any]) {
        let eoa = BeamioNativeAccountPointer.get().lowercased()
        guard runtimeReady(eoa: eoa),
              let offer = VoiceV4SystemCallOffer.verifyInbound(body, localEoa: eoa, nowMs: Self.now(),
                                                                verification: verification)
        else { return }
        retainIncoming(offer)
    }

    /// Entry from the native mailbox observer. Authenticate both layers even
    /// when there is no WebView and do not infer an offer from push metadata.
    static func observe(line: String, from: String, callId: String? = nil, sessionId: String? = nil) {
        guard let offer = verifiedEnvelopeOffer(line: line, from: from, callId: callId, sessionId: sessionId)
        else { return }
        DispatchQueue.main.async { shared.retainIncoming(offer) }
    }

    static func verifiedEnvelopeOffer(line: String, from: String, callId: String? = nil,
                                      sessionId: String? = nil) -> [String: Any]? {
        guard line.utf8.count <= 48_000 else { return nil }
        guard let envelope = BeamioVoiceOfferIdentity.parseEnvelope(line),
              envelope.from.lowercased() == from,
              let data = envelope.text.data(using: .utf8),
              let offer = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              OfferV4Verifier.integer(offer["proto"]) == 4,
              offer["from"] as? String == from,
              callId == nil || offer["callId"] as? String == callId,
              sessionId == nil || offer["sessionId"] as? String == sessionId,
              BeamioNativeEthSigner.recoverEip191Address(message: envelope.text, signature: envelope.signMessage) == from
        else { return nil }
        return offer
    }

    /// Binds a fetched offer to the account that decrypted it. It reads only the offer and the
    /// arguments, never `call`, so a cold start that rings before the chat line still passes.
    static func fetchedOfferTargetsDecryptAccount(_ offer: [String: Any], callId: String, sessionId: String,
                                                  decryptEoa: String) -> Bool {
        guard let to = (offer["to"] as? String)?.lowercased(),
              to == decryptEoa.lowercased(),
              Self.current(to),
              offer["callId"] as? String == callId,
              offer["sessionId"] as? String == sessionId else { return false }
        return true
    }

    func receiveFetchedOffer(line: String, armor: String, callId: String, sessionId: String, decryptEoa: String) {
        guard let envelope = BeamioVoiceOfferIdentity.parseEnvelope(line),
              let offer = Self.verifiedEnvelopeOffer(line: line, from: envelope.from.lowercased(),
                  callId: callId, sessionId: sessionId),
              Self.fetchedOfferTargetsDecryptAccount(offer, callId: callId, sessionId: sessionId,
                  decryptEoa: decryptEoa) else { return }
        // A decline made after the app was killed: reject the verified offer once and never ring it.
        if VoiceV4PreconnectRejectSender.takeKillPathDecline(callId: callId, sessionId: sessionId, nowMs: Self.now()) {
            VoiceV4PreconnectRejectSender.sendOnce(offer: offer, reason: "declined")
            BeamioNativeVoiceSignaling.markLocallyEnded(callId: callId, sessionId: sessionId, owner: decryptEoa.lowercased())
            return
        }
        retainIncoming(offer)
        guard let call, call.role == .callee, owns(callId: callId, sessionId: sessionId),
              NSDictionary(dictionary: offer).isEqual(to: call.offer) else { return }
        call.fetchedOffer = (armor, line)
        admitFetchedOffer(call)
    }

    private func admitFetchedOffer(_ call: Call) {
        guard let source = call.fetchedOffer, Self.current(call.eoa) else { return }
        if BeamioConetChatModule.admitFetchedVoiceOffer(armor: source.armor, plaintext: source.line,
            eoa: call.eoa, callId: call.callId, sessionId: call.sessionId) {
            call.fetchedOffer = nil
        }
    }

    /// Soft CallKit report for a verified V4 offer. Order: Call shape → busy → A1-2 off-main →
    /// A1-1 declined (no ring) or CallKit report. PushKit already reported on its own path.
    func retainIncoming(_ offer: [String: Any]) {
        guard let next = Call(offer: offer, role: .callee),
              Self.current(next.eoa), Self.now() < next.deadline else { return }
        let alreadyRinging = system.isRinging(next.callId, next.sessionId)
        // Busy: another call is live on this device, or the system already has a call that is not this ring.
        // Busy runs before the relay-key check so a second call never waits on guardian.
        let otherCallLive = (call != nil && !owns(callId: next.callId, sessionId: next.sessionId))
            || (call == nil && !alreadyRinging && system.hasCall())
        if otherCallLive {
            if mayAnswerBusy(next) {
                VoiceV4PreconnectRejectSender.sendOnce(offer: offer, reason: "busy")
                BeamioNativeVoiceSignaling.markLocallyEnded(callId: next.callId, sessionId: next.sessionId, owner: next.eoa)
            }
            return
        }
        // A call whose current verdict is non-pass is not rung or reported from the listen path. A later pass clears the mark.
        if !alreadyRinging, BeamioCallKeyVerdictClose.isNonPassNow(callId: next.callId, sessionId: next.sessionId) { return }
        guard mayRing(next) else { return }
        guard alreadyRinging || !system.hasCall() else { return }
        // Already on CallKit (e.g. PushKit reported): keep local ownership without re-checking relays here.
        if alreadyRinging {
            admitRinging(next, offer: offer, alreadyRinging: true)
            return
        }
        let eoa = next.eoa
        let callId = next.callId
        let sessionId = next.sessionId
        let nowMs = Self.now()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let code = self.verification.verifyOfferFailureCode(offer, eoa, nowMs)
            DispatchQueue.main.async {
                // A later soft offer or an ended call must not still ring this one.
                if BeamioNativeVoiceSignaling.wasLocallyEnded(callId: callId, sessionId: sessionId, owner: eoa)
                    || BeamioNativeVoiceSignaling.wasStrictEnded(callId: callId, sessionId: sessionId, owner: eoa) {
                    return
                }
                if let code, code == VoiceV4Admission.relayKeyCheckFailed {
                    // A1-1: relay check failed — no CallKit, no host call cache; I-6 declined once (deduped).
                    VoiceV4PreconnectRejectSender.sendOnce(offer: offer, reason: "declined")
                    BeamioNativeVoiceSignaling.markLocallyEnded(callId: callId, sessionId: sessionId, owner: eoa)
                    return
                }
                if code != nil { return } // other verify failures stay silent (no ring)
                // L1: the verdict is read again after the verification, before anything rings.
                if BeamioCallKeyVerdictClose.isNonPassNow(callId: callId, sessionId: sessionId) { return }
                guard self.mayRing(next), !self.system.hasCall() else { return }
                self.admitRinging(next, offer: offer, alreadyRinging: false)
            }
        }
    }

    private func admitRinging(_ next: Call, offer: [String: Any], alreadyRinging: Bool) {
        call = next
        audioGate.callBegan()
        refreshVerifiedIdentity(for: next)
        startDeadline(for: next)
        let sendRinging = { [weak self, weak next] in
            guard let self, let next else { return }
            self.ringingSender.sendIfNeeded(offer: offer) { [weak self, weak next] in
                guard let self, let next, self.call === next, !next.started,
                      !BeamioBusyLedger.shared.ringingSilenced(callId: next.callId, sessionId: next.sessionId),
                      !BeamioNativeVoiceSignaling.wasRemoteEnded(callId: next.callId, sessionId: next.sessionId, owner: next.eoa),
                      !BeamioNativeVoiceSignaling.wasLocallyEnded(callId: next.callId, sessionId: next.sessionId, owner: next.eoa),
                      !BeamioNativeVoiceSignaling.wasStrictEnded(callId: next.callId, sessionId: next.sessionId, owner: next.eoa),
                      Self.now() < next.deadline else { return false }
                return true
            }
        }
        VoiceV4PreconnectRejectSender.prearmDeclined(offer: offer) { [weak next] prepared in
            next?.preparedDeclined = prepared
        }
        if !alreadyRinging {
            system.report(next.callId, next.sessionId) { [weak self, weak next] error in
                DispatchQueue.main.async {
                    guard let self, let next, self.call === next else { return }
                    if error != nil {
                        self.finish(next, cause: nil)
                    } else {
                        sendRinging()
                    }
                }
            }
        } else {
            sendRinging()
        }
    }

    /// `admitRinging` is reached only after the V4 offer was authenticated. Keep the short address immediately and
    /// apply an exact tag only if the same live call still owns the asynchronous lookup result.
    private func refreshVerifiedIdentity(for next: Call) {
        let callId = next.callId
        let sessionId = next.sessionId
        next.shortAddress = BeamioIncomingAddressFormat.short(next.peer)
        updateVerifiedIdentity(callId, sessionId, "", next.shortAddress)
        fetchExactTag(next.peer) { [weak self, weak next] tag in
            DispatchQueue.main.async {
                guard let self, let next,
                      self.call === next,
                      self.call?.callId == callId,
                      self.call?.sessionId == sessionId,
                      next.callId == callId,
                      next.sessionId == sessionId,
                      !next.finished,
                      let tag, !tag.isEmpty else { return }
                next.verifiedTag = tag
                self.updateVerifiedIdentity(callId, sessionId, tag, next.shortAddress)
            }
        }
    }

    /// Post-connect exception (《通话协议》§5A): on an active call, a verified voice_end_v1 that passes all four conditions of
    /// `VoiceV4PeerEndRule` ends the call as `authenticated_peer_end` (the existing cause for the peer's own signed end).
    /// Anything else is silently ignored here.
    @discardableResult
    func peerEndedAfterConnect(callId: String, sessionId: String, from: String, inner: [String: Any]) -> Bool {
        guard let call, call.active, Self.current(call.eoa) else { return false }
        guard VoiceV4PeerEndRule.admit(callId: callId, sessionId: sessionId, from: from, inner: inner,
                                       call: (call.callId, call.sessionId, call.peer, call.eoa),
                                       nowMs: Self.now()) else { return false }
        finish(call, cause: .authenticatedPeerEnd)
        return true
    }

    /// Caller side, before connect: a verified reject or timeout from the callee ends this device's own outgoing V4 ring and
    /// system call once. The reject's inner layer is encrypted to this call's temporary key, so the line is opened with this
    /// call's own sids only. Returns true when the line is taken here; any other line falls through to the existing handlers.
    @discardableResult
    func peerRefusedOutgoing(line: String, from: String) -> Bool {
        guard let call, VoiceV4OutgoingRefusalRule.inspects(isCaller: call.role == .caller, active: call.active),
              Self.current(call.eoa)
        else { return false }
        guard let inner = Self.outgoingRefusalInner(line: line, call: call),
              VoiceV4OutgoingRefusalRule.admit(inner: inner, lineFrom: from,
                                               call: (call.callId, call.sessionId, call.peer, call.eoa, call.active)),
              let outcome = VoiceV4OutgoingRefusalRule.outcomeEvent(inner: inner)
        else { return false }
        finish(call, cause: nil, outcome: outcome)
        return true
    }

    /// Whether an encrypted chat line may be this device's caller-side refusal: there is one unconnected outgoing ring and
    /// the envelope text is a PGP armor. Only then is the line's outer signature checked before anything is opened.
    func mayBeEncryptedRefusal(line: String) -> Bool {
        guard let call, VoiceV4OutgoingRefusalRule.inspects(isCaller: call.role == .caller, active: call.active),
              let text = VoiceLineVerifier.envelope(line)?.text
        else { return false }
        return text.contains("BEGIN PGP MESSAGE")
    }

    /// The signed envelope text of the line, read as plaintext JSON or opened with this call's own temporary keys (cv, cV).
    /// An opened inner layer must also be fresh, as a plaintext signal is checked before it reaches here.
    private static func outgoingRefusalInner(line: String, call: Call) -> [String: Any]? {
        guard let text = VoiceLineVerifier.envelope(line)?.text else { return nil }
        if let plain = jsonObject(text) { return plain }
        guard text.contains("BEGIN PGP MESSAGE") else { return nil }
        let sids = ["cv", "cV"].compactMap { (call.offer[$0] as? [String: Any])?["sid"] as? String }
        guard !sids.isEmpty,
              case .success(let opened) = BeamioVoiceEphemeral.decryptInner(armor: text, localSids: sids),
              VoiceLineVerifier.isFresh(opened.plaintext, nowMs: Double(now()))
        else { return nil }
        return jsonObject(opened.plaintext)
    }

    private static func jsonObject(_ text: String) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
    }

    /// A verified cancel from the peer (`voice_end_v1` or `voice_call_timeout_v1`). It ends the call when callId,
    /// sessionId and the sender (the caller of that ring) all match and the call has not connected (media not yet
    /// authenticated), whether or not the user has answered. A cancel with no matching ring yet is held in memory until
    /// its ring window closes, so an offer that lands later does not ring.
    func peerCancelled(callId: String, sessionId: String, from: String) {
        let sender = from.lowercased()
        if let call, owns(callId: callId, sessionId: sessionId) {
            guard call.role == .callee, !call.active, call.peer == sender else { return }
            finish(call, cause: nil)
            return
        }
        guard !BeamioNativeVoiceSignaling.wasStrictEnded(callId: callId, sessionId: sessionId) else { return }
        let now = Self.now()
        pendingCancels = pendingCancels.filter { $0.value.until >= now }
        pendingCancels[Self.cancelKey(callId: callId, sessionId: sessionId)] = (sender, now + 60_000)
    }

    /// The ring guards shared before admitting an incoming offer. Consumes a held cancel that matches this offer.
    private func mayRing(_ next: Call) -> Bool {
        call == nil
            && !BeamioNativeVoiceSignaling.wasStrictEnded(callId: next.callId, sessionId: next.sessionId, owner: next.eoa)
            && !BeamioNativeVoiceSignaling.wasLocallyEnded(callId: next.callId, sessionId: next.sessionId, owner: next.eoa)
            && !takePendingCancel(next)
    }

    /// A busy reply is owed only for a live offer: not ended, not locally ended, and not cancelled by its caller first.
    /// Unlike `mayRing`, this never consumes a held cancel.
    private func mayAnswerBusy(_ next: Call) -> Bool {
        guard !BeamioNativeVoiceSignaling.wasStrictEnded(callId: next.callId, sessionId: next.sessionId, owner: next.eoa),
              !BeamioNativeVoiceSignaling.wasLocallyEnded(callId: next.callId, sessionId: next.sessionId, owner: next.eoa)
        else { return false }
        let key = Self.cancelKey(callId: next.callId, sessionId: next.sessionId)
        guard let held = pendingCancels[key], held.from == next.peer else { return true }
        return held.until < Self.now()
    }

    /// True when a verified cancel from this offer's caller arrived first. The held entry is consumed; the offer must not ring.
    private func takePendingCancel(_ next: Call) -> Bool {
        let key = Self.cancelKey(callId: next.callId, sessionId: next.sessionId)
        guard let held = pendingCancels[key], held.from == next.peer else { return false }
        pendingCancels[key] = nil
        return held.until >= Self.now()
    }

    private static func cancelKey(callId: String, sessionId: String) -> String { "\(callId):\(sessionId)" }

    func owns(callId: String, sessionId: String) -> Bool {
        call?.callId == callId && call?.sessionId == sessionId
    }

    func ringingTitleGeneration(callId: String, sessionId: String, owner: String) -> UUID? {
        guard let call, call.role == .callee, call.callId == callId, call.sessionId == sessionId,
              call.eoa == owner, !call.finished, !call.started, call.authorization.isValid(),
              Self.current(owner), Self.now() < call.deadline else { return nil }
        return call.ringingTitleGeneration
    }

    // During ringing, the live Call object is the generation. Unlock generation starts only on answer.
    func verifiedRingingTitle(callId: String, sessionId: String, owner: String, generation: UUID) -> CallScreenIdentity? {
        guard let call, ringingTitleGeneration(callId: callId, sessionId: sessionId, owner: owner) == generation,
              !BeamioNativeVoiceSignaling.wasRemoteEnded(callId: callId, sessionId: sessionId, owner: owner),
              !BeamioNativeVoiceSignaling.wasLocallyEnded(callId: callId, sessionId: sessionId, owner: owner),
              !BeamioNativeVoiceSignaling.wasStrictEnded(callId: callId, sessionId: sessionId, owner: owner)
        else { return nil }
        return CallScreenIdentity(tag: call.verifiedTag, address: call.shortAddress)
    }

    func callScreenIdentity(callId: String, sessionId: String) -> CallScreenIdentity {
        guard let call, !call.finished, call.callId == callId, call.sessionId == sessionId else {
            return CallScreenIdentity(tag: "", address: "")
        }
        return CallScreenIdentity(tag: call.verifiedTag, address: call.shortAddress)
    }

    func answered(callId: String, sessionId: String) -> Bool {
        guard let call, owns(callId: callId, sessionId: sessionId), call.role == .callee, !call.started,
              Self.current(call.eoa), Self.now() < call.deadline,
              verification.verifyOffer(call.offer, call.eoa, Self.now()),
              let generation = VoiceV4UnlockWaits.freshGeneration(),
              BeamioPasscodeSession.shared.bindIncomingCall(callId: callId, eoa: call.eoa) else { return false }
        call.answeredByCallKit = true
        call.started = true
        call.generation = generation
        admitFetchedOffer(call)
        if VoiceV4ColdAccept.pathOpen(eoa: call.eoa) {
            return acceptColdWithoutPage(call, generation: generation)
        }
        sendUnlock(call)
        // The page may mount after the system answer. Keep the same generation
        // and original deadline until the trusted page acknowledges the unlock.
        for delay in [1.0, 3, 6, 10] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak call] in
                guard let self, let call, self.call === call else { return }
                self.sendUnlock(call)
            }
        }
        return true
    }

    /// H38 §7.1/§7.2 as amended by H43 (app passcode locks the UI only): a CallKit answer while the app is not active
    /// (lock screen or background, with or without a mounted page), when native can use this account's key now. Same
    /// native authorize, relay pick and accept signing as `resume`; no page unlock ack and no passcode state is read.
    /// Returns false (CallKit answer fails, nothing is sent) when authorization is refused.
    private func acceptColdWithoutPage(_ call: Call, generation: String) -> Bool {
        call.coldNative = true
        guard BeamioPasscodeSession.shared.incomingCallAuthorizeAnswer(callId: call.callId) == .allow else {
            VoiceV4SilentLog.point("cold_authorize_refused")
            finish(call, cause: nil)
            return false
        }
        call.authorized = true
        if let expires = OfferV4Verifier.integer(call.offer["expiresAt"]) {
            call.deadline = min(expires, Self.now() + 60_000)
        }
        let eoa = call.eoa
        let deadline = call.deadline
        let authorization = call.authorization
        let valid = { [weak self, weak call] in
            guard let self, let call else { return false }
            return self.call === call && call.generation == generation && call.authorized &&
                Self.current(eoa) && Self.now() < deadline
        }
        // H46 rework: the route lookup and the verdict wait run in parallel on background queues, sharing one deadline
        // of t0 + 8 s from this accept. The route lookup is not cut short by that deadline. createAccept runs on a
        // background queue; its result returns to main and passes the admission gate before anything is used.
        let acceptDeadlineMs = Self.now() + VoiceV4AcceptVerdictWait.defaultTimeoutMs
        let callId = call.callId
        let sessionId = call.sessionId
        let join = DispatchGroup()
        let verdictSlot = VoiceV4AcceptSlot<VoiceV4AcceptVerdictWait.Outcome>()
        let tableSlot = VoiceV4AcceptSlot<[VoiceV4RelayTransport.Relay]>()
        join.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let outcome = VoiceV4AcceptVerdictWait.run(
                timeoutMs: max(0, acceptDeadlineMs - Self.now()),
                now: { Self.now() },
                sleep: { Thread.sleep(forTimeInterval: Double($0) / 1000) },
                latest: { BeamioCallKeyVerdictClose.latestVerdict(callId: callId, sessionId: sessionId) },
                alive: { authorization.isValid() && Self.current(eoa) && Self.now() < deadline })
            verdictSlot.set(outcome)
            if VoiceV4AcceptVerdictWait.refusesCreate(outcome, closes: BeamioCallKeyVerdictClose.closes(verdict:)) {
                DispatchQueue.main.async { [weak self, weak call] in
                    guard let self, let call, self.call === call else { return }
                    VoiceV4SilentLog.point("cold_verdict_refused")
                    self.finish(call, cause: nil, systemFailed: true)
                }
            }
            join.leave()
        }
        join.enter()
        relayIO(eoa, call.peer).routes { table in
            tableSlot.set(table)
            join.leave()
        }
        join.notify(queue: .main) { [weak self, weak call] in
            let outcome = verdictSlot.get() ?? .timedOut
            guard let self, let call, valid(),
                  let relays = VoiceV4RelayRule.pickAcceptRelays(tableSlot.get() ?? [], sdk: VoiceV4RelaySDKPin.production) else {
                VoiceV4SilentLog.point("cold_relays_unavailable")
                if let call, self?.call === call { self?.finish(call, cause: nil, systemFailed: true) }
                return
            }
            if VoiceV4AcceptVerdictWait.refusesCreate(outcome, closes: BeamioCallKeyVerdictClose.closes(verdict:)) {
                VoiceV4SilentLog.point("cold_verdict_refused")
                if self.call === call { self.finish(call, cause: nil, systemFailed: true) }
                return
            }
            DispatchQueue.global(qos: .userInitiated).async {
                self.answerFactory.create(offer: call.offer, eoa: eoa, generation: generation, relays: relays,
                    currentlyAuthorized: {
                        authorization.isValid() && Self.current(eoa) && Self.now() < deadline
                            && VoiceV4ColdAccept.keyUsable(eoa: eoa)
                    }) { result in
                    DispatchQueue.main.async {
                        guard VoiceV4AcceptResultGate.admits(sameCall: self.call === call, alive: valid(),
                                                             callId: callId, sessionId: sessionId),
                              let identity = call.identity,
                              let digest = BeamioVoiceV4.offerSignatureSHA256(call.offer),
                              case .success(let accept) = result else {
                            VoiceV4SilentLog.point("cold_accept_not_signed")
                            if self.call === call { self.finish(call, cause: nil, systemFailed: true) }
                            return
                        }
                        call.pendingAccept = identity.merging(["action": "voiceV4AcceptReady", "offerSigSha256": digest,
                                                               "accept": accept]) { _, new in new }
                        guard valid(), self.openTransport(for: call, accept: accept) else {
                            VoiceV4SilentLog.point("cold_transport_not_opened")
                            call.pendingAccept = nil
                            if self.call === call { self.finish(call, cause: nil, systemFailed: true) }
                            return
                        }
                    }
                }
            }
        }
        return true
    }

    private func sendUnlock(_ call: Call) {
        guard call.role == .callee, call.started, !call.authorized, !call.unlocked,
              Self.current(call.eoa), let identity = call.identity else { return }
        if emit == nil {
            // H37-B: the unlock request has no page to reach; it is dropped here and the page's pageReady re-sends it.
            VoiceV4SilentLog.point("unlock_dropped_no_page")
            return
        }
        let remaining = call.deadline - Self.now()
        guard remaining > 0 else { return }
        send(identity.merging(["action": "incomingCallUnlockRequest", "remainingMs": remaining,
                               "phase": call.shown ? "input" : "load"]) { _, new in new })
    }

    func shown(_ body: [String: Any]) -> Bool {
        guard let call, pending(call, matching: body), !call.shown else { return false }
        call.shown = true
        return true
    }

    /// Validate the original UI request before submitting the existing SDK
    /// passcode command. Only the native SDK ACK can advance the unlock gate.
    func unlock(_ command: [String: Any], send reply: @escaping ([String: Any]) -> Void) {
        guard let id = VoiceV4EphemeralBridge.requestId(command), let generation = command["generation"] as? String
        else { return }
        func fail(_ error: String) {
            if let ack = VoiceV4BridgeAck.generationFailure(reqId: id, generation: generation, code: error) {
                reply(ack)
            }
        }
        guard let call, pending(call, matching: command), !call.unlocked, call.unlockInFlight == nil,
              let type = command["type"] as? String, type == "nativeIdentityCheck",
              call.unlockRequests.insert(id).inserted else { fail("invalid_call"); return }
        var sdk = command
        sdk.removeValue(forKey: "sessionId")
        sdk.removeValue(forKey: "generation")
        if type == "nativeIdentityCheck" { sdk.removeValue(forKey: "callId") }
        guard PasscodeCommandWhitelist.refusal(for: sdk) == nil else { fail("bad_request"); return }
        call.unlockInFlight = id
        DispatchQueue.global(qos: .userInitiated).async { [weak self, weak call] in
            BeamioConetChatModule.handleCommand(sdk) { payload in
                guard let event = payload["event"] as? [String: Any], event["type"] as? String == "ack",
                      OfferV4Verifier.integer(event["reqId"]) == Int64(id) else { return }
                DispatchQueue.main.async {
                    guard let self, let call, self.call === call, call.matches(command),
                          call.unlockInFlight == id else { return }
                    // A matching reply ends this attempt even if authorization is no longer current.
                    call.unlockInFlight = nil
                    guard self.pending(call, matching: command) else { return }
                    var ack = event
                    ack["generation"] = generation
                    if event["ok"] as? Bool == true, var result = event["result"] as? [String: Any] {
                        if type == "nativeIdentityCheck", result["match"] as? Bool == true {
                            result["eoa"] = call.eoa
                            ack["result"] = result
                            call.unlocked = true
                        }
                    }
                    reply(ack)
                }
            }
        }
    }

    func resume(_ body: [String: Any], reply: @escaping ([String: Any], (() -> Void)?) -> Void) {
        guard let id = VoiceV4EphemeralBridge.requestId(body), let generation = body["generation"] as? String
        else { return }
        guard let call, pending(call, matching: body), call.unlocked,
              verification.verifyOffer(call.offer, call.eoa, Self.now()),
              Self.signerUsable(call.eoa),
              BeamioPasscodeSession.shared.incomingCallAuthorizeAnswer(callId: call.callId) == .allow,
              let ack = VoiceV4BridgeAck.generationPhase(reqId: id, generation: generation, phase: "answer_authorized")
        else {
            if let ack = VoiceV4BridgeAck.generationFailure(reqId: id, generation: generation, code: "invalid_call") {
                reply(ack, nil)
            }
            return
        }
        call.authorized = true
        if let expires = OfferV4Verifier.integer(call.offer["expiresAt"]) {
            call.deadline = min(expires, Self.now() + 60_000)
        }
        let valid = { [weak self, weak call] in
            guard let self, let call else { return false }
            return self.call === call && call.generation == generation && call.authorized &&
                Self.current(call.eoa) && Self.now() < call.deadline
        }
        reply(ack) { [weak self, weak call] in
            guard let self, let call, valid() else { return }
            self.activateInAppAnswerAudio(for: call)
            let authorization = call.authorization
            let eoa = call.eoa
            let deadline = call.deadline
            // PROTOCOL-B6 §5.1: the callee picks its two receive relays from the verified table before accept is built.
            self.relayIO(eoa, call.peer).routes { [weak self, weak call] table in
                DispatchQueue.main.async {
                    guard let self, let call, valid(),
                          let relays = VoiceV4RelayRule.pickAcceptRelays(table, sdk: VoiceV4RelaySDKPin.production) else {
                        if let call, self?.call === call { self?.finish(call, cause: nil) }
                        return
                    }
                    self.answerFactory.create(offer: call.offer, eoa: call.eoa, generation: generation, relays: relays,
                        currentlyAuthorized: {
                            authorization.isValid() && Self.current(eoa) && Self.signerUsable(eoa) && Self.now() < deadline
                        }) { result in
                        DispatchQueue.main.async {
                            guard valid(), let identity = call.identity,
                                  let digest = BeamioVoiceV4.offerSignatureSHA256(call.offer),
                                  case .success(let accept) = result else {
                                if self.call === call { self.finish(call, cause: nil, systemFailed: true) }
                                return
                            }
                            // Relay announce §5.2: hold the accept; it leaves from the transport's own-listens callback.
                            call.pendingAccept = identity.merging(["action": "voiceV4AcceptReady", "offerSigSha256": digest,
                                                                   "accept": accept]) { _, new in new }
                            guard valid(), self.openTransport(for: call, accept: accept) else {
                                call.pendingAccept = nil
                                if self.call === call { self.finish(call, cause: nil) }
                                return
                            }
                        }
                    }
                }
            }
        }
    }

    /// Activate the call session here only when CallKit did not answer this call
    /// and didActivate has not arrived. CallKit-answered calls wait for didActivate. The engine and player start
    /// when the call becomes active (`startAudio`), through the same once-per-call gate.
    private func activateInAppAnswerAudio(for call: Call) {
        guard VoiceV4InAppAudioPolicy.shouldActivateInApp(answeredByCallKit: call.answeredByCallKit,
                                                          sessionActive: audioGate.sessionActive) else { return }
        do {
            try VoiceV4Audio.configureAndActivateCallSession()
            audioGate.sessionActivated()
            appActivatedSession = true
        } catch {
            NSLog("[VoiceV4Audio] in-app answer audio session activation failed: %@", error.localizedDescription)
        }
    }

    /// Ready/announce values from accept ev/eV: upper-case keyID of each channel's relayArmor (pin 77a3b5c).
    static func acceptRelays(_ accept: [String: Any]) -> [String: String] {
        var out: [String: String] = [:]
        for role in ["ev", "eV"] {
            if let channel = accept[role] as? [String: Any],
               let armor = channel["relayArmor"] as? String,
               let keyID = VoiceV4RelayKeyIds.keyID(for: armor) {
                out[role] = keyID
            }
        }
        return out
    }

    private func pending(_ call: Call, matching body: [String: Any]) -> Bool {
        call.role == .callee && call.started && !call.authorized && call.matches(body) &&
            Self.current(call.eoa) && Self.now() < call.deadline
    }

    private func openTransport(for call: Call, accept: [String: Any]) -> Bool {
        guard call.transport == nil, let generation = call.generation,
              let signature = accept["sig"] as? String,
              let session = VoiceV4RuntimeSession(role: call.role, offer: call.offer,
                  accept: accept, eoa: call.eoa, generation: generation, nowMs: Self.now(),
                  verification: verification) else { return false }
        var callerListenPick: [String: String] = [:]
        if call.role == .caller {
            guard self.call === call, call.generation == generation,
                  let cvOffer = call.offer["cv"] as? [String: Any],
                  let cVOffer = call.offer["cV"] as? [String: Any],
                  let cvArmor = cvOffer["relayArmor"] as? String,
                  let cVArmor = cVOffer["relayArmor"] as? String,
                  let cvKey = VoiceV4RelayKeyIds.keyID(for: cvArmor), !cvKey.isEmpty,
                  let cVKey = VoiceV4RelayKeyIds.keyID(for: cVArmor), !cVKey.isEmpty
            else { return false }
            callerListenPick = ["cv": cvKey, "cV": cVKey]
        }
        let transport = VoiceV4RelayTransport(session: session, deadlineMs: call.deadline,
            io: relayIO(call.eoa, call.peer),
            announced: call.role == .caller ? Self.acceptRelays(accept) : [:],
            listenPick: call.role == .callee ? Self.acceptRelays(accept) : callerListenPick,
            onOwnListensReady: { [weak self, weak call] in
                guard let self, let call, self.call === call, let pending = call.pendingAccept else { return }
                call.pendingAccept = nil
                guard call.authorized, Self.current(call.eoa), Self.now() < call.deadline else { return }
                if call.coldNative {
                    // H38: a cold native accept goes up natively only; a resident or late page never sends a second one.
                    if let uplink = VoiceV4ColdAccept.uplink {
                        call.coldAcceptPosted = true
                        uplink(call.offer, pending)
                    } else { VoiceV4SilentLog.point("cold_uplink_unwired") }
                    return
                }
                self.send(pending)
            }) { [weak self, weak call] event in
                guard let self, let call, self.call === call else { return }
                self.receive(event, callId: call.callId, sessionId: call.sessionId)
            }
        call.transport = transport
        makeAudioReorder()
        call.acceptSignature = signature
        transport.start()
        return true
    }

    /// One fixed point per call: the first audio frame that reached the ingest. Enumerated kind only.
    private func noteFirstAudioFrame(_ call: Call, kind: String) {
        guard !call.firstAudioLogged else { return }
        call.firstAudioLogged = true
        VoiceV4DiagLog.event("rx_first_audio", "kind=\(kind)")
    }

    /// CallKit didActivate (true) or didDeactivate (false).
    func audioActive(_ active: Bool) {
        if active {
            audioGate.sessionActivated()
            startAudio()
        } else {
            audioGate.sessionDeactivated()
            audio.stop()
        }
    }

    func mute(_ muted: Bool) {
        captureMuted = muted
        if muted { call?.opus?.resetTimeline() }
        audio.setMuted(muted)
    }

    private func startAudio() {
        guard let call, call.active, Self.current(call.eoa), audioGate.claimStart(callActive: call.active) else { return }
        audio.setOpusActive { [weak self, weak call] in
            guard let self, let call, let bridge = call.opus else { return false }
            return self.captureRoute(bridge) == .bopu
        }
        audio.start { [weak self, weak call] payload in
            guard let self, let call else { return }
            self.sendCaptured(payload, call: call)
        }
    }

    /// One event from the transport of the call named here. An event of any other call is ignored.
    func receive(_ event: VoiceV4RelayTransport.Event, callId: String, sessionId: String) {
        guard let call, owns(callId: callId, sessionId: sessionId) else { return }
        receive(event, for: call)
    }

    private func receive(_ event: VoiceV4RelayTransport.Event, for call: Call) {
        guard Self.current(call.eoa) else { finish(call, cause: nil); return }
        switch event {
        case .active:
            call.active = true
            // Protocol 5A: the SDK admits the peer's post-connect voice_end only for a marked-active call.
            BeamioConetChatModule.voiceV4MarkActive(callId: call.callId, sessionId: call.sessionId)
            system.connected(call.callId, call.sessionId, call.role == .caller)
            startOpus(call)
            startAudio()
            if let identity = call.identity {
                send(identity.merging(["action": "voiceV4CallPhase", "phase": "active"]) { _, new in new })
            }
        case .media(let kind, let sequence, let captureMs, let payload):
            if kind == 0 {
                let sourceBefore = call.rxAudio.source
                let action = call.rxAudio.route(payload: payload, seq: sequence, localOpusAvailable: call.opus != nil && !call.opusFailed,
                                                localOpusCommitted: call.opus?.media.audioUsesBOPU ?? false)
                if call.rxAudio.source == .opus, sourceBefore != .opus {
                    // Switching to the Opus source clears the PCM route's queue, so no two sources play together.
                    makeAudioReorder()
                }
                switch action {
                case .opusIngest:
                    noteFirstAudioFrame(call, kind: "opus")
                    // The BOPU audio time is the authenticated CVC2 header captureMs (never `sequence`).
                    call.opus?.ingest(payload, captureMs: captureMs, nowMs: VoiceV4OpusMediaBridge.monotonicMs())
                    audioReorder?.markNonAudio(sequence: sequence)
                case .bpcmReorder:
                    noteFirstAudioFrame(call, kind: "bpcm")
                    audioReorder?.accept(sequence: sequence, payload: payload)
                case .heartbeat:
                    call.heartbeatsSeen += 1
                    audioReorder?.markNonAudio(sequence: sequence)
                case .dropOpusUnavailable:
                    call.bopuDroppedUnavailable += 1
                    audioReorder?.markNonAudio(sequence: sequence)
                case .lateDropped:
                    // Sent before the source switch and arrived late: dropped, no source or buffer change.
                    audioReorder?.markNonAudio(sequence: sequence)
                }
            } else if kind == 1, !call.peerVideoGate.accept(frameMs: Int64(clamping: captureMs)) {
                // Captured at or before the peer's "camera off": a late picture, dropped before any decode.
                return
            } else if kind == 1, VoiceV4VideoFrameRule.isBV01(payload) {
                receiveBV01(payload, call: call)
            } else {
                system.mediaReceived(kind, payload)
            }
        case .unsignedControl(let text):
            guard call.active else { return }
            let admission = BeamioVoiceV4.admitUnsignedMediaControl(text: text, callId: call.callId,
                sessionId: call.sessionId, peerFrom: call.peer, active: true, nowMs: VoiceV4OpusMediaBridge.wallMs())
            guard case .accepted(let type) = admission else { return }
            if type == "voice_video_enable_v1" || type == "voice_video_disable_v1" {
                applyPeerVideo(text, enabled: type == "voice_video_enable_v1", call: call)
                return
            }
            guard call.opus != nil else { return }
            if type == "voice_video_pli_v1" {
                // The peer lost sync on our BV01 stream: the next frame becomes a keyframe (rate-limited in the SDK).
                let sender = call.bv01Sender
                let nowMs = VoiceV4OpusMediaBridge.wallMs()
                Self.bv01Queue.async { _ = sender?.respondToPli(nowMs: nowMs) }
                return
            }
            guard type == "voice_media_caps_v1" else { return }
            if let reply = call.opus?.media.applyPeerCaps(text, peerFrom: call.peer,
                                                          nowMs: VoiceV4OpusMediaBridge.wallMs()) {
                sendCapsOrPli(reply, call: call)
            }
        case .nonAudio(let sequence):
            audioReorder?.markNonAudio(sequence: sequence)
        case .terminal(let cause):
            finish(call, cause: cause)
        case .setupFailed:
            finish(call, cause: VoiceV4RelayRule.setupFailureCause)
        }
    }

    private func sendCaptured(_ payload: Data, call: Call) {
        guard let bridge = call.opus else {
            call.transport?.sendCapturedAudio(payload)
            return
        }
        let route = captureRoute(bridge)
        VoiceV4HostCall.setBV01Send(bridge.media.videoUsesBV01)
        guard route == .bopu else {
            bridge.resetTimeline()
            call.transport?.sendCapturedAudio(payload)
            return
        }
        let pcm = VoiceV4OpusMediaBridge.samples(
            fromLittleEndian: payload.dropFirst(VoiceV4OpusMediaBridge.bpcmHeaderBytes))
        do {
            for frame in try bridge.encodeCapture(pcm) {
                call.transport?.sendCapturedAudio(frame.container, captureMs: Int64(frame.tickMs))
            }
        } catch {
            opusFailed(bridge, call: call)
        }
    }

    /// Commits a pending codec switch at this frame boundary and returns the route of captured audio.
    private func captureRoute(_ bridge: VoiceV4OpusMediaBridge) -> VoiceV4OpusMediaBridge.Route {
        _ = bridge.media.frameBoundary()
        return VoiceV4OpusMediaBridge.captureRoute(bopuCommitted: bridge.media.audioUsesBOPU, muted: captureMuted)
    }

    private func makeAudioReorder() {
        audioReorder?.close()
        audioReorder = VoiceV4AudioReorderQueue { [weak self] frames in
            guard let self else { return }
            for frame in frames {
                self.audio.play(frame.payload)
                self.system.mediaReceived(0, frame.payload)
            }
        }
    }

    /// Capability announces (including the audio codec degrade notice) and keyframe requests take their own in-flight
    /// limit, as the camera switch does (clause 第七十一款 ①).
    private func sendCapsOrPli(_ text: String, call: Call) {
        call.transport?.sendControl(Data(text.utf8))
    }

    private func opusFailed(_ bridge: VoiceV4OpusMediaBridge, call: Call) {
        call.opusFailed = true
        if let text = bridge.media.localAudioCodecFailed(nowMs: VoiceV4OpusMediaBridge.wallMs()) {
            sendCapsOrPli(text, call: call)
        }
    }

    private func startOpus(_ call: Call) {
        guard call.opus == nil else { return }
        opusGeneration += 1
        guard let bridge = try? VoiceV4OpusMediaBridge(generation: opusGeneration) else { return }
        call.opus = bridge
        // BV01 is announced only in a V4 call that has the BV01 path wired (r3b).
        BeamioVoiceBV01.advertiseEnabled = true
        bridge.media.markActive(callId: call.callId, sessionId: call.sessionId, localAddress: call.eoa,
                                nowMs: VoiceV4OpusMediaBridge.wallMs())
        let period = VoiceV4OpusMediaBridge.frameMs
        let timer = DispatchSource.makeTimerSource(queue: .main)
        call.opusPump = timer
        timer.schedule(deadline: .now() + .milliseconds(Int(period)), repeating: .milliseconds(Int(period)))
        timer.setEventHandler { [weak self, weak call] in
            guard let self, let call, !call.finished, let bridge = call.opus else { return }
            if let text = bridge.media.capsDue(nowMs: VoiceV4OpusMediaBridge.wallMs()) {
                self.sendCapsOrPli(text, call: call)
            }
            do {
                // The pump runs on the playout clock. While the PCM route is the source, its output is discarded,
                // which empties the Opus buffer (addendum rx-tx-decouple, rule 3).
                let pcm = try bridge.playout(nowMs: VoiceV4OpusMediaBridge.monotonicMs())
                if call.rxAudio.source == .opus, !pcm.isEmpty { self.audio.play(VoiceV4OpusMediaBridge.playoutPayload(pcm, rate: VoiceV4OpusMediaBridge.hostRate)) }
            } catch {
                self.opusFailed(bridge, call: call)
            }
        }
        timer.resume()
    }

    /// One BJPG picture of the local camera. It is stamped here, not later in the transport.
    func sendVideo(_ payload: Data) {
        guard let call, Self.current(call.eoa) else { return }
        sendPicture(call) { captureMs in system.sendBJPG(call.transport, payload, captureMs) }
    }

    /// The only way a local picture leaves. `localVideoChanged` runs on the main queue too, and the check and the
    /// stamp are one turn of it: a picture stamped here is never later than a following "off", and after a new "on"
    /// every picture is later than the last "off". No lock is taken.
    private func sendPicture(_ call: Call, _ send: (Int64) -> Void) {
        guard !call.localVideoOff else { return }
        let captureMs = max(system.videoClock(), call.lastVideoOffMs + 1)
        call.lastPictureMs = max(call.lastPictureMs, captureMs)
        send(captureMs)
    }

    /// Serial queue for BV01 encode and PLI response. Keeps the encoder off the main queue.
    private static let bv01Queue = DispatchQueue(label: "beamio.voice.v4.bv01")
    private static let bv01Lock = NSLock()
    private static var bv01SendOn = false
    private static let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    /// True while the current V4 call's committed video decision is BV01. The capture queue reads it per frame.
    static var bv01SendActive: Bool {
        bv01Lock.lock()
        defer { bv01Lock.unlock() }
        return bv01SendOn
    }

    static func setBV01Send(_ on: Bool) {
        bv01Lock.lock()
        defer { bv01Lock.unlock() }
        bv01SendOn = on
    }

    /// BV01 send (r3b): one camera pixel buffer becomes one whole frame on the V4 video channel, or nothing.
    /// Slots are reserved before encoding; a frame the transport cannot take whole is skipped without encoding.
    func sendVideoPixelBuffer(_ pixel: CVPixelBuffer) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let call = self.call, call.active, Self.current(call.eoa) else { return }
            self.sendPicture(call) { captureMs in self.encodePicture(pixel, call: call, captureMs: captureMs) }
        }
    }

    private func encodePicture(_ pixel: CVPixelBuffer, call: Call, captureMs: Int64) {
        guard let output = system.bv01Output(call.transport, call.opus?.media.videoUsesBV01 == true),
              output.slots.reserve(VoiceV4VideoFrameRule.frameMaxPackets) else { return }
        let sender = call.bv01Sender ?? BeamioVoiceBV01VideoSender()
        call.bv01Sender = sender
        Self.bv01Queue.async {
            let packets: [[UInt8]]
            do {
                packets = try sender.packets(for: pixel, captureMs: UInt64(max(0, captureMs)), nowMs: captureMs)
            } catch {
                output.slots.release(VoiceV4VideoFrameRule.frameMaxPackets)
                return
            }
            let spare = VoiceV4VideoFrameRule.frameMaxPackets - packets.count
            if spare > 0 { output.slots.release(spare) }
            guard !packets.isEmpty else { return }
            output.send(packets.map { Data($0) }, captureMs) {
                // Post-encode drop (r3c): the next frame must be a keyframe; the SDK rate-limits the request.
                Self.bv01Queue.async { _ = sender.respondToPli(nowMs: VoiceV4OpusMediaBridge.wallMs()) }
            }
        }
    }

    /// Serial queue for BV01 reassembly, decode and the keyframe check (r3c). Audio stays on the main queue.
    private static let bv01RxQueue = DispatchQueue(label: "beamio.voice.v4.bv01.rx")

    /// BV01 receive (r3c): the SDK reassembles and decodes on `bv01RxQueue`, never on the main queue that carries audio.
    /// Pictures and the keyframe request return to main; the request goes out through `sendCapsOrPli`.
    private func receiveBV01(_ payload: Data, call: Call) {
        let rx = call.bv01Receiver ?? BeamioVoiceBV01VideoReceiver()
        call.bv01Receiver = rx
        let callId = call.callId
        let sessionId = call.sessionId
        let from = call.eoa
        let atMs = VoiceV4OpusMediaBridge.wallMs()
        let packet = [UInt8](payload)
        let epoch = call.peerVideoEpoch
        Self.bv01RxQueue.async {
            let pictures = rx.ingest(packet: packet, callId: callId, direction: "peer", atMs: atMs)
            let pliText = rx.takePliControlIfAllowed(callId: callId, sessionId: sessionId, from: from, nowMs: atMs)
            var images: [UIImage] = []
            for pixel in pictures {
                let ci = CIImage(cvPixelBuffer: pixel)
                if let cg = Self.ciContext.createCGImage(ci, from: ci.extent) {
                    images.append(UIImage(cgImage: cg))
                }
            }
            DispatchQueue.main.async { [weak self, weak call] in
                guard let self, let call, !call.finished, self.call === call else { return }
                guard call.peerVideoEpoch == epoch else { return }
                for image in images { self.system.decodedVideo(image) }
                VoiceV4BV01Control.forward(pliText) { self.sendCapsOrPli($0, call: call) }
            }
        }
    }

    /// An admitted peer camera switch. "Off" drops pictures still in decode and the held BV01 frames at once.
    private func applyPeerVideo(_ text: String, enabled: Bool, call: Call) {
        let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
        let at = ((object?["at"] ?? object?["timestamp"]) as? NSNumber)?.int64Value ?? 0
        guard call.peerVideoGate.apply(enable: enabled, timestamp: at) else { return }
        if !enabled {
            call.peerVideoEpoch += 1
            call.bv01Receiver = nil
        }
        system.peerVideo(enabled)
    }

    /// The local camera was switched on or off. Only a connected V4 call tells its peer. "Off" is sent three times
    /// with one `at`; a later switch, the end of the call or the next call cancels the repeats not yet sent.
    func localVideoChanged(enabled: Bool) {
        guard let call, call.active, !call.finished, Self.current(call.eoa) else { return }
        call.localVideoOff = !enabled
        call.localVideoGeneration += 1
        let generation = call.localVideoGeneration
        // "Off" is never stamped before a picture already stamped; "on" is stamped after the last "off".
        let at = max(system.videoClock(), enabled ? call.lastVideoOffMs + 1 : call.lastPictureMs)
        if !enabled { call.lastVideoOffMs = at }
        var object: [String: Any] = [
            "type": enabled ? "voice_video_enable_v1" : "voice_video_disable_v1",
            "callId": call.callId, "sessionId": call.sessionId, "from": call.eoa,
            "at": at,
        ]
        if enabled { object["v"] = call.opus?.media.videoUsesBV01 == true ? 3 : 2 }
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return }
        let text = String(decoding: data, as: UTF8.self)
        system.videoControl(call.transport, text)
        guard !enabled else { return }
        for delay in BeamioPeerVideoGate.offRepeatMs where delay > 0 {
            system.repeatLater(delay) { [weak self, weak call] in
                guard let self, let call, self.call === call, !call.finished,
                      call.localVideoGeneration == generation else { return }
                self.system.videoControl(call.transport, text)
            }
        }
    }

    func hangup(_ body: [String: Any]) -> Bool {
        guard let call, call.matches(body), call.active, Self.current(call.eoa) else {
            return false
        }
        finish(call, cause: .localHangup)
        return true
    }

    func cancelBeforeSetup(callId: String, sessionId: String) -> Bool {
        guard let call, owns(callId: callId, sessionId: sessionId), !call.active else { return false }
        finish(call, cause: .localHangup)
        return true
    }

    /// H43 B2: web `endSystemCall` means "end a call the user has not answered". A callee call answered natively is left
    /// alone: the page is never told of that answer, so its ring timeout still sends this. The native surfaces, the peer
    /// and an account change still end such a call.
    func keepsNativeAnswerFromPage(callId: String, sessionId: String) -> Bool {
        guard let call, owns(callId: callId, sessionId: sessionId) else { return false }
        return call.role == .callee && call.coldNative && Self.current(call.eoa)
    }

    /// Web `endSystemCall` for this device's own outgoing call that has not connected: ends the ring-back and the system
    /// call once. A callee's ring is not reached here, and a connected call is left alone (`cancelBeforeSetup` checks both).
    func cancelOutgoingBeforeSetup(callId: String, sessionId: String) -> Bool {
        guard let call, call.role == .caller else { return false }
        return cancelBeforeSetup(callId: callId, sessionId: sessionId)
    }

    func forgetAbandonedOffer(sid: String) {
        guard let call, call.role == .caller, !call.started,
              ["cv", "cV"].contains(where: {
                  (call.offer[$0] as? [String: Any])?["sid"] as? String == sid
              }) else { return }
        finish(call, cause: .localHangup)
    }

    /// `userDeclined` is true only when the user ended the ring on the system surface or the lock screen. The bootstrap
    /// passes false for a silent local end and for a CallKit end at the system ring time (a timeout).
    func systemEnded(callId: String, sessionId: String, userDeclined: Bool = false,
                     fulfill: @escaping () -> Void = {}) {
        guard let call, owns(callId: callId, sessionId: sessionId) else {
            fulfill()
            return
        }
        // Before connecting, a user decline sends one reject ahead of the local end. Past the local deadline the
        // end is a timeout, which sends nothing.
        if userDeclined, call.role == .callee, !call.started, Self.now() < call.deadline {
            VoiceV4PreconnectRejectSender.sendOnce(offer: call.offer, reason: "declined", prepared: call.preparedDeclined)
        }
        finish(call, cause: .localHangup, endSystem: false, fulfill: fulfill)
    }

    func hangUpFromCallScreen(callId: String, sessionId: String) -> Bool {
        guard let call, owns(callId: callId, sessionId: sessionId) else { return false }
        finish(call, cause: .localHangup, fulfill: {})
        return true
    }

    func systemReset() {
        if let call { finish(call, cause: nil, endSystem: false) }
        pendingCancels.removeAll()
        audioActive(false)
    }

    private func finish(_ call: Call, cause: VoiceV4RuntimeSession.Terminal?, endSystem: Bool = true,
                        fulfill: (() -> Void)? = nil, outcome: String? = nil, systemFailed: Bool = false) {
        guard self.call === call else { return }
        if !call.active {
            // H37-B: a finish before the call connected. Fixed codes only: no account, key, address or content.
            VoiceV4SilentLog.point(cause == nil ? "pre_connect_finish_no_cause" : "pre_connect_finish_with_cause")
        }
        call.finished = true
        BeamioConetChatModule.voiceV4MarkEnded(callId: call.callId, sessionId: call.sessionId)
        self.call = nil
        call.authorization.cancel()
        deadlineTimer?.cancel()
        deadlineTimer = nil
        call.opusPump?.cancel()
        call.opusPump = nil
        call.opus?.close()
        call.opus = nil
        call.bv01Sender = nil
        call.bv01Receiver = nil
        VoiceV4HostCall.setBV01Send(false)
        // advertiseEnabled is read only by the SDK caps gate (canAdvertise); it is cleared when the V4 call ends (r3c).
        BeamioVoiceBV01.advertiseEnabled = false
        // Read before callEnded() clears the gate: CallKit may have activated the session before call.started.
        let audioSessionWasActive = audioGate.sessionActive
        audio.stop()
        audioReorder?.close()
        audioReorder = nil
        audio.setMuted(false)
        audioGate.callEnded()
        system.closeSurface(call.callId)
        if endSystem {
            if systemFailed { system.endFailed(call.callId, call.sessionId) } else { system.end(call.callId, call.sessionId) }
        }
        fulfill?()
        if VoiceV4InAppAudioPolicy.shouldDeactivateSystemAudio(started: call.started, sessionActive: audioSessionWasActive) {
            system.deactivateAudio()
        }
        if VoiceV4InAppAudioPolicy.shouldReleaseOwnSession(appActivated: appActivatedSession) {
            appActivatedSession = false
            VoiceV4Audio.releaseOwnCallSession()
        }

        BeamioNativeVoiceSignaling.markStrictEnded(callId: call.callId, sessionId: call.sessionId, owner: call.eoa)
        // H43 B1: the page never sends for a natively sent accept. A local end or a failure before active tells the
        // caller once; an end from the peer, an account change and a system reset tell nobody.
        if call.coldAcceptPosted, !call.active, cause == .localHangup || cause == .connectionLost,
           Self.current(call.eoa) {
            call.transport?.sendPreActiveEnd()
        }
        call.transport?.stop(notifyPeer: cause == .localHangup && call.active && Self.current(call.eoa))
        call.clearOwnOffer?()
        if call.role == .callee { answerFactory.reset() }
        BeamioPasscodeSession.shared.unbindIncomingCall(callId: call.callId)
        if let identity = call.identity, let cause {
            if fulfill != nil, call.active {
                // The page may send its one matching intent back. This call
                // is already terminal, so the intent has no network effect.
                let event = identity.merging(["type": "nativeCallHangup", "reason": cause.rawValue,
                                              "at": Self.now()]) { _, new in new }
                send(["action": "chatModuleEvent", "event": event])
            }
            send(identity.merging(["action": "voiceV4Terminal", "cause": cause.rawValue]) { _, new in new })
        } else if let outcome {
            system.outcomeEvent(outcome, call.callId, call.sessionId)
        } else {
            system.legacyEnded(call.callId, call.sessionId)
        }
    }

    private func startDeadline(for call: Call) {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        deadlineTimer = timer
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self, weak call] in
            guard let self, let call, self.call === call else { return }
            if !Self.current(call.eoa) || (!call.active && Self.now() >= call.deadline) {
                self.finish(call, cause: VoiceV4RelayRule.setupFailureCause)
            }
        }
        timer.resume()
    }

    private func send(_ payload: [String: Any], then: (() -> Void)? = nil) { emit?(payload, then) }
    private static func now() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }
    private static func current(_ eoa: String) -> Bool {
        let normalized = eoa.lowercased()
        return OfferV4Verifier.address(normalized) && BeamioNativeAccountPointer.get().lowercased() == normalized
    }

    private static func signerUsable(_ eoa: String) -> Bool {
        let state = BeamioPasscodeSession.shared.appState(eoa: eoa)
        return state == .noPasscode || state == .unlocked
    }
}

/// H38 §7.1/§7.2 (amended by H43) native accept gate. The app passcode locks the UI only: its state is not read here.
/// Tests replace the seams.
enum VoiceV4ColdAccept {
    /// Production: the SDK's chat gate. `signEip191` answers only in G2 (the session of the record account completed
    /// `init`); in G0/G1 it refuses, so such a call stays on the page path instead of failing after the answer.
    static var gate: () -> BeamioConetChatModule.NativeGate = { BeamioConetChatModule.nativeGate() }
    /// Production: the application state at answer time, read on the main thread (`answered` runs on the CXProvider
    /// delegate queue, which is main). A CallKit answer from the lock screen or the background is not `.active`.
    static var appIsActive: () -> Bool = { UIApplication.shared.applicationState == .active }
    /// Production: the native voice_call_accept_v1 uplink, once per call. Nil closes the path.
    static var uplink: ((_ offer: [String: Any], _ pending: [String: Any]) -> Void)? = { offer, pending in
        guard let accept = pending["accept"] as? [String: Any] else {
            VoiceV4SilentLog.point("cold_uplink_no_accept")
            return
        }
        VoiceV4ColdAcceptUplink.shared.send(offer: offer, accept: accept)
    }

    /// Native can sign for `eoa` now: the device account pointer names it, the chat gate is G2, and its key is there to
    /// read. Nothing is kept: the key bytes the check reads are wiped by the SDK.
    static func keyUsable(eoa: String) -> Bool {
        let account = eoa.lowercased()
        return BeamioNativeAccountPointer.get().lowercased() == account && gate() == .g2
            && BeamioNativeWallet.hasKey(eoa: account)
    }

    /// The path is open only with an uplink wired, the app not active and the key usable at answer time. The key is not
    /// read while the app is active.
    static func pathOpen(eoa: String) -> Bool {
        guard uplink != nil, !appIsActive() else { return false }
        return keyUsable(eoa: eoa)
    }
}

/// H38 GAP item 2: the native voice_call_accept_v1 uplink. Used only by the cold path. It mirrors the protected ringing
/// control: the accept is encrypted to the caller's temporary PGP key, sealed to the caller's pinned route with no push,
/// and posted once per call. The caller material comes from the SDK's existing pinned-key check. No new wire format.
final class VoiceV4ColdAcceptUplink {
    struct Dependencies {
        let prepareCallerMaterial: ([String: Any], @escaping (VoiceV4RingingSender.CallerMaterial?) -> Void) -> Void
        let encryptInner: (String, String, String) -> String?
        let sealChatMessage: (String, String, String, String, Bool) -> String?
        let postSealedChatMessage: (String, String) -> Bool

        static let live = Dependencies(
            prepareCallerMaterial: { offer, completion in
                BeamioConetChatModule.voiceV4PreparePreconnectReject(offer: offer, reason: "declined") { prepared in
                    completion(prepared.map {
                        VoiceV4RingingSender.CallerMaterial(localEoa: $0.localEoa, callerUserPgp: $0.callerUserPgp,
                                                            callerRoute: $0.callerRoute)
                    })
                }
            },
            encryptInner: { plaintext, armor, fingerprint in
                try? BeamioVoiceEphemeral.encryptInner(plaintext: plaintext, peerArmor: armor,
                                                      peerFingerprint: fingerprint).get()
            },
            sealChatMessage: { text, local, peerPgp, route, noPush in
                BeamioVoiceV3.sealChatMessage(text: text, localEoa: local, peerUserPgp: peerPgp,
                                              peerRoute: route, noPush: noPush)
            },
            postSealedChatMessage: { armor, route in
                BeamioVoiceV3.postSealedChatMessage(armor: armor, peerRoute: route)
            })
    }

    static let shared = VoiceV4ColdAcceptUplink(dependencies: .live)

    private let dependencies: Dependencies
    private let lock = NSLock()
    /// "callId:sessionId" of every accept this process has reserved. One accept per call, even if the page also tries.
    private var reserved = Set<String>()

    init(dependencies: Dependencies) {
        self.dependencies = dependencies
    }

    /// Seals and posts the verified accept for this offer's caller. Silent on every failure: no reject and no busy.
    func send(offer: [String: Any], accept: [String: Any]) {
        guard let callId = offer["callId"] as? String, OfferV4Verifier.hex32(callId),
              let sessionId = offer["sessionId"] as? String, OfferV4Verifier.hex32(sessionId),
              let caller = (offer["from"] as? String)?.lowercased(), OfferV4Verifier.address(caller),
              let local = (offer["to"] as? String)?.lowercased(), OfferV4Verifier.address(local),
              let cv = offer["cv"] as? [String: Any],
              let armor = cv["tempPgpArmor"] as? String, !armor.isEmpty,
              let fingerprint = cv["tempPgpFpr"] as? String,
              fingerprint.range(of: "^[0-9a-f]{40}$", options: .regularExpression) != nil,
              let data = try? JSONSerialization.data(withJSONObject: accept, options: [.sortedKeys]),
              let plaintext = String(data: data, encoding: .utf8)
        else {
            VoiceV4SilentLog.point("cold_uplink_bad_input")
            return
        }
        let id = "\(callId):\(sessionId)"
        lock.lock()
        let fresh = reserved.insert(id).inserted
        lock.unlock()
        guard fresh else {
            VoiceV4SilentLog.point("cold_uplink_duplicate")
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            self.dependencies.prepareCallerMaterial(offer) { material in
                DispatchQueue.global(qos: .userInitiated).async {
                    guard let material, material.localEoa.lowercased() == local,
                          !material.callerUserPgp.isEmpty, !material.callerRoute.isEmpty,
                          let inner = self.dependencies.encryptInner(plaintext, armor, fingerprint),
                          let sealed = self.dependencies.sealChatMessage(inner, local,
                              material.callerUserPgp, material.callerRoute, true),
                          self.dependencies.postSealedChatMessage(sealed, material.callerRoute)
                    else {
                        VoiceV4SilentLog.point("cold_uplink_not_posted")
                        return
                    }
                }
            }
        }
    }
}

/// Fixed-code silent-path logs (H37-B, D3). A code names a point only: no account, key, address, content or call id.
enum VoiceV4SilentLog {
    static func point(_ code: String) {
        NSLog("[VoiceV4] silent point=%@", code)
    }
}

/// H46 rework: the verdict wait of a cold accept. Polls on a background queue. The clock, the sleep, the verdict and the
/// liveness are parameters, so the tests drive it with an injected clock.
enum VoiceV4AcceptVerdictWait {
    /// The one predicate of both the refusal before createAccept and the result gate: the latest verdict is known, is not
    /// unconfirmed, and closes the call. unconfirmed and pass do not refuse; the SDK recheck decides those.
    static func refuses(_ verdict: String?, closes: (String) -> Bool) -> Bool {
        guard let verdict else { return false }
        return verdict != "unconfirmed" && closes(verdict)
    }

    enum Outcome: Equatable {
        case verdict(String)
        case timedOut
        case cancelled
    }

    /// The most the accept waits for the first verdict (t0 + 8 s). Route lookup is not bounded by it.
    static let defaultTimeoutMs: Int64 = 8_000

    static func run(timeoutMs: Int64, pollMs: Int64 = 50, now: () -> Int64, sleep: (Int64) -> Void,
                    latest: () -> String?, alive: () -> Bool) -> Outcome {
        let until = now() + timeoutMs
        while true {
            if !alive() { return .cancelled }
            if let verdict = latest() { return .verdict(verdict) }
            let left = until - now()
            if left <= 0 { return .timedOut }
            sleep(min(pollMs, left))
        }
    }

    /// Whether the accept stops without creating: a cancelled call, or a deny verdict. unconfirmed and pass go on
    /// (the SDK rechecks an unconfirmed key itself, at most 4 s).
    static func refusesCreate(_ outcome: Outcome, closes: (String) -> Bool) -> Bool {
        switch outcome {
        case .cancelled: return true
        case .timedOut: return false
        case .verdict(let verdict): return refuses(verdict, closes: closes)
        }
    }
}

/// H46 rework: the admission gate for a createAccept result that returned to main. A result is used only while the
/// same call is live and its current verdict is not non-pass; otherwise it is dropped and the call is finished.
enum VoiceV4AcceptResultGate {
    static func admits(sameCall: Bool, alive: Bool, callId: String, sessionId: String) -> Bool {
        let verdict = BeamioCallKeyVerdictClose.latestVerdict(callId: callId, sessionId: sessionId)
        let refused = VoiceV4AcceptVerdictWait.refuses(verdict, closes: BeamioCallKeyVerdictClose.closes(verdict:))
        return sameCall && alive && !refused
    }
}

/// A lock-protected single value handed from a background queue to the main join.
final class VoiceV4AcceptSlot<T> {
    private let lock = NSLock()
    private var value: T?

    func set(_ newValue: T) {
        lock.lock()
        value = newValue
        lock.unlock()
    }

    func get() -> T? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}
