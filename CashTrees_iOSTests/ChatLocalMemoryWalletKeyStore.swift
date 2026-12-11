import Foundation
@testable import ConetChatSDK

/// In-memory wallet key store for host Voice V4 tests (mirror of SDK Support/ChatLocalMemoryWalletKeyStore).
final class ChatLocalMemoryWalletKeyStore: BeamioChatWalletKeyStoring {
	func enumerateKeyOwners() -> [String]? { Array(keys.keys) }
	var keys: [String: Data] = [:]
	var markers = Set<String>()
	var failWrite = false
	var failMarker = false
	var corruptReadBack = false
	var failRunning = false
	var writes = 0
	var phases: [String: BeamioChatMigrationPhase] = [:]

	func write(eoa: String, key: Data) -> Bool {
		writes += 1
		if failWrite { return false }
		keys[eoa.lowercased()] = key
		return true
	}
	func read(eoa: String) -> Data? {
		guard let k = keys[eoa.lowercased()] else { return nil }
		if corruptReadBack { return Data(repeating: 0xEE, count: 32) }
		return k
	}
	func delete(eoa: String) { keys[eoa.lowercased()] = nil }
	func enumerateMnemonicCreations() -> [BeamioChatKeyCreation]? {
		enumerateKeyOwners()?.map { BeamioChatKeyCreation(owner: $0, created: nil) }
	}
	func mnemonicAccountState(owner: String) -> BeamioMnemonicAccountState {
		(enumerateKeyOwners() ?? []).contains { $0.lowercased() == owner.lowercased() } ? .valid : .absent
	}
	func migrationMarkerExists(eoa: String) -> Bool { markers.contains(eoa.lowercased()) }
	func setMigrationMarker(eoa: String) -> Bool { setMigrationPhase(eoa: eoa, .complete) }
	func migrationPhase(eoa: String) -> BeamioChatMigrationPhase {
		let k = eoa.lowercased()
		if let p = phases[k] { return p }
		return markers.contains(k) ? .complete : .none
	}
	func setMigrationPhase(eoa: String, _ phase: BeamioChatMigrationPhase) -> Bool {
		let k = eoa.lowercased()
		switch phase {
		case .complete:
			if failMarker { return false }
			markers.insert(k)
			phases[k] = .complete
		case .running:
			if failRunning { return false }
			phases[k] = .running
		case .switched:
			phases[k] = .switched
		case .none:
			phases[k] = nil
			markers.remove(k)
		}
		return true
	}

	func hasAnyKeyRecord() -> Bool { !keys.isEmpty }
}
