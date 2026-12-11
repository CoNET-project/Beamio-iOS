import ConetChatSDK
import Foundation

/// The one send helper for a reject before connecting. Every entry point calls `sendOnce`: the system end and
/// lock-screen decline, a decline after the app was killed, and the busy reply. The reject is prepared off the main
/// queue, sealed with the existing chat seal and posted through the existing native HTTP path.
///
/// Nothing is persisted. The de-duplication set, the kill-path decline marks and any pre-sealed reject live in memory
/// only. The main queue owns the call state; the set itself is guarded by a lock because the posts run off the main queue.
enum VoiceV4PreconnectRejectSender {
    /// The account a reject is signed for. Production reads the native pointer; tests substitute it.
    static var localAccount: () -> String = { BeamioNativeAccountPointer.get() }

    /// Seals and posts one prepared reject. Production: the existing chat seal and HTTP post. Tests substitute it.
    static var postPrepared: (VoiceV4PreparedReject) -> Bool = { prepared in
        guard let armor = BeamioVoiceV3.sealChatMessage(text: prepared.text, localEoa: prepared.localEoa,
                                                        peerUserPgp: prepared.callerUserPgp,
                                                        peerRoute: prepared.callerRoute, noPush: true)
        else { return false }
        return BeamioVoiceV3.postSealedChatMessage(armor: armor, peerRoute: prepared.callerRoute)
    }

    private static let lock = NSLock()
    /// "callId:sessionId" of every reject this process has reserved or sent. Released only when every attempt failed.
    private static var reserved = Set<String>()
    /// "callId:sessionId" -> expiry in ms, for a declined call whose offer a killed-process path will fetch.
    private static var killPathDeclines: [String: Int64] = [:]
    private static let killPathWindowMs: Int64 = 120_000

    static func key(callId: String, sessionId: String) -> String { "\(callId):\(sessionId)" }

    /// Prepares the reject for `offer` off the main queue and hands the result back on the main queue.
    static func prepare(offer: [String: Any], reason: String, completion: @escaping (VoiceV4PreparedReject?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            VoiceV4PreconnectRejectSeam.voiceV4PreparePreconnectReject(offer: offer, reason: reason) { prepared in
                DispatchQueue.main.async { completion(prepared) }
            }
        }
    }

    /// Pre-seals the declined reject while the call rings. The result stays with the call object in memory.
    static func prearmDeclined(offer: [String: Any], completion: @escaping (VoiceV4PreparedReject?) -> Void) {
        guard isAddressedToLocalAccount(offer) else {
            completion(nil)
            return
        }
        prepare(offer: offer, reason: "declined", completion: completion)
    }

    /// Sends one reject for this call. Reserves the call before posting and releases the reservation only when the
    /// post failed, so a later attempt may try again. A pre-sealed reject is used when one is given.
    static func sendOnce(offer: [String: Any], reason: String, prepared: VoiceV4PreparedReject? = nil) {
        guard let callId = offer["callId"] as? String, let sessionId = offer["sessionId"] as? String,
              VoiceV4PreconnectRejectSeam.reasons.contains(reason), isAddressedToLocalAccount(offer)
        else { return }
        let id = key(callId: callId, sessionId: sessionId)
        guard reserve(id) else { return }
        let post: (VoiceV4PreparedReject) -> Void = { value in
            DispatchQueue.global(qos: .userInitiated).async {
                if !postPrepared(value) { release(id) }
            }
        }
        if let prepared {
            post(prepared)
            return
        }
        prepare(offer: offer, reason: reason) { value in
            guard let value else {
                release(id)
                return
            }
            post(value)
        }
    }

    /// Records the decision of a killed-process decline. The caller passes whether the call had already ended before its
    /// own local end mark. That mark ends the call, so it is read first; a call ended earlier (for example by a cancel
    /// from the caller) gets no reject.
    static func registerKillPathDecline(callId: String, sessionId: String, endedBefore: Bool, nowMs: Int64) {
        guard !endedBefore, !callId.isEmpty, !sessionId.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        killPathDeclines = killPathDeclines.filter { $0.value > nowMs }
        killPathDeclines[key(callId: callId, sessionId: sessionId)] = nowMs + killPathWindowMs
    }

    /// Consumes a kill-path decline mark for this offer. True means the verified offer must be rejected, not rung.
    static func takeKillPathDecline(callId: String, sessionId: String, nowMs: Int64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let expiry = killPathDeclines.removeValue(forKey: key(callId: callId, sessionId: sessionId)) else {
            return false
        }
        return expiry > nowMs
    }

    static func isAddressedToLocalAccount(_ offer: [String: Any]) -> Bool {
        guard let to = (offer["to"] as? String)?.lowercased(), !to.isEmpty else { return false }
        return localAccount().lowercased() == to
    }

    private static func reserve(_ id: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return reserved.insert(id).inserted
    }

    private static func release(_ id: String) {
        lock.lock()
        defer { lock.unlock() }
        reserved.remove(id)
    }
}
