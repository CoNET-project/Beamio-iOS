import Foundation

/// Inbound audio routing for the host (addendum rx-tx-decouple and rx-tx-decouple-2, rule 6: receive does not
/// depend on the local send mode). The playout source is the kind of the non-heartbeat audio frame with the highest
/// CVC2 sequence, not the arrival order. Heartbeats only count liveness.
enum VoiceV4RxAudioSource: Equatable {
    case bpcm
    case opus
}

enum VoiceV4RxAction: Equatable {
    /// BOPU frame: ingest into the Opus object on its authenticated captureMs. Its sequence is non-audio for the PCM queue.
    case opusIngest
    /// BPCM audio frame: PCM reorder queue, with its sequence.
    case bpcmReorder
    /// Silent BPCM mute frame: liveness only. Its sequence is non-audio for the PCM queue.
    case heartbeat
    /// BOPU frame while local Opus is unavailable (not declared, or failed and downgraded): dropped and counted.
    case dropOpusUnavailable
    /// Audio frame of a kind other than the current source, with a lower sequence than the frame that set the source:
    /// sent before the switch and arrived late. Dropped and counted; the source and the buffers are not changed.
    case lateDropped
}

/// Stateful router for one call. Pure logic (no clock, no I/O), driven by the tests with the real bridge and the
/// real reorder queue.
struct VoiceV4RxAudioRouter {
    private(set) var source: VoiceV4RxAudioSource = .bpcm
    private(set) var lateDropped = 0
    /// Highest sequence among non-heartbeat audio frames routed so far (nil before the first one).
    private var maxSeq: UInt32?

    /// Silent heartbeat, one condition for all three ends (addendum heartbeat-shape-r2): kind 0, starts with `BPCM`,
    /// total length 10 to 648 bytes (8-byte header plus 1 to 320 sixteen-bit samples, so even), and every byte after
    /// the header is zero. Known senders: web 10 bytes (1 sample), Android mute 328 bytes (320 zero bytes),
    /// iOS keepalive 648 bytes (640 zero bytes, VoiceV4Audio.swift line 69). Live BPCM audio is at least 1928 bytes.
    static let heartbeatLengths = 10...648

    static func isHeartbeat(_ payload: Data) -> Bool {
        guard payload.starts(with: Data("BPCM".utf8)), heartbeatLengths.contains(payload.count),
              payload.count % 2 == 0 else { return false }
        return payload.dropFirst(8).allSatisfy { $0 == 0 }
    }

    /// Routes one inbound kind 0 payload with its CVC2 sequence. `localOpusAvailable` is the local Opus readiness
    /// (declared and not failed). `localOpusCommitted` (the local send mode) is passed for the record and is
    /// deliberately NOT used (rule 6). The rule-6 negative control in the receipt removes exactly that.
    mutating func route(payload: Data, seq: UInt32, localOpusAvailable: Bool, localOpusCommitted: Bool) -> VoiceV4RxAction {
        if Self.isHeartbeat(payload) { return .heartbeat }
        let kind: VoiceV4RxAudioSource = VoiceV4OpusMediaBridge.isBOPU(payload) ? .opus : .bpcm
        if kind == .opus && !localOpusAvailable { return .dropOpusUnavailable }
        if let highest = maxSeq, seq < highest {
            guard kind == source else {
                lateDropped += 1
                return .lateDropped
            }
            return kind == .opus ? .opusIngest : .bpcmReorder
        }
        maxSeq = seq
        source = kind
        return kind == .opus ? .opusIngest : .bpcmReorder
    }
}
