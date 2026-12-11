import Foundation

/// Per channel and direction. Media starts at zero; a seen frame is never
/// replayed. The bounded window accepts late unseen frames without requesting
/// retransmission or retaining every sequence for a long call.
final class VoiceV4Sequence {
    static let receiveWindow: UInt32 = 64
    private let lock = NSLock()
    private var nextSend: UInt64 = 0
    private var highReceived: UInt32?
    private var seen: Set<UInt32> = []

    init(nextSend: UInt64 = 0) { self.nextSend = nextSend }

    func takeSend() -> UInt32? {
        lock.lock(); defer { lock.unlock() }
        guard nextSend < UInt64(UInt32.max) else { return nil }
        let value = UInt32(nextSend)
        nextSend += 1
        return value
    }

    func acceptReceived(_ seq: UInt32) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if seq == UInt32.max { return false }
        if let highReceived, UInt64(seq) + UInt64(Self.receiveWindow - 1) < UInt64(highReceived) { return false }
        guard seen.insert(seq).inserted else { return false }
        if highReceived == nil || seq > highReceived! { highReceived = seq }
        if let highReceived {
            let floor = highReceived >= Self.receiveWindow ? highReceived - (Self.receiveWindow - 1) : 0
            seen = seen.filter { $0 >= floor }
        }
        return true
    }
}
