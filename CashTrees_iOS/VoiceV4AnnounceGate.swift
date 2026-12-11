import Foundation

/// Relay announce gating (protocol §5.2–§5.4), pure state with no I/O. VoiceV4RelayTransport and
/// VoiceV4HostCall drive it. The callee's accept leaves only after both own listens are ready;
/// the caller's ready leaves only after its own listens are ready; the callee's ready leaves only
/// after the caller's first verified ready has arrived.
final class VoiceV4AnnounceGate {
    private let role: VoiceV4RuntimeSession.Role
    private let ownChannels: Set<String>
    private var readyOwn = Set<String>()
    private var ownNotified = false
    private var peerReadySeen = false
    private var probesOpened = false

    init(role: VoiceV4RuntimeSession.Role, ownChannels: [String]) {
        self.role = role
        self.ownChannels = Set(ownChannels)
    }

    /// True only on the call that completes both own listens. Fires once; unknown channels never count.
    func ownListenReady(_ channel: String) -> Bool {
        guard ownChannels.contains(channel), readyOwn.insert(channel).inserted else { return false }
        guard !ownNotified, readyOwn == ownChannels else { return false }
        ownNotified = true
        return true
    }

    /// Records the first verified ready from the peer (callee §5.4).
    func notePeerReady() {
        peerReadySeen = true
    }

    /// True exactly once, when this role's ready probes may open: the caller after both own listens
    /// (§5.3), the callee after the caller's verified ready (§5.4).
    func takeProbeOpening() -> Bool {
        guard !probesOpened else { return false }
        let allowed = role == .caller ? ownNotified : peerReadySeen
        guard allowed else { return false }
        probesOpened = true
        return true
    }
}

/// Relay-class ruling: SDK `relay` is classed as host `channel` for host-internal classification, logs and
/// tests only. It never reaches the bridge, and a failed accept still emits no voiceV4AcceptReady.
enum VoiceV4RelayErrorClass {
    static let sdkRelay = "relay"
    static let hostChannel = "channel"

    struct Outcome: Equatable {
        let hostClass: String?
        let emitAccept: Bool
    }

    static func hostClass(sdkCode: String?) -> String? {
        sdkCode == sdkRelay ? hostChannel : sdkCode
    }

    /// Every failed create ends without an accept, whatever its host class.
    static func classify(sdkCode: String?) -> Outcome {
        Outcome(hostClass: hostClass(sdkCode: sdkCode), emitAccept: false)
    }
}
