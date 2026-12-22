import ConetChatSDK
import Foundation

/// One verified call's HTTP/SSE transport. Mutable routing state and callbacks
/// are confined to the main queue. Crypto and blocking HTTP run off that queue.
/// Internal seam for PROTOCOL-B6 relay checks. The production adapter forwards domain validation to
/// the pinned SDK. Ready relays are not read through this seam: they come from the
/// SDK FrameSequence (readyRelays()) after the ready frame is admitted.
protocol VoiceV4RelaySDK {
    /// PROTOCOL-B6 §1 identifier format (upper-case host label, 1 to 63 bytes).
    func validRelay(_ text: String?) -> Bool
    /// Lightweight host shape check only; the SDK performs complete armor and table verification.
    func hasPublicKeyBlock(_ armor: String) -> Bool
}

/// Production adapter: SDK domain validation plus the host's minimal public-key-block check.
struct LiveVoiceV4RelaySDK: VoiceV4RelaySDK {
    func validRelay(_ text: String?) -> Bool { BeamioVoiceV4.validRelay(text) }
    func hasPublicKeyBlock(_ armor: String) -> Bool { VoiceV4RelayKeyIds.hasPublicKeyBlock(armor) }
}

enum VoiceV4RelaySDKPin {
    static let production: VoiceV4RelaySDK = LiveVoiceV4RelaySDK()
}

private final class VoiceV4MediaHandleExclusionSnapshot {
    private let lock = NSLock()
    private var stored: Set<String> = []

    func replace(with keys: Set<String>) {
        lock.lock(); defer { lock.unlock() }
        stored = keys
    }

    var keys: Set<String> {
        lock.lock(); defer { lock.unlock() }
        return stored
    }
}

/// One call's peer mailbox lookup, fetched at most once per call. Control paths call `resolve()` (network, workers only);
/// media paths read `cachedPeer()` and never touch the network.
final class VoiceV4PeerMailboxRouteCache {
    typealias Fetch = (String) -> BeamioAddressPgp.Keys?
    private let lock = NSLock()
    private let peerEoa: String
    private let fetch: Fetch
    private var peer: BeamioAddressPgp.Keys?

    init(peerEoa: String, fetch: @escaping Fetch = { BeamioAddressPgp.searchKey(address: $0) }) {
        self.peerEoa = peerEoa
        self.fetch = fetch
    }

    /// Network allowed: call from control paths on a worker queue only.
    @discardableResult
    func resolve() -> BeamioAddressPgp.Keys? {
        lock.lock(); let known = peer; lock.unlock()
        if let known { return known }
        let fetched = fetch(peerEoa)
        if let fetched {
            lock.lock(); peer = fetched; lock.unlock()
        }
        return fetched
    }

    /// No network: the peer that an earlier `resolve()` on this call stored, else nil.
    func cachedPeer() -> BeamioAddressPgp.Keys? {
        lock.lock(); defer { lock.unlock() }
        return peer
    }

    /// The route key ID, the domain and the IP that identify the peer's mailbox among `nodes`.
    static func mailboxKeys(peer: BeamioAddressPgp.Keys, nodes: [BeamioChatPgpKeychain.SiNode]) -> Set<String> {
        let key = peer.routePgpKeyID.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !key.isEmpty else { return [] }

        var resolved: Set<String> = [key]
        if let peerNode = nodes.first(where: {
            let domain = $0.domain.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            return domain == key || domain.hasPrefix(key) || key.hasPrefix(domain)
        }) {
            guard let ip = BeamioSiCipherPost.normalizeIp(peerNode.ip) else { return [] }
            resolved.insert(peerNode.domain.uppercased())
            resolved.insert(ip.uppercased())
        } else {
            guard let ip = BeamioAddressPgp.mailboxIp(forRoutePgpKeyID: peer.routePgpKeyID, nodes: nodes) else {
                return []
            }
            resolved.insert(ip.uppercased())
        }
        return resolved
    }
}

/// PROTOCOL-B6 pure rules (no I/O).
enum VoiceV4RelayRule {
    /// §5.5: the same relay is retried after 1, 2, 4 and 8 seconds, then every 8 seconds.
    static func retryDelaySeconds(attempt: Int) -> Int { 1 << min(3, max(0, attempt)) }

    /// §3 lookup: the announced domain must be well formed and present in the verified table.
    static func resolve(_ domain: String, table: [BeamioVoiceV3.Relay], sdk: VoiceV4RelaySDK) -> BeamioVoiceV3.Relay? {
        // PROTOCOL-B6 §14.3: the sender writes upper case; the receiver's table lookup ignores case.
        let key = domain.uppercased()
        guard sdk.validRelay(key) else { return nil }
        return table.first { $0.domain.caseInsensitiveCompare(key) == .orderedSame }
    }

    enum AnnounceVerdict: Equatable { case adopt, silentDrop }
    /// PROTOCOL-B6 §3: a format-invalid announcement is discarded silently; it never fails the call.
    static func announceVerdict(voice: String, video: String, sdk: VoiceV4RelaySDK) -> AnnounceVerdict {
        sdk.validRelay(voice) && sdk.validRelay(video) ? .adopt : .silentDrop
    }

    enum LookupVerdict: Equatable { case adopt, refresh, invalid }
    /// PROTOCOL-B6 §3: a relay missing from the verified table gets one refresh; the refresh counts toward the 60 s deadline.
    static func lookupVerdict(found: Bool, refreshed: Bool, nowMs: Int64, deadlineMs: Int64) -> LookupVerdict {
        if found { return .adopt }
        if !refreshed && nowMs < deadlineMs { return .refresh }
        return .invalid
    }

    enum InvalidAnnounceOutcome: Equatable { case fail, keepOld }
    /// Before active the call fails; during a call an invalid re-announce is ignored and the old relay is kept.
    static func onInvalidAnnounce(active: Bool) -> InvalidAnnounceOutcome { active ? .keepOld : .fail }

    /// The host's own 60 s setup timeout ends with this code (VoiceV4HostCall timer and setupFailed mapping). Relay failures reuse it.
    static let setupFailureCause: VoiceV4RuntimeSession.Terminal = .localHangup

    /// Picks the callee's two receive relays (ev and eV) before accept is built. Domains are upper-cased first,
    /// as the SDK requires; armor must pass format OK. Nil only when no eligible relay exists; ev and eV may match.
    static func pickAcceptRelays(_ table: [BeamioVoiceV3.Relay], sdk: VoiceV4RelaySDK)
        -> (ev: BeamioVoiceV3.Relay, eV: BeamioVoiceV3.Relay)? {
        let eligible = table.compactMap { relay -> BeamioVoiceV3.Relay? in
            let domain = relay.domain.uppercased()
            guard sdk.validRelay(domain), sdk.hasPublicKeyBlock(relay.armor) else { return nil }
            return BeamioVoiceV3.Relay(domain: domain, ip: relay.ip, armor: relay.armor)
        }
        guard let ev = eligible.randomElement(), let eV = eligible.randomElement() else { return nil }
        return (ev, eV)
    }

    /// Same eligibility as accept: the caller's two receive relays for offer cv/cV.
    static func pickOfferRelays(_ table: [BeamioVoiceV3.Relay], sdk: VoiceV4RelaySDK)
        -> (cv: BeamioVoiceV3.Relay, cV: BeamioVoiceV3.Relay)? {
        guard let picked = pickAcceptRelays(table, sdk: sdk) else { return nil }
        return (picked.ev, picked.eV)
    }
}

final class VoiceV4RelayTransport {
    typealias Relay = BeamioVoiceV3.Relay
    typealias Cancel = () -> Void

    struct IO {
        let routes: (@escaping ([Relay]) -> Void) -> Void
        let listen: (Relay, [String: Any], @escaping ([String: Any]) -> Void,
                     @escaping () -> Void, @escaping (Cancel?) -> Void) -> Void
        let post: (Relay, Data, @escaping (Bool) -> Void) -> Void
        /// Every eligible relay of the verified table, for lookups of a peer's relay or of an own listen pick. Read-only:
        /// it never probes. Nil means the lookup uses `routes` (test doubles).
        var verifiedTable: ((@escaping ([Relay]) -> Void) -> Void)? = nil
        /// Fresh candidates for media entry selection; control POSTs keep using `post`.
        var mediaEntries: () -> [Relay] = { [] }
        /// Encrypts the frame once for its destination relay. The returned armor is reused across entry retries.
        var prepareMedia: (Relay, Data, @escaping (String?) -> Void) -> Void = { _, _, done in done(nil) }
        /// Wraps the prepared destination ciphertext for one selected entry and returns the raw HTTP classification.
        var postMedia: (Relay, Relay, String, Double, @escaping (VoiceV4MediaPostResult) -> Void) -> Void = { _, _, _, _, done in
            done(.classify(httpStatus: 0, body: "", transportError: "media transport unavailable", elapsedMs: 0))
        }
        /// Mailbox route identifiers and IPs are refreshed by the live adapter for every frame.
        var mediaExcludedKeys: () -> Set<String> = { [] }
        /// voice_unlisten for the kept own handle, sent before a reopen. The completion runs once, sent or not.
        var unlisten: (Relay, String, @escaping () -> Void) -> Void = { _, _, done in done() }
        /// The one best-effort plaintext voice_end_v1 to the peer's main mailbox, sent when the own handle is lost. Not awaited.
        var sendPeerEnd: (String, String, Int, Int) -> Void = { _, _, _, _ in }
    }

    enum Event {
        case active
        case media(kind: UInt8, sequence: UInt32, captureMs: UInt64, payload: Data)
        case nonAudio(sequence: UInt32)
        case terminal(VoiceV4RuntimeSession.Terminal)
        case setupFailed
        case unsignedControl(text: String)
    }

    private struct Listen {
        let token = UUID()
        var cancel: Cancel?
        var ready = false
        var lastFrameMs: Int64?
    }

    private let session: VoiceV4RuntimeSession
    // Bounded caps-hole state: three optional UInt32 marks, no arrays or buffers.
    private var capsPendingSeq: UInt32?
    private var capsLastDeclaredSeq: UInt32?
    private var capsAudioHighWater: UInt32?

    private func capsGateOpen(channel: String) -> Bool {
        running && announcedActive && session.active && session.role == .caller && channel == "cv"
    }

    // Declares a hole only from an authenticated, exact voice_media_caps_v1 kind-2 blob.
    private func noteCapsMetadata(_ object: [String: Any], channel: String, nowMs: Int64) {
        guard capsGateOpen(channel: channel), object.count == 2,
              let t = object["t"] as? String, t == "c",
              let d = object["d"] as? String, d.utf8.count <= 12_000,
              let blob = Data(base64Encoded: d), blob.base64EncodedString() == d,
              let offer = session.offer["cv"] as? [String: Any],
              let sid = offer["sid"] as? String, let key = offer["key"] as? String,
              let decoded = BeamioVoiceV4.decodeRelayBlob(blob: blob, sid: sid, keyBase64: key, channel: channel),
              decoded.sid == sid, decoded.channel == channel, decoded.role == 1, decoded.kind == 2,
              decoded.sequence >= 1, decoded.sequence < UInt32.max,
              capsLastDeclaredSeq.map({ decoded.sequence > $0 }) ?? true,
              capsAudioHighWater.map({ decoded.sequence > $0 }) ?? true,
              let ev = session.accept["ev"] as? [String: Any], let evSid = ev["sid"] as? String,
              Self.isLowerHex32(session.callId), Self.isLowerHex32(evSid),
              Self.capsPayloadMatches(decoded.payload, callId: session.callId, sessionId: evSid, nowMs: nowMs)
        else { return }
        capsLastDeclaredSeq = decoded.sequence
        capsPendingSeq = decoded.sequence
    }

    // Emits exactly one bracket for declared N when audio N+1 follows audio N-1; any audio >= N expires N.
    private func bracketCapsHoleIfNeeded(channel: String, kind: UInt8, sequence: UInt32) {
        guard kind == 0, capsGateOpen(channel: channel) else { return }
        var hole: UInt32?
        if let n = capsPendingSeq, sequence >= n {
            capsPendingSeq = nil
            let priorOK = capsAudioHighWater.map({ $0 < UInt32.max && $0 + 1 == n }) ?? false
            if priorOK, n < UInt32.max, sequence == n + 1 { hole = n }
        }
        if capsAudioHighWater.map({ sequence > $0 }) ?? true { capsAudioHighWater = sequence }
        if let n = hole { onEvent(.nonAudio(sequence: n)) }
    }

    private static func isLowerHex32(_ s: String) -> Bool {
        let u = Array(s.utf8)
        return u.count == 32 && u.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }
    }

    // Reconstitutes the exact canonical payload; the only free field is an in-window integer timestamp.
    private static func capsPayloadMatches(_ payload: Data, callId: String, sessionId: String, nowMs: Int64) -> Bool {
        let head = "{\"type\":\"voice_media_caps_v1\",\"callId\":\"\(callId)\",\"sessionId\":\"\(sessionId)\",\"video\":2,\"timestamp\":"
        let headBytes = Array(head.utf8)
        let bytes = [UInt8](payload)
        guard bytes.count > headBytes.count + 1, bytes.count <= headBytes.count + 20,
              bytes.starts(with: headBytes), bytes.last == UInt8(ascii: "}") else { return false }
        let digits = Array(bytes[headBytes.count..<(bytes.count - 1)])
        guard digits.allSatisfy({ $0 >= 48 && $0 <= 57 }), digits.count == 1 || digits[0] != 48,
              let ts = Int64(String(decoding: digits, as: UTF8.self)) else { return false }
        let low = nowMs.subtractingReportingOverflow(60_000)
        let high = nowMs.addingReportingOverflow(5_000)
        guard !low.overflow, !high.overflow, ts >= low.partialValue, ts <= high.partialValue else { return false }
        return bytes == Array((head + String(ts) + "}").utf8)
    }
    private let io: IO
    private let onEvent: (Event) -> Void
    private let deadlineMs: Int64
    private let incoming: [String]
    private let outgoing: [String]
    private var listeners: [String: Listen] = [:]
    private var listenAttempts: [String: Int] = [:]
    /// Time of the last video frame (kind 1) on a video listen channel; nil until one arrives.
    private var lastVideoFrameMs: Int64?
    /// Edge latch for rx_silence_8s, re-armed when the peer is heard again.
    private var silenceEdge = VoiceV4EdgeLatch()
    /// ev_reopen is logged once per (channel, attempt) per call.
    private var reopenLogged = VoiceV4OnceKeys()
    private var probing = Set<String>()
    private var destinations: [String: Relay] = [:]
    private var lastAudioRelay: Relay?
    private var mediaInFlight: [String: Int] = [:]
    private var timer: DispatchSourceTimer?
    private var running = false
    private var announcedActive = false
    private let gate: VoiceV4AnnounceGate
    private let onOwnListensReady: () -> Void
    private let sdk: VoiceV4RelaySDK
    /// Outgoing channel to announced relay domain (caller: accept's ev/eV; callee: peer ready's voice/video).
    private var announced: [String: String]
    /// Incoming channel to the relay the callee chose and put in accept. Nil entries use the first routed relay.
    private let listenPick: [String: String]
    private var probeRefreshed = Set<String>()
    /// Last relay that was accepted on each outgoing channel; an invalid re-announce falls back to it.
    private var adopted: [String: String] = [:]
    /// B6 §5.3, §5.4: the relay each incoming channel actually listens on (upper case). Recorded before
    /// voice_listen leaves, kept across reopen so a reconnect stays on the same relay, cleared by stopIO only.
    private var ownListenRelay: [String: String] = [:]
    /// The own relay handle per incoming channel: stored at the first listen and kept until stopIO.
    /// A reopen uses it; routes is not queried again.
    private var listenHandle: [String: Relay] = [:]
    /// The peer's relay handle per outgoing channel: resolved once in setup. A send failure only changes the entry.
    private var peerHandle: [String: Relay] = [:]
    /// The handle-loss voice_end_v1 goes out at most once per transport.
    private var peerEndSent = false
    private var mediaSender: VoiceV4MediaEntrySender?
    private let mediaHandleExclusions = VoiceV4MediaHandleExclusionSnapshot()
    /// BV01 video slots (r3b): reserved before encoding, released as each packet finishes.
    let videoSlots = VoiceV4VideoSlots(limit: VoiceV4VideoFrameRule.videoSlotLimit)

    init(session: VoiceV4RuntimeSession, deadlineMs: Int64, io: IO,
         announced: [String: String] = [:], listenPick: [String: String] = [:],
         sdk: VoiceV4RelaySDK = VoiceV4RelaySDKPin.production,
         onOwnListensReady: @escaping () -> Void = {},
         onEvent: @escaping (Event) -> Void) {
        self.session = session
        self.deadlineMs = deadlineMs
        self.io = io
        self.onEvent = onEvent
        self.onOwnListensReady = onOwnListensReady
        self.sdk = sdk
        self.announced = announced
        self.listenPick = listenPick
        let role: VoiceV4CallPolicy.Role = session.role == .caller ? .caller : .callee
        incoming = VoiceV4CallPolicy.listenChannels(role: role)
        outgoing = VoiceV4CallPolicy.sendChannels(role: role)
        gate = VoiceV4AnnounceGate(role: session.role, ownChannels: incoming)
    }

    func start() {
        guard !running, timer == nil, !session.ended else { return }
        // PROTOCOL-B6 §3: an announced relay that is malformed at the start is an invalid announcement; setup fails.
        let allAnnounced = Array(announced.values) + Array(listenPick.values)
        guard allAnnounced.allSatisfy({ sdk.validRelay($0) }) else {
            onEvent(.setupFailed)
            return
        }
        running = true
        let timer = DispatchSource.makeTimerSource(queue: .main)
        self.timer = timer
        timer.schedule(deadline: .now(), repeating: 1)
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        incoming.forEach(openListen)
        openProbesIfAllowed()
    }

    /// Relay announce §5.3–§5.4: the caller's ready leaves after its own listens; the callee's after the caller's verified ready.
    private func openProbesIfAllowed() {
        guard running, gate.takeProbeOpening() else { return }
        outgoing.forEach(probe)
    }

    /// The local camera switch. Control frames share the audio channel, and two audio frames in flight already
    /// reach the default control limit, so the switch uses the audio limit instead of being dropped.
    func sendVideoSwitch(_ payload: Data) {
        sendMedia(payload, kind: 2, inFlightLimit: 8)
    }

    /// Capability announces and keyframe requests share the audio channel too. With two audio frames in flight the
    /// default control limit (2) would drop them, so they take the same independent limit as the camera switch.
    func sendControl(_ payload: Data) {
        sendMedia(payload, kind: 2, inFlightLimit: 8)
    }

    func sendMedia(_ payload: Data, kind: UInt8, captureMs: Int64? = nil, inFlightLimit: Int? = nil) {
        guard kind <= 2 else { return }
        let work = mediaWork(payload, kind: kind, captureMs: captureMs, inFlightLimit: inFlightLimit)
        DispatchQueue.main.async { work() }
    }

    /// Captured audio. A caller already on main seals and dispatches in its own turn instead of queuing on main again.
    func sendCapturedAudio(_ payload: Data, captureMs: Int64? = nil) {
        guard Thread.isMainThread else { return sendMedia(payload, kind: 0, captureMs: captureMs) }
        mediaWork(payload, kind: 0, captureMs: captureMs, inFlightLimit: nil)()
    }

    private func mediaWork(_ payload: Data, kind: UInt8, captureMs: Int64?, inFlightLimit: Int?) -> () -> Void {
        return { [weak self] in
            guard let self, self.running, self.announcedActive else { return }
            let channel = self.outgoing[kind == 2 ? 0 : Int(kind)]
            let limit = inFlightLimit ?? (kind == 0 ? 8 : 2)
            guard let target = self.destinations[channel], self.mediaInFlight[channel, default: 0] < limit,
                  let literal = self.session.sealMedia(payload, kind: kind, channel: channel, nowMs: captureMs ?? Self.now())
            else { return }
            self.mediaInFlight[channel, default: 0] += 1
            self.mediaHandleExclusions.replace(with: self.mediaHandleExcludedKeys(target: target))
            let sender: VoiceV4MediaEntrySender
            if let existing = self.mediaSender {
                sender = existing
            } else {
                let io = self.io
                let exclusions = self.mediaHandleExclusions
                sender = VoiceV4MediaEntrySender(
                    eligibleEntries: { io.mediaEntries() },
                    excludedKeys: { io.mediaExcludedKeys().union(exclusions.keys) })
                self.mediaSender = sender
            }
            DispatchQueue.global(qos: .userInitiated).async {
                var prepared: String?
                if !sender.isClosed {
                    let semaphore = DispatchSemaphore(value: 0)
                    self.io.prepareMedia(target, literal) { value in prepared = value; semaphore.signal() }
                    semaphore.wait()
                }
                let outcome: VoiceV4MediaEntrySender.FrameResult
                if !sender.isClosed, let prepared {
                    outcome = sender.sendFrame { entry, timeout in
                        let semaphore = DispatchSemaphore(value: 0)
                        var result = VoiceV4MediaPostResult.classify(httpStatus: 0, body: "",
                                                                     transportError: "media POST incomplete", elapsedMs: 0)
                        self.io.postMedia(target, entry, prepared, timeout) { response in
                            result = response
                            semaphore.signal()
                        }
                        semaphore.wait()
                        return result
                    }
                } else {
                    outcome = VoiceV4MediaEntrySender.FrameResult(accepted: false, terminal: false,
                                                                  attempts: 0, error: nil)
                }
                DispatchQueue.main.async {
                    guard self.running else { return }
                    self.mediaInFlight[channel, default: 1] = max(0, self.mediaInFlight[channel, default: 1] - 1)
                    if outcome.accepted { self.session.noteAcceptedUplink(["ok": true], nowMs: Self.now()) }
                    if outcome.terminal { self.onEvent(.terminal(.connectionLost)) }
                }
            }
        }
    }

    /// BV01 frame (r3b): every packet is sealed before any is dispatched. The caller reserved `payloads.count` slots on
    /// `videoSlots`; each packet releases its slot when it finishes, or all of them when sealing fails.
    /// A frame dropped after encoding (not running, no route, or a failed seal) calls `onDropped` so the caller can ask
    /// for a keyframe next (r3c). The caller's keyframe request is rate-limited by the SDK.
    func sendReservedVideoFrame(_ payloads: [Data], captureMs: Int64, onDropped: @escaping () -> Void) {
        let slots = videoSlots
        DispatchQueue.main.async { [weak self] in
            guard let self, self.running, self.announcedActive else {
                slots.release(payloads.count)
                onDropped()
                return
            }
            let channel = self.outgoing[1]
            guard let target = self.destinations[channel],
                  let literals = VoiceV4VideoFrameRule.sealAll(payloads, seal: { payload in
                      self.session.sealMedia(payload, kind: 1, channel: channel, nowMs: captureMs)
                  }) else {
                slots.release(payloads.count)
                onDropped()
                return
            }
            self.mediaHandleExclusions.replace(with: self.mediaHandleExcludedKeys(target: target))
            let sender: VoiceV4MediaEntrySender
            if let existing = self.mediaSender {
                sender = existing
            } else {
                let io = self.io
                let exclusions = self.mediaHandleExclusions
                sender = VoiceV4MediaEntrySender(
                    eligibleEntries: { io.mediaEntries() },
                    excludedKeys: { io.mediaExcludedKeys().union(exclusions.keys) })
                self.mediaSender = sender
            }
            for literal in literals {
                DispatchQueue.global(qos: .userInitiated).async {
                    var prepared: String?
                    if !sender.isClosed {
                        let semaphore = DispatchSemaphore(value: 0)
                        self.io.prepareMedia(target, literal) { value in prepared = value; semaphore.signal() }
                        semaphore.wait()
                    }
                    let outcome: VoiceV4MediaEntrySender.FrameResult
                    if !sender.isClosed, let prepared {
                        outcome = sender.sendFrame { entry, timeout in
                            let semaphore = DispatchSemaphore(value: 0)
                            var result = VoiceV4MediaPostResult.classify(httpStatus: 0, body: "",
                                                                         transportError: "media POST incomplete", elapsedMs: 0)
                            self.io.postMedia(target, entry, prepared, timeout) { response in
                                result = response
                                semaphore.signal()
                            }
                            semaphore.wait()
                            return result
                        }
                    } else {
                        outcome = VoiceV4MediaEntrySender.FrameResult(accepted: false, terminal: false,
                                                                      attempts: 0, error: nil)
                    }
                    slots.release(1)
                    DispatchQueue.main.async {
                        guard self.running else { return }
                        if outcome.accepted { self.session.noteAcceptedUplink(["ok": true], nowMs: Self.now()) }
                        if outcome.terminal { self.onEvent(.terminal(.connectionLost)) }
                    }
                }
            }
        }
    }

    private func mediaHandleExcludedKeys(target: Relay) -> Set<String> {
        var keys = Set<String>()
        let handles = Array(listenHandle.values) + Array(peerHandle.values) +
            Array(destinations.values) + [target]
        for handle in handles {
            keys.insert(handle.domain.uppercased())
            keys.insert(handle.ip.uppercased())
        }
        return keys
    }

    /// Invoked after the host has synchronously stopped local media and CallKit.
    func stop(notifyPeer: Bool = false) {
        let channel = outgoing[0]
        let relay = running && notifyPeer ? lastAudioRelay : nil
        let session = self.session
        let io = self.io
        stopIO()
        let local = session.localEnd()
        session.forgetOwnSids()
        guard local, let relay else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            if let literal = session.sealLocalEnd(channel: channel, nowMs: Self.now()) {
                io.post(relay, literal) { _ in }
            }
        }
    }

    private func stopIO() {
        running = false
        timer?.cancel()
        timer = nil
        let old = listeners
        listeners.removeAll()
        for listener in old.values { listener.cancel?() }
        destinations.removeAll()
        lastAudioRelay = nil
        probing.removeAll()
        mediaInFlight.removeAll()
        mediaSender?.close()
        mediaSender = nil
        ownListenRelay.removeAll()
        listenHandle.removeAll()
        peerHandle.removeAll()
    }

    private func tick() {
        guard running else { return }
        let now = Self.now()
        if !announcedActive, now >= deadlineMs {
            onEvent(.setupFailed)
            return
        }
        if session.checkLoss(nowMs: now) {
            onEvent(.terminal(.connectionLost))
            return
        }
        let silent = session.needsListenRecovery(nowMs: now)
        if silenceEdge.rise(silent) { VoiceV4DiagLog.event("rx_silence_8s", "") }
        guard silent else { return }
        for channel in incoming {
            // An idle video listen is stale only while video frames arrived recently (see videoLiveWindowMs).
            guard Self.staleReopenEligible(channel: channel, lastVideoFrameMs: lastVideoFrameMs, nowMs: now) else { continue }
            guard let entry = listeners[channel], entry.ready,
                  let last = entry.lastFrameMs, now - last >= 8_000 else { continue }
            closeAndReopen(channel, token: entry.token)
        }
    }

    /// Video listen channels are `eV` (callee) and `cV` (caller); voice channels end in lowercase `v`.
    static func isVideoChannel(_ channel: String) -> Bool { channel.hasSuffix("V") }

    /// A video frame counts as live video for this long after it arrives. Once it has passed, an idle video listen
    /// is no longer eligible for the stale reopen (video off), so it cannot reopen or end a voice-only stage.
    static let videoLiveWindowMs: Int64 = 30_000

    /// Voice listens keep their stale reopen. A video listen is eligible only while an actual video frame arrived
    /// within `videoLiveWindowMs`; before any video frame it is not eligible.
    static func staleReopenEligible(channel: String, lastVideoFrameMs: Int64?, nowMs: Int64) -> Bool {
        guard isVideoChannel(channel) else { return true }
        guard let last = lastVideoFrameMs else { return false }
        return nowMs - last < videoLiveWindowMs
    }

    private func openListen(_ channel: String) {
        guard running, listeners[channel] == nil else { return }
        // P13: reopen (handle already kept) re-signs pay with notAfter = now + 172500.
        let reListen = listenHandle[channel] != nil
        guard let material = session.listenMaterial(channel: channel, reListen: reListen,
                                                    nowMs: Self.now()) else { return }
        let attempt = Listen()
        let token = attempt.token
        listeners[channel] = attempt
        if let handle = listenHandle[channel] {
            // A reopen keeps the handle stored at the first listen; routes is not queried again.
            connectListen(channel, token: token, relay: handle, material: material)
        } else {
            let source = listenPick[channel] != nil ? (io.verifiedTable ?? io.routes) : io.routes
            source { [weak self] relays in
                DispatchQueue.main.async {
                    guard let self, self.listeners[channel]?.token == token,
                          let relay = self.listenRelay(relays, channel: channel),
                          self.sdk.validRelay(relay.domain.uppercased()) else {
                        self?.closeAndReopen(channel, token: token)
                        return
                    }
                    // The first listen stores the own handle (node identifier, IP, armor) until stopIO.
                    self.listenHandle[channel] = relay
                    self.connectListen(channel, token: token, relay: relay, material: material)
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in
            guard let self, self.listeners[channel]?.ready == false else { return }
            self.closeAndReopen(channel, token: token)
        }
    }

    /// Signs and sends voice_listen on `relay`. The own relay is recorded before the command leaves (B6 §5.3, §5.4).
    private func connectListen(_ channel: String, token: UUID, relay: Relay,
                               material: (sid: String, wk: String, temp: String, pay: [String: Any])) {
        ownListenRelay[channel] = relay.domain.uppercased()
        let seconds = Self.now() / 1000
        let text = BeamioVoiceV3.listenText(sid: material.sid, wk: material.wk,
            relayKeyId: relay.domain, timestamp: seconds)
        VoiceV4SdkAdapter.tempSig(sid: material.sid, text: text) { [weak self] signature in
            DispatchQueue.main.async {
                guard let self, self.listeners[channel]?.token == token,
                      case .success(let sig) = signature else {
                    self?.closeAndReopen(channel, token: token)
                    return
                }
                self.io.listen(relay, ["command": "voice_listen", "v": 3,
                    "sessionId": material.sid, "wk": material.wk, "temp": material.temp,
                    "timestamp": seconds, "tempSig": sig, "pay": material.pay],
                    { [weak self] object in
                        DispatchQueue.main.async { self?.receive(object, channel: channel, token: token) }
                    }, { [weak self] in
                        DispatchQueue.main.async { self?.closeAndReopen(channel, token: token) }
                    }, { [weak self] cancel in
                        DispatchQueue.main.async {
                            guard let self, self.listeners[channel]?.token == token, let cancel else {
                                cancel?()
                                self?.closeAndReopen(channel, token: token)
                                return
                            }
                            self.listeners[channel]?.cancel = cancel
                        }
                    })
            }
        }
    }

    private func closeAndReopen(_ channel: String, token: UUID) {
        guard running, listeners[channel]?.token == token else { return }
        let old = listeners.removeValue(forKey: channel)
        old?.cancel?()
        session.noteListenClosed(channel: channel)
        // Each failed entry counts; three in a row on the same handle, with no voice_ready between, end the call.
        // A channel with no handle at all ends it at once.
        let failed = listenAttempts[channel, default: 0] + 1
        listenAttempts[channel] = failed
        if reopenLogged.first("\(channel)#\(failed)") {
            VoiceV4DiagLog.event("ev_reopen", "channel=\(channel) attempt=\(failed)")
        }
        guard let handle = listenHandle[channel], failed < 3 else {
            handleLost()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Double(1 << (failed - 1))) { [weak self] in
            // Reopen will re-sign; only need a live sid to unlisten the old handle.
            guard let self, self.running,
                  let sid = self.session.listenMaterial(channel: channel, reListen: true,
                                                        nowMs: Self.now())?.sid else { return }
            // voice_unlisten goes to the same handle first, then listen again. The completion runs whether or not it was sent.
            self.io.unlisten(handle, sid) { [weak self] in
                DispatchQueue.main.async { self?.openListen(channel) }
            }
        }
    }

    /// The host posts the handle-loss end only once the transport is active (before active the page owns the send).
    static func hostSendsHandleLostEnd(announcedActive: Bool) -> Bool { announcedActive }

    /// The own handle is lost. The call always ends as connection_lost. The peer-mailbox F7 is host-sent only after
    /// active (before active the page sends). Nothing waits for that send.
    private func handleLost() {
        guard running, !session.ended else { return }
        if Self.hostSendsHandleLostEnd(announcedActive: announcedActive), !peerEndSent {
            peerEndSent = true
            // Stamped at the loss; the frame lives the cancel lifetime from there (protocol 5A), not as long as the offer.
            let createdAtMs = Int(Self.now())
            io.sendPeerEnd(session.callId, session.sessionId, createdAtMs,
                           createdAtMs + BeamioNativeVoiceSignaling.voiceSignalLifetimeMs)
        }
        onEvent(.terminal(.connectionLost))
    }

    /// The pre-connect cancel of a callee that accepted natively (J1017): one voice_end_v1 through the same send as the
    /// handle loss, only before active. Like the page's cancel it goes to the caller's main mailbox, so it does not wait
    /// for the caller's relay announce; the send itself does nothing without the caller's registered keys and route.
    /// Call it before `stop()`, which clears the running state.
    func sendPreActiveEnd() {
        guard running, !announcedActive, !peerEndSent else { return }
        peerEndSent = true
        let createdAtMs = Int(Self.now())
        io.sendPeerEnd(session.callId, session.sessionId, createdAtMs,
                       createdAtMs + BeamioNativeVoiceSignaling.voiceSignalLifetimeMs)
    }

    private func receive(_ object: [String: Any], channel: String, token: UUID) {
        guard running, listeners[channel]?.token == token else { return }
        let now = Self.now()
        if session.noteListen(object, channel: channel, nowMs: now) {
            listeners[channel]?.ready = true
            listeners[channel]?.lastFrameMs = now
            // A voice_ready ends the run of failed entries on this handle.
            listenAttempts[channel] = 0
            // Relay announce §5.2: the callee's accept leaves from this callback, once both own listens are ready.
            if gate.ownListenReady(channel) { onOwnListensReady() }
            openProbesIfAllowed()
            announceActive()
            return
        }
        guard listeners[channel]?.ready == true else { return }
        guard let event = session.receiveSSE(object, channel: channel, nowMs: now) else {
            noteCapsMetadata(object, channel: channel, nowMs: now)
            return
        }
        if case .unsignedControl(_, let text) = event {
            // Baseline 8ade657e: caps took the nil path (no lastFrameMs / listenAttempts update). Keep that.
            noteCapsMetadata(object, channel: channel, nowMs: now)
            if announcedActive { onEvent(.unsignedControl(text: text)) }
            return
        }
        listeners[channel]?.lastFrameMs = now
        listenAttempts[channel] = 0
        switch event {
        case .ready(let channel, let relays, let sequence):
            if channel == incoming.first { onEvent(.nonAudio(sequence: sequence)) }
            // PROTOCOL-B6 §3, §6: a malformed announcement fails the setup before active and is ignored after it.
            // The session admits a ready only with both relays, read from the SDK FrameSequence after ADOPT.
            guard VoiceV4RelayRule.announceVerdict(voice: relays.voiceRelay, video: relays.videoRelay, sdk: sdk) == .adopt else { return }
            noteAnnouncement(voice: relays.voiceRelay, video: relays.videoRelay)
            gate.notePeerReady()
            openProbesIfAllowed()
            announceActive()
        case .media(let channel, let kind, let sequence, let captureMs, let payload):
            if kind == 1, Self.isVideoChannel(channel) { lastVideoFrameMs = now }
            if announcedActive {
                bracketCapsHoleIfNeeded(channel: channel, kind: kind, sequence: sequence)
                onEvent(.media(kind: kind, sequence: sequence, captureMs: captureMs, payload: payload))
            }
        case .unsignedControl:
            return
        case .ended(let channel, let sequence):
            if channel == incoming.first { onEvent(.nonAudio(sequence: sequence)) }
            onEvent(.terminal(.authenticatedPeerEnd))
        }
    }

    /// PROTOCOL-B6 §5.4, §5.5: a channel is probed only through its announced relay (no candidate scan).
    private func probe(_ channel: String) {
        guard running, announced[channel] != nil, probing.insert(channel).inserted else { return }
        probeRefreshed.remove(channel)
        probeRound(channel, attempt: 0)
    }

    private func probeRound(_ channel: String, attempt: Int) {
        guard running, probing.contains(channel), let domain = announced[channel] else { return }
        if let handle = peerHandle[channel] {
            // The peer's relay is resolved once in setup and kept as the handle; a retry only changes the entry.
            sendReady(channel, relay: handle, domain: domain, attempt: attempt)
            return
        }
        let source = io.verifiedTable ?? io.routes
        source { [weak self] relays in
            DispatchQueue.main.async {
                guard let self, self.running, self.probing.contains(channel) else { return }
                let found = VoiceV4RelayRule.resolve(domain, table: relays, sdk: self.sdk)
                switch VoiceV4RelayRule.lookupVerdict(found: found != nil, refreshed: self.probeRefreshed.contains(channel),
                                                      nowMs: Self.now(), deadlineMs: self.deadlineMs) {
                case .refresh:
                    self.probeRefreshed.insert(channel)
                    self.probeRound(channel, attempt: attempt)
                    return
                case .adopt:
                    break
                case .invalid:
                    self.probing.remove(channel)
                    switch VoiceV4RelayRule.onInvalidAnnounce(active: self.announcedActive) {
                    case .keepOld:
                        if let good = self.adopted[channel] { self.announced[channel] = good }
                    case .fail:
                        self.onEvent(.setupFailed)
                    }
                    return
                }
                guard let relay = found else { return }
                self.peerHandle[channel] = relay
                self.sendReady(channel, relay: relay, domain: domain, attempt: attempt)
            }
        }
    }

    /// Seals and posts this side's ready on `channel` through `relay`. A failed post retries through the same handle.
    private func sendReady(_ channel: String, relay: Relay, domain: String, attempt: Int) {
        guard let own = ownReadyRelays() else { retryProbe(channel, attempt: attempt); return }
        DispatchQueue.global(qos: .userInitiated).async {
            let literal = self.session.sealReady(channel: channel, voiceRelay: own.voice,
                                                 videoRelay: own.video, nowMs: Self.now())
            DispatchQueue.main.async {
                guard self.running, self.probing.contains(channel) else { return }
                guard let literal else { self.retryProbe(channel, attempt: attempt); return }
                self.io.post(relay, literal) { [weak self] accepted in
                    DispatchQueue.main.async {
                        guard let self, self.running, self.probing.contains(channel) else { return }
                        if accepted {
                            self.destinations[channel] = relay
                            self.adopted[channel] = domain
                            if channel == self.outgoing[0] { self.lastAudioRelay = relay }
                            self.probing.remove(channel)
                            self.session.noteAcceptedUplink(["ok": true], nowMs: Self.now())
                            self.announceActive()
                        } else {
                            self.retryProbe(channel, attempt: attempt)
                        }
                    }
                }
            }
        }
    }

    private func retryProbe(_ channel: String, attempt: Int) {
        probeRefreshed.remove(channel)
        DispatchQueue.main.asyncAfter(deadline: .now() + Double(VoiceV4RelayRule.retryDelaySeconds(attempt: attempt))) { [weak self] in
            self?.probeRound(channel, attempt: min(3, attempt + 1))
        }
    }

    /// PROTOCOL-B6 §3, §6: adopts the peer's verified relays for its two outgoing channels. A changed relay
    /// restarts the probe of that channel. Returns false when the announcement is malformed.
    private func noteAnnouncement(voice: String, video: String) {
        // After active the peer's handles are never rewritten during the call.
        guard outgoing.count == 2, !announcedActive else { return }
        for (channel, domain) in [(outgoing[0], voice), (outgoing[1], video)] where announced[channel] != domain {
            announced[channel] = domain
            peerHandle[channel] = nil
            probe(channel)
        }
    }

    /// The relay for an incoming channel's first listen (the handle is stored from it): the callee's chosen relay,
    /// or the first routed relay. Reopens never come here.
    private func listenRelay(_ relays: [Relay], channel: String) -> Relay? {
        guard let domain = listenPick[channel] else { return relays.first }
        guard sdk.validRelay(domain) else { return nil }
        return relays.first { $0.domain.caseInsensitiveCompare(domain) == .orderedSame }
    }

    /// The relays this side listens on for its two incoming channels (voice from the first, video from the second).
    /// Nil until both listens are recorded and both values are well formed; the caller then retries the probe.
    private func ownReadyRelays() -> (voice: String, video: String)? {
        guard incoming.count == 2,
              let voice = ownListenRelay[incoming[0]], let video = ownListenRelay[incoming[1]],
              sdk.validRelay(voice), sdk.validRelay(video) else { return nil }
        return (voice, video)
    }

    private func announceActive() {
        guard !announcedActive, session.active, destinations.count == outgoing.count else { return }
        announcedActive = true
        onEvent(.active)
    }

    private static func now() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    static func liveIO(localEoa: String, peerEoa: String) -> IO {
        let peerMailbox = VoiceV4PeerMailboxRouteCache(peerEoa: peerEoa)
        // Resolved once at call setup, off the media path; control paths resolve again before they read it.
        DispatchQueue.global(qos: .utility).async { peerMailbox.resolve() }
        var io = httpIO(prepare: { peerMailbox.resolve() }, routingTable: {
            let nodes = BeamioVoiceV3.RelayNodes.siNodes()
            guard let ownIp = BeamioSiCipherPost.normalizeIp(BeamioChatPgpKeychain.loadMailboxIp()),
                  let peer = peerMailbox.cachedPeer(),
                  let peerIp = BeamioAddressPgp.mailboxIp(forRoutePgpKeyID: peer.routePgpKeyID, nodes: nodes),
                  BeamioNativeAccountPointer.get().lowercased() == localEoa else { return nil }
            let blocked: Set<String> = [ownIp, peerIp]
            let entries = nodes.filter { node in
                guard let ip = BeamioSiCipherPost.normalizeIp(node.ip) else { return false }
                return !blocked.contains(ip) && BeamioConetOrigin.relayURL(routeID: node.domain) != nil &&
                    node.armoredPublicKey.contains("BEGIN PGP PUBLIC KEY")
            }
            let eligible = entries.map { Relay(domain: $0.domain, ip: $0.ip, armor: $0.armoredPublicKey) }.shuffled()
            return (eligible, entries)
        }, mailboxExclusion: {
            // Both mailboxes of this call, excluded as entries by IP, by route key ID and by key text.
            let nodes = BeamioVoiceV3.RelayNodes.siNodes()
            var excluded = EntryExclusion()
            let ownIp = BeamioSiCipherPost.normalizeIp(BeamioChatPgpKeychain.loadMailboxIp())
            let peerIp = peerMailbox.cachedPeer()
                .flatMap { BeamioAddressPgp.mailboxIp(forRoutePgpKeyID: $0.routePgpKeyID, nodes: nodes) }
            for ip in [ownIp, peerIp].compactMap({ $0 }) {
                excluded.ips.insert(ip)
                for node in nodes where BeamioSiCipherPost.normalizeIp(node.ip) == ip {
                    excluded.domains.insert(node.domain.uppercased())
                    excluded.armors.insert(node.armoredPublicKey.replacingOccurrences(of: "\r", with: "")
                        .trimmingCharacters(in: .whitespacesAndNewlines))
                }
            }
            return excluded
        })
        io.sendPeerEnd = { callId, sessionId, createdAtMs, expiresAtMs in
            BeamioNativeVoiceSignaling.sendHandleLostEnd(callId: callId, sessionId: sessionId,
                                                         localEoa: localEoa, peerEoa: peerEoa,
                                                         createdAtMs: createdAtMs, expiresAtMs: expiresAtMs)
        }
        io.mediaExcludedKeys = {
            let nodes = BeamioVoiceV3.RelayNodes.siNodes()
            var excluded = Set<String>()
            if let ownIp = BeamioSiCipherPost.normalizeIp(BeamioChatPgpKeychain.loadMailboxIp()) {
                excluded.insert(ownIp.uppercased())
                if let own = nodes.first(where: { BeamioSiCipherPost.normalizeIp($0.ip) == ownIp }) {
                    excluded.insert(own.domain.uppercased())
                }
            }
            if let peer = peerMailbox.cachedPeer() {
                excluded.formUnion(VoiceV4PeerMailboxRouteCache.mailboxKeys(peer: peer, nodes: nodes))
            }
            return excluded
        }
        return io
    }

    /// The route table is the only input that differs between the live
    /// directory and an isolated SI test. Both use the same PGP/HTTP/SSE path.
    /// Entry exclusions beyond the target relay: both mailboxes, by IP, by route key ID (domain, upper-cased) and by key text.
    struct EntryExclusion: Equatable {
        var ips: Set<String> = []
        var domains: Set<String> = []
        var armors: Set<String> = []
    }

    /// Media candidates are the relays whose entry is in the warm pool (checked in the background, never probed here).
    static func warmRelays(_ relays: [Relay], warm: Set<String>) -> [Relay] {
        let warmIps = Set(warm.compactMap { BeamioSiCipherPost.normalizeIp($0) })
        return relays.filter { relay in
            guard let ip = BeamioSiCipherPost.normalizeIp(relay.ip) else { return false }
            return warmIps.contains(ip)
        }
    }

    /// The warm entry for a media post, matched by domain and IP. Nil when the entry is not warm.
    static func warmEntry(matching relay: Relay, in entries: [BeamioChatPgpKeychain.SiNode],
                          warm: Set<String>) -> BeamioChatPgpKeychain.SiNode? {
        let warmIps = Set(warm.compactMap { BeamioSiCipherPost.normalizeIp($0) })
        return entries.first { node in
            guard node.domain.caseInsensitiveCompare(relay.domain) == .orderedSame, node.ip == relay.ip,
                  let ip = BeamioSiCipherPost.normalizeIp(node.ip) else { return false }
            return warmIps.contains(ip)
        }
    }

    private static let warmKickLock = NSLock()
    private static var lastWarmKick = Date.distantPast

    /// Asks the warm pool to refresh when a media frame finds no warm entry. Throttled to one kick per two seconds.
    static func kickWarmPool() {
        warmKickLock.lock()
        let due = Date().timeIntervalSince(lastWarmKick) >= 2
        if due { lastWarmKick = Date() }
        warmKickLock.unlock()
        if due { BeamioEntryPool.shared.warmNow() }
    }

    /// The entry for `relay`: a node that is none of the target relay (IP, route key ID), none of the excluded
    /// mailboxes (IP, route key ID, key text), and is reachable on the entry route. `choose` picks among the candidates
    /// (warm pool first, then a live probe). It returns nil when nothing is reachable; there is no random fallback.
    static func pickEntry(for relay: Relay, entries: [BeamioChatPgpKeychain.SiNode],
                          excluded: EntryExclusion,
                          choose: ([BeamioChatPgpKeychain.SiNode]) -> BeamioChatPgpKeychain.SiNode? = {
                              BeamioSiCipherPost.getRandomNode(nodes: $0, excludeIps: [])
                          }) -> BeamioChatPgpKeychain.SiNode? {
        let norm = { (s: String) in s.replacingOccurrences(of: "\r", with: "").trimmingCharacters(in: .whitespacesAndNewlines) }
        let blockedIps = Set(excluded.ips.compactMap { BeamioSiCipherPost.normalizeIp($0) })
        let targetIp = BeamioSiCipherPost.normalizeIp(relay.ip)
        let blockedDomains = Set(excluded.domains.map { $0.uppercased() } + [relay.domain.uppercased()])
        let blockedArmors = Set(excluded.armors.map(norm))
        let candidates = entries.filter { node in
            guard let ip = BeamioSiCipherPost.normalizeIp(node.ip) else { return false }
            return ip != targetIp && !blockedIps.contains(ip) &&
                !blockedDomains.contains(node.domain.uppercased()) &&
                !blockedArmors.contains(norm(node.armoredPublicKey)) &&
                node.armoredPublicKey.contains("BEGIN PGP PUBLIC KEY") &&
                BeamioConetOrigin.relayURL(routeID: node.domain) != nil &&
                !BeamioSiCipherPost.isMarkedUnreachable(ip)
        }
        return choose(candidates)
    }

    /// `prepare` runs on the worker queue before a control path reads the tables (it may use the network).
    /// Media paths never call `prepare`.
    static func httpIO(prepare: @escaping () -> Void = {},
                       routingTable: @escaping () -> (relays: [Relay], entries: [BeamioChatPgpKeychain.SiNode])?,
                       mailboxExclusion: @escaping () -> EntryExclusion = { EntryExclusion() },
                       probe: @escaping ([BeamioChatPgpKeychain.SiNode], Set<String>) -> BeamioChatPgpKeychain.SiNode? = {
                           BeamioSiCipherPost.getRandomNode(nodes: $0, excludeIps: $1)
                       }) -> IO {
        let workers = DispatchQueue(label: "com.beamio.voice.v4.relay", qos: .userInitiated,
                                    attributes: .concurrent)
        func entry(for relay: Relay) -> BeamioChatPgpKeychain.SiNode? {
            guard BeamioConetOrigin.relayURL(routeID: relay.domain) != nil else { return nil }
            prepare()
            return pickEntry(for: relay, entries: routingTable()?.entries ?? [], excluded: mailboxExclusion())
        }

        /// The own-relay candidates: warm relays first. With fewer than two warm relays, the missing ones are probed here
        /// (on a worker, never main). Nothing unprobed is added, so consumers pick only among verified relays.
        func verifiedRelays() -> [Relay] {
            prepare()
            let table = routingTable()
            let relays = (table?.relays ?? []).filter { BeamioConetOrigin.relayURL(routeID: $0.domain) != nil }
            var picked = VoiceV4RelayTransport.warmRelays(relays, warm: BeamioEntryPool.shared.warmIps())
            if picked.count >= 2 { return picked }
            BeamioEntryPool.shared.warmNow()
            let relayIps = Set(relays.compactMap { BeamioSiCipherPost.normalizeIp($0.ip) })
            let pool = (table?.entries ?? []).filter { node in
                BeamioSiCipherPost.normalizeIp(node.ip).map { relayIps.contains($0) } ?? false
            }
            var blockedIps = Set(picked.compactMap { BeamioSiCipherPost.normalizeIp($0.ip) })
            while picked.count < 2, let node = probe(pool, blockedIps) {
                guard let ip = BeamioSiCipherPost.normalizeIp(node.ip), !blockedIps.contains(ip) else { break }
                blockedIps.insert(ip)
                picked.append(Relay(domain: node.domain, ip: node.ip, armor: node.armoredPublicKey))
            }
            return picked
        }

        var io = IO(routes: { reply in
            workers.async { reply(verifiedRelays()) }
        },
            listen: { relay, command, event, closed, opened in
                workers.async {
                    guard let entry = entry(for: relay), let url = BeamioConetOrigin.relayURL(routeID: entry.domain),
                          let json = try? JSONSerialization.data(withJSONObject: command) else {
                        opened(nil)
                        return
                    }
                    BeamioOpenPgpHost.shared.encrypt(plaintext: json.base64EncodedString(), publicKeyArmor: relay.armor) { result in
                        guard let inner = try? result.get() else { opened(nil); return }
                        BeamioOpenPgpHost.shared.wrapArmorToEntryRoute(innerArmor: inner,
                            entryRoutePublicArmor: entry.armoredPublicKey) { wrapped in
                                guard let armor = try? wrapped.get(), armor != inner else { opened(nil); return }
                                let stream = BeamioSiCipherPost.postSse(url: url, armor: armor, connectTimeout: 8,
                                    idleTimeout: 20, onEvent: { text in
                                        guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
                                        else { return }
                                        event(object)
                                    }, onClosed: { _ in closed() })
                                opened(stream.map { handle in { handle.cancel() } })
                            }
                    }
                }
            }, post: { relay, literal, reply in
                workers.async {
                    guard let entry = entry(for: relay) else { reply(false); return }
                    BeamioVoiceRoutePgp.shared.encryptBinary(literal, routeArmor: relay.armor) { result in
                        guard let inner = try? result.get() else { reply(false); return }
                        BeamioOpenPgpHost.shared.wrapArmorToEntryRoute(innerArmor: inner,
                            entryRoutePublicArmor: entry.armoredPublicKey) { wrapped in
                                guard let armor = try? wrapped.get(), armor != inner else {
                                    reply(false)
                                    return
                                }
                                workers.async {
                                    let response = BeamioSiCipherPost.relayPost(routeID: entry.domain, armor: armor, timeout: 3)
                                    reply(response.error.isEmpty && BeamioNativeVoiceChannel.postResult(status: response.status,
                                        body: response.body, transportError: response.error).ok)
                                }
                            }
                    }
                }
            }, unlisten: { relay, sid, done in
                workers.async {
                    guard let entry = entry(for: relay) else { done(); return }
                    let command: [String: Any] = ["command": "voice_unlisten", "sessionId": sid,
                                                  "timestamp": Int(Date().timeIntervalSince1970)]
                    guard let json = try? JSONSerialization.data(withJSONObject: command) else { done(); return }
                    BeamioOpenPgpHost.shared.encrypt(plaintext: json.base64EncodedString(),
                                                     publicKeyArmor: relay.armor) { result in
                        guard let inner = try? result.get() else { done(); return }
                        BeamioOpenPgpHost.shared.wrapArmorToEntryRoute(innerArmor: inner,
                            entryRoutePublicArmor: entry.armoredPublicKey) { wrapped in
                                guard let armor = try? wrapped.get(), armor != inner else { done(); return }
                                workers.async {
                                    _ = BeamioSiCipherPost.relayPost(routeID: entry.domain, armor: armor, timeout: 3)
                                    done()
                                }
                            }
                    }
                }
            })
        // The whole eligible table, read only: no probe, no warm-up. Lookups of a peer's relay or of an own listen pick use it.
        io.verifiedTable = { reply in
            workers.async {
                prepare()
                reply((routingTable()?.relays ?? []).filter { BeamioConetOrigin.relayURL(routeID: $0.domain) != nil })
            }
        }
        io.mediaEntries = {
            let relays = VoiceV4RelayTransport.warmRelays(routingTable()?.relays ?? [],
                                                          warm: BeamioEntryPool.shared.warmIps())
            if relays.isEmpty { VoiceV4RelayTransport.kickWarmPool() }
            return relays
        }
        io.prepareMedia = { relay, literal, done in
            BeamioVoiceRoutePgp.shared.encryptBinary(literal, routeArmor: relay.armor) { result in
                done(try? result.get())
            }
        }
        io.postMedia = { _, entryRelay, inner, timeout, done in
            let started = Date()
            guard let entry = VoiceV4RelayTransport.warmEntry(matching: entryRelay, in: routingTable()?.entries ?? [],
                                                              warm: BeamioEntryPool.shared.warmIps()),
                  !BeamioSiCipherPost.isMarkedUnreachable(entry.ip),
                  BeamioConetOrigin.relayURL(routeID: entry.domain) != nil else {
                done(.classify(httpStatus: 0, body: "", transportError: "entry unavailable", elapsedMs: 0))
                return
            }
            // The media outer layer uses the voice PGP host, so 60 ms frames do not queue behind chat work.
            BeamioVoiceRoutePgp.shared.wrapArmorToEntryRoute(innerArmor: inner,
                entryRoutePublicArmor: entry.armoredPublicKey) { wrapped in
                    guard let armor = try? wrapped.get(), armor != inner else {
                        done(.classify(httpStatus: 0, body: "", transportError: "entry wrapping failed", elapsedMs: 0))
                        return
                    }
                    workers.async {
                        // Media frame: one address per frame, no second try on the same node.
                        let response = BeamioSiCipherPost.relayPost(routeID: entry.domain, armor: armor, timeout: timeout,
                                                                    singleAttempt: true)
                        done(.classify(httpStatus: response.status, body: response.body,
                            transportError: response.error, elapsedMs: Int(Date().timeIntervalSince(started) * 1000)))
                    }
                }
        }
        return io
    }
}

/// BV01 video rules for the V4 host (r3b). Pure, so admission and all-or-nothing sealing are testable.
enum VoiceV4VideoFrameRule {
    /// Most packets one frame can take. Mirrors the SDK's BeamioVoiceBV01.maxFragCount, which is internal to
    /// ConetChatSDK; a test in the SDK pins that value.
    static let frameMaxPackets = 4
    /// In-flight BV01 packets allowed on the V4 video channel.
    static let videoSlotLimit = 4
    static let magic = Data([0x42, 0x56, 0x30, 0x31])

    /// Kind-1 payloads that start with the BV01 magic go to the SDK receiver; anything else stays on the JPEG path.
    static func isBV01(_ payload: Data) -> Bool { payload.starts(with: magic) }

    /// Before encoding: only while the committed decision is BV01 and a whole frame's worth of slots is free.
    static func mayEncode(videoUsesBV01: Bool, freeSlots: Int) -> Bool {
        videoUsesBV01 && freeSlots >= frameMaxPackets
    }

    /// Seals every packet or none: one failure returns nil, so no part of the frame is dispatched.
    static func sealAll(_ payloads: [Data], seal: (Data) -> Data?) -> [Data]? {
        var out: [Data] = []
        out.reserveCapacity(payloads.count)
        for payload in payloads {
            guard let sealed = seal(payload) else { return nil }
            out.append(sealed)
        }
        return out
    }
}

/// Sends the SDK's finished control text only when there is one (r3c). The host never builds the JSON itself.
enum VoiceV4BV01Control {
    static func forward(_ text: String?, send: (String) -> Void) {
        if let text { send(text) }
    }
}

/// Lock-protected slot counter for the BV01 video channel. `reserve` takes all requested slots or none.
final class VoiceV4VideoSlots {
    private let lock = NSLock()
    private let limit: Int
    private var used = 0

    init(limit: Int) { self.limit = limit }

    var free: Int {
        lock.lock()
        defer { lock.unlock() }
        return limit - used
    }

    func reserve(_ count: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard count > 0, used + count <= limit else { return false }
        used += count
        return true
    }

    func release(_ count: Int) {
        lock.lock()
        defer { lock.unlock() }
        used = max(0, used - count)
    }
}
