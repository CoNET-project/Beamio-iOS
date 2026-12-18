import ConetChatSDK
import CoreFoundation
import Foundation

/// Contract r5 state for one native call. Network I/O and the audio device are
/// supplied by the host; only authenticated inputs can advance this state.
final class VoiceV4RuntimeSession {
    enum Role { case caller, callee }
    enum Terminal: String { case authenticatedPeerEnd = "authenticated_peer_end", localHangup = "local_hangup", connectionLost = "connection_lost" }
    enum Input: Equatable {
        case media(channel: String, kind: UInt8, sequence: UInt32, captureMs: UInt64, payload: Data)
        case ready(channel: String, relays: BeamioVoiceV4.ReadyRelays, sequence: UInt32)
        case ended(channel: String, sequence: UInt32)
        case unsignedControl(channel: String, text: String)
    }

    let role: Role
    let offer: [String: Any]
    let accept: [String: Any]
    let eoa: String
    let generation: String
    let callId: String
    let sessionId: String
    let ownSids: [String]
    private let verification: VoiceV4VerificationDependency
    private let receivers: [String: VoiceV4RelayReceive]
    private let lock = NSLock()
    private var sendSequences: [String: VoiceV4Sequence] = [:]
    private var controlSequences: [String: Int64] = [:]
    private var controlBusy = Set<String>()
    private var listenReady = Set<String>()
    private var peerReady = Set<String>()
    private var isActive = false
    private var terminal: Terminal?
    private var lastPeerMs: Int64?
    private var lastAcceptedUplinkMs: Int64?

    init?(role: Role, offer: [String: Any], accept: [String: Any], eoa: String,
          generation: String, nowMs: Int64, verification: VoiceV4VerificationDependency) {
        guard OfferV4Verifier.hex32(generation),
              let caller = offer["from"] as? String,
              let callee = offer["to"] as? String,
              eoa == (role == .caller ? caller : callee),
              let callId = offer["callId"] as? String,
              let sessionId = offer["sessionId"] as? String,
              verification.verifyOffer(offer, callee, nowMs),
              verification.verifyAccept(accept, offer, caller, nowMs)
        else { return nil }
        let ownNames = role == .caller ? ["cv", "cV"] : ["ev", "eV"]
        var receivers: [String: VoiceV4RelayReceive] = [:]
        for name in ownNames {
            guard let receiver = VoiceV4RelayReceive(channel: name, offer: offer,
                    accept: accept, localEoa: eoa, nowMs: nowMs,
                    verification: verification) else { return nil }
            receivers[name] = receiver
        }
        self.role = role
        self.offer = offer
        self.accept = accept
        self.eoa = eoa
        self.generation = generation
        self.callId = callId
        self.sessionId = sessionId
        self.receivers = receivers
        self.ownSids = ownNames.compactMap { receivers[$0]?.sid }
        self.verification = verification
        for name in role == .caller ? ["ev", "eV"] : ["cv", "cV"] {
            sendSequences[name] = VoiceV4Sequence()
            controlSequences[name] = 0
        }
    }

    var active: Bool { lock.lock(); defer { lock.unlock() }; return isActive && terminal == nil }
    var ended: Bool { lock.lock(); defer { lock.unlock() }; return terminal != nil }
    var terminalCause: Terminal? { lock.lock(); defer { lock.unlock() }; return terminal }

    /// P13 / pin 77a3b5c: pay is signed by this side's EOA only and lives in voice_listen.
    /// First listen uses floor(offer.expiresAt/1000); a reopen (listenHandle already set) uses now+172500.
    static let reListenPayExtraSeconds: Int64 = 172_500

    func listenMaterial(channel: String, reListen: Bool = false, nowMs: Int64? = nil)
        -> (sid: String, wk: String, temp: String, pay: [String: Any])? {
        let now = nowMs ?? Int64(Date().timeIntervalSince1970 * 1000)
        guard let receiver = receivers[channel],
              let material = (channel.hasPrefix("c") ? offer : accept)[channel] as? [String: Any],
              let wk = material["wk"] as? String, let temp = material["temp"] as? String,
              let expiresAt = OfferV4Verifier.integer(offer["expiresAt"]) else { return nil }
        let notAfter = reListen ? (now / 1000 + Self.reListenPayExtraSeconds) : (expiresAt / 1000)
        let draft: [String: Any] = [
            "role": channel, "temp": temp, "notAfter": notAfter, "maxBytes": 0, "maxSeconds": 0,
        ]
        // Cold-path listen pay must sign with a readable key record only (same semantics as
        // BeamioNativeWallet.signListenAuth): do not require page G2 / Session.ready, or VoIP
        // reopen when a key record exists without a page Session stalls with nil material.
        guard let canonical = BeamioVoiceV4.payCanonical(draft) else { return nil }
        let account = eoa.lowercased()
        guard var stored = BeamioNativeWallet.keyStore.read(eoa: account) else { return nil }
        var key = [UInt8](stored)
        for i in stored.indices { stored[i] = 0 }
        defer { for i in key.indices { key[i] = 0 } }
        guard BeamioNativeEthSigner.address(privateKey: key)?.lowercased() == account,
              let signature = BeamioNativeEthSigner.signEip191(privateKey: key, message: canonical)
        else { return nil }
        var pay = draft
        pay["sig"] = signature
        pay["payer"] = account
        return (receiver.sid, wk, temp, pay)
    }

    func noteListenClosed(channel: String) {
        lock.lock(); defer { lock.unlock() }
        listenReady.remove(channel)
    }

    func needsListenRecovery(nowMs: Int64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard terminal == nil, isActive, let lastPeerMs else { return false }
        return nowMs - lastPeerMs >= 8_000
    }

    /// SI's exact listen handshake; an HTTP open alone does not count.
    @discardableResult func noteListen(_ event: [String: Any], channel: String, nowMs: Int64) -> Bool {
        guard let receiver = receivers[channel],
              Self.strictTrue(event["ok"]),
              event["type"] as? String == "voice_ready",
              OfferV4Verifier.integer(event["listen"]) == 3,
              OfferV4Verifier.integer(event["v"]) == 2,
              event["sessionId"] as? String == receiver.sid else { return false }
        lock.lock(); defer { lock.unlock() }
        guard terminal == nil else { return false }
        listenReady.insert(channel)
        activateIfReady(nowMs: nowMs)
        return true
    }

    func receiveSSE(_ event: [String: Any], channel: String, nowMs: Int64) -> Input? {
        guard let receiver = receivers[channel],
              let decoded = receiver.receiveSSE(event, nowMs: nowMs) else { return nil }
        lock.lock(); defer { lock.unlock() }
        guard terminal == nil else { return nil }
        // Baseline 8ade657e: unsigned caps returned nil before `lastPeerMs = nowMs`, so caps never count as liveness.
        if case .unsignedControl(let text) = decoded { return .unsignedControl(channel: channel, text: text) }
        lastPeerMs = nowMs
        switch decoded {
        case .ready(let relays, let sequence):
            peerReady.insert(channel)
            activateIfReady(nowMs: nowMs)
            return .ready(channel: channel, relays: relays, sequence: sequence)
        case .media(let kind, let sequence, let captureMs, let payload):
            return isActive ? .media(channel: channel, kind: kind, sequence: sequence, captureMs: captureMs, payload: payload) : nil
        case .unsignedControl:
            return nil
        case .end(let sequence):
            terminal = .authenticatedPeerEnd
            isActive = false
            return .ended(channel: channel, sequence: sequence)
        }
    }

    /// Only explicit `{ok:true}` from a successful relay command refreshes uplink.
    func noteAcceptedUplink(_ reply: [String: Any], nowMs: Int64) {
        guard Self.strictTrue(reply["ok"]) else { return }
        lock.lock(); defer { lock.unlock() }
        if terminal == nil { lastAcceptedUplinkMs = nowMs }
    }

    @discardableResult func checkLoss(nowMs: Int64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard terminal == nil, isActive,
              let lastPeerMs, let lastAcceptedUplinkMs,
              VoiceV4CallPolicy.connectionLost(nowMs: nowMs, lastPeerMs: lastPeerMs,
                                               lastAcceptedUplinkMs: lastAcceptedUplinkMs)
        else { return false }
        terminal = .connectionLost
        isActive = false
        return true
    }

    @discardableResult func localEnd() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard terminal == nil else { return false }
        terminal = .localHangup
        isActive = false
        return true
    }

    func forgetOwnSids() {
        for sid in ownSids { VoiceV4SdkAdapter.forget(sid: sid) }
    }

    /// B6 §5.3, §5.4: ready carries this sender's two relay keyIDs (from relayArmor), covered by the frame signature.
    /// A callee's ready must match accept ev/eV relayArmor keyIDs. Any missing or malformed value fails closed.
    func sealReady(channel: String, voiceRelay: String?, videoRelay: String?, nowMs: Int64) -> Data? {
        guard let voice = voiceRelay, let video = videoRelay,
              BeamioVoiceV4.validRelay(voice), BeamioVoiceV4.validRelay(video) else { return nil }
        if role == .callee {
            guard let ev = accept["ev"] as? [String: Any], let eV = accept["eV"] as? [String: Any],
                  let evArmor = ev["relayArmor"] as? String,
                  let evKey = VoiceV4RelayKeyIds.keyID(for: evArmor), evKey == voice,
                  let eVArmor = eV["relayArmor"] as? String,
                  let eVKey = VoiceV4RelayKeyIds.keyID(for: eVArmor), eVKey == video
            else { return nil }
        }
        return sealControl("voice_channel_ready_v3", after: nil, channel: channel, nowMs: nowMs,
                           extra: ["voiceRelay": voice, "videoRelay": video])
    }

    /// The transport invokes this once after it commits a local terminal.
    /// It uses authenticated peer material and the EOA signer, independent of local sids.
    func sealLocalEnd(channel: String, nowMs: Int64) -> Data? {
        sealControl("voice_end_v1", after: .localHangup, channel: channel, nowMs: nowMs)
    }

    private func sealControl(_ type: String, after requiredTerminal: Terminal?, channel: String,
                             nowMs: Int64, extra: [String: Any] = [:]) -> Data? {
        guard let peerChannel = peerChannel(channel),
              let locator = Self.locator(peerChannel),
              let key = Self.key(peerChannel, "key"),
              let wk = Self.key(peerChannel, "wk") else { return nil }
        lock.lock()
        guard terminal == requiredTerminal, let sequence = sendSequences[channel],
              let prior = controlSequences[channel], prior < Int64.max - 1,
              requiredTerminal != nil || controlBusy.insert(channel).inserted
        else { lock.unlock(); return nil }
        let next = prior + 1
        lock.unlock()
        defer {
            if requiredTerminal == nil { lock.lock(); controlBusy.remove(channel); lock.unlock() }
        }
        var frame: [String: Any] = ["type": type, "callId": callId,
            "sessionId": sessionId, "from": eoa, "at": nowMs, "seq": next]
        for (key, value) in extra { frame[key] = value }
        guard let canonical = BeamioVoiceV4.frameCanonical(frame),
              let signature = try? BeamioConetChatSignBroker.requestEip191Sync(
                message: canonical, expectedEoa: eoa).get() else { return nil }
        frame["sig"] = signature
        lock.lock(); defer { lock.unlock() }
        guard terminal == requiredTerminal, controlSequences[channel] == prior else { return nil }
        guard let body = try? JSONSerialization.data(withJSONObject: frame),
              let headerSeq = sequence.takeSend() else { return nil }
        let outgoing = BeamioVoiceV4Chunk.Opened(kind: 2, role: role == .caller ? 0 : 1,
            flags: 0, seq: headerSeq, captureMs: UInt64(max(0, nowMs)),
            frameId: 0, fragIdx: 0, fragCnt: 1, data: body)
        guard let literal = try? BeamioVoiceV4Chunk.seal(locator: locator, key: key,
                                                          wk: wk, frame: outgoing) else { return nil }
        controlSequences[channel] = next
        return literal
    }

    func sealMedia(_ payload: Data, kind: UInt8, channel: String, nowMs: Int64) -> Data? {
        guard kind <= 2, (kind == 1) != channel.hasSuffix("v"),
              let peerChannel = peerChannel(channel),
              let locator = Self.locator(peerChannel),
              let key = Self.key(peerChannel, "key"),
              let wk = Self.key(peerChannel, "wk") else { return nil }
        lock.lock(); defer { lock.unlock() }
        guard terminal == nil, isActive,
              let headerSeq = sendSequences[channel]?.takeSend() else { return nil }
        let outgoing = BeamioVoiceV4Chunk.Opened(kind: kind, role: role == .caller ? 0 : 1,
            flags: 0, seq: headerSeq, captureMs: UInt64(max(0, nowMs)),
            frameId: headerSeq, fragIdx: 0, fragCnt: 1, data: payload)
        return try? BeamioVoiceV4Chunk.seal(locator: locator, key: key,
                                            wk: wk, frame: outgoing)
    }

    private func activateIfReady(nowMs: Int64) {
        guard !isActive, listenReady.count == 2, peerReady.count == 2 else { return }
        isActive = true
        lastPeerMs = nowMs
        lastAcceptedUplinkMs = nowMs
    }

    private func peerChannel(_ name: String) -> [String: Any]? {
        guard (role == .caller ? ["ev", "eV"] : ["cv", "cV"]).contains(name) else { return nil }
        return (name.hasPrefix("c") ? offer : accept)[name] as? [String: Any]
    }
    private static func key(_ channel: [String: Any], _ name: String) -> Data? {
        guard let text = channel[name] as? String,
              let decoded = Data(base64Encoded: text), decoded.count == 32,
              decoded.base64EncodedString() == text else { return nil }
        return decoded
    }
    private static func strictTrue(_ value: Any?) -> Bool {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) == CFBooleanGetTypeID() else { return false }
        return number.boolValue
    }
    private static func locator(_ channel: [String: Any]) -> Data? {
        guard let sid = channel["sid"] as? String, OfferV4Verifier.hex32(sid) else { return nil }
        var data = Data()
        for index in stride(from: 0, to: 32, by: 2) {
            let start = sid.index(sid.startIndex, offsetBy: index)
            guard let byte = UInt8(sid[start..<sid.index(start, offsetBy: 2)], radix: 16) else { return nil }
            data.append(byte)
        }
        return data
    }
}
