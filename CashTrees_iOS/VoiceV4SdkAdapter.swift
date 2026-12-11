import ConetChatSDK
import Foundation

/// Host-only adapter for CONTRACT-V4 §4. All temporary private material stays
/// inside ConetChatSDK; the host receives public channel data or a signature.
enum VoiceV4SdkAdapter {
    static let timeoutSeconds: TimeInterval = 10

    enum Failure: String, Error {
        case notReady = "not_ready"
        case keygenFailed = "keygen_failed"
        case badRequest = "bad_request"
        case unknownSid = "unknown_sid"
        case decryptFailed = "decrypt_failed"
        case timeout
    }

    private final class ReplyGate<T> {
        private let lock = NSLock()
        private var fired = false
        let completion: (Result<T, Failure>) -> Void
        init(_ completion: @escaping (Result<T, Failure>) -> Void) { self.completion = completion }
        @discardableResult func reply(_ value: Result<T, Failure>) -> Bool {
            lock.lock()
            let first = !fired
            if first { fired = true }
            lock.unlock()
            if first { completion(value) }
            return first
        }
    }

    private static func map(_ error: BeamioVoiceEphemeral.EphemeralError) -> Failure {
        Failure(rawValue: error.rawValue) ?? .keygenFailed
    }

    static func prepare(role: String, sid: String, needPgp: Bool,
                        completion: @escaping (Result<BeamioVoiceEphemeral.Channel, Failure>) -> Void) {
        // The SDK owns the prepare generation. Its timeout cancels only that
        // generation; a late timeout must not erase a newer key at the same sid.
        BeamioVoiceEphemeral.prepareAsync(role: role, sid: sid, needPgp: needPgp,
                                          timeout: timeoutSeconds) { result in
            completion(result.mapError(map))
        }
    }

    static func forget(sid: String) { BeamioVoiceEphemeral.forget(sid: sid) }

    static func tempSig(sid: String, text: String,
                        completion: @escaping (Result<String, Failure>) -> Void) {
        guard !text.isEmpty, text.utf8.count <= 4096 else { completion(.failure(.badRequest)); return }
        let gate = ReplyGate(completion)
        DispatchQueue.global(qos: .userInitiated).async {
            switch BeamioVoiceEphemeral.tempSig(sid: sid, text: text) {
            case .success(let sig): gate.reply(.success(sig))
            case .failure(let error): gate.reply(.failure(map(error)))
            }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeoutSeconds) { gate.reply(.failure(.timeout)) }
    }

    static func decryptInner(sid: String, armor: String,
                             completion: @escaping (Result<String, Failure>) -> Void) {
        let gate = ReplyGate(completion)
        DispatchQueue.global(qos: .userInitiated).async {
            switch BeamioVoiceEphemeral.decryptInner(sid: sid, armor: armor) {
            case .success(let plaintext): gate.reply(.success(plaintext))
            case .failure(let error): gate.reply(.failure(map(error)))
            }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeoutSeconds) { gate.reply(.failure(.timeout)) }
    }

    /// The SDK checks the OpenPGP recipient key ID before it touches either key.
    static func decryptInner(armor: String, localSids: [String],
                             completion: @escaping (Result<String, Failure>) -> Void) {
        let gate = ReplyGate(completion)
        DispatchQueue.global(qos: .userInitiated).async {
            switch BeamioVoiceEphemeral.decryptInner(armor: armor, localSids: localSids) {
            case .success(let selected): gate.reply(.success(selected.plaintext))
            case .failure(let error): gate.reply(.failure(map(error)))
            }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeoutSeconds) { gate.reply(.failure(.timeout)) }
    }
}
