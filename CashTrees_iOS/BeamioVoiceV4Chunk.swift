import CryptoKit
import Foundation

/// The frozen CVC2 V4 codec. The locator and MAC stay outside AES; all frame
/// metadata, including seq, stays inside the authenticated ciphertext.
enum BeamioVoiceV4Chunk {
    static let magic = Data("CVC2".utf8)
    static let headerBytes = 24
    static let seqByteOffset = 4
    static let maxBlobBytes = 8_960
    static let maxChunkBytes = 36 + maxBlobBytes
    static let payloadLengthBytes = 4

    struct Opened {
        let kind: UInt8
        let role: UInt8
        let flags: UInt8
        let seq: UInt32
        let captureMs: UInt64
        let frameId: UInt32
        let fragIdx: UInt16
        let fragCnt: UInt16
        let data: Data
    }

    enum CodecError: Error { case malformed, tooLarge, wrongLocator, badMac }

    static func seal(locator: Data, key: Data, wk: Data, frame: Opened) throws -> Data {
        guard locator.count == 16, key.count == 32, wk.count == 32,
              frame.kind <= 2, frame.role <= 1, frame.flags == 0,
              frame.seq < UInt32.max,
              frame.fragCnt == 1, frame.fragIdx == 0,
              frame.data.count <= 8_904 else { throw CodecError.malformed }
        var plain = header(frame)
        appendBE(UInt32(frame.data.count), to: &plain)
        plain.append(frame.data)
        let zeroPad = (256 - ((12 + plain.count + 16) % 256)) % 256
        plain.append(contentsOf: repeatElement(UInt8(0), count: zeroPad))
        let aad = magic + locator
        let box = try AES.GCM.seal(plain, using: SymmetricKey(data: key), authenticating: aad)
        guard let blob = box.combined, blob.count <= maxBlobBytes,
              blob.count % 256 == 0 else { throw CodecError.tooLarge }
        let mac = HMAC<SHA256>.authenticationCode(for: locator + blob, using: SymmetricKey(data: wk))
        return aad + Data(mac.prefix(16)) + blob
    }

    static func header(_ frame: Opened) -> Data {
        var out = Data([2, frame.kind, frame.role, frame.flags])
        appendBE(frame.seq, to: &out)
        appendBE(frame.captureMs, to: &out)
        appendBE(frame.frameId, to: &out)
        appendBE(frame.fragIdx, to: &out)
        appendBE(frame.fragCnt, to: &out)
        return out
    }

    static func open(_ chunk: Data, locator: Data, key: Data, wk: Data) throws -> Opened {
        guard locator.count == 16, key.count == 32, wk.count == 32,
              chunk.count >= 36 + 256, chunk.count <= maxChunkBytes,
              (chunk.count - 36) % 256 == 0,
              chunk.prefix(4) == magic else { throw CodecError.malformed }
        guard chunk.subdata(in: 4..<20) == locator else { throw CodecError.wrongLocator }
        let blob = chunk.subdata(in: 36..<chunk.count)
        let expected = Data(HMAC<SHA256>.authenticationCode(for: locator + blob, using: SymmetricKey(data: wk)).prefix(16))
        guard Data(chunk[20..<36]) == expected else { throw CodecError.badMac }
        let box = try AES.GCM.SealedBox(combined: blob)
        let plain = try AES.GCM.open(box, using: SymmetricKey(data: key), authenticating: magic + locator)
        guard plain.count >= headerBytes + payloadLengthBytes, plain[0] == 2,
              plain[1] <= 2, plain[2] <= 1, plain[3] == 0 else { throw CodecError.malformed }
        let sequence: UInt32 = readBE(plain, seqByteOffset)
        guard sequence < UInt32.max else { throw CodecError.malformed }
        let fragIdx: UInt16 = readBE(plain, 20)
        let fragCnt: UInt16 = readBE(plain, 22)
        guard fragCnt == 1, fragIdx == 0 else { throw CodecError.malformed }
        let payloadLength: UInt32 = readBE(plain, headerBytes)
        let payloadStart = headerBytes + payloadLengthBytes
        guard payloadLength <= plain.count - payloadStart,
              plain[(payloadStart + Int(payloadLength))..<plain.count].allSatisfy({ $0 == 0 })
        else { throw CodecError.malformed }
        return Opened(kind: plain[1], role: plain[2], flags: plain[3],
            seq: sequence, captureMs: readBE(plain, 8),
            frameId: readBE(plain, 16), fragIdx: fragIdx, fragCnt: fragCnt,
            data: plain.subdata(in: payloadStart..<(payloadStart + Int(payloadLength))))
    }

    private static func appendBE<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    private static func readBE<T: FixedWidthInteger>(_ data: Data, _ offset: Int) -> T {
        var result: T = 0
        for byte in data[offset..<(offset + MemoryLayout<T>.size)] { result = (result << 8) | T(byte) }
        return result
    }
}
