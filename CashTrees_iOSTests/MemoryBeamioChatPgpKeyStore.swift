import Foundation
import Security
@testable import ConetChatSDK

/// In-memory generic-password store for the PGP keychain injection point (`BeamioChatPgpKeychain.keyStore`). Test target only; nothing here is
/// compiled into the product. It answers the four Keychain calls for the query shapes the PGP keychain uses: one item by service and account
/// (kSecReturnData, kSecMatchLimitOne), every item of a service with its attributes (kSecMatchLimitAll), add, update and delete. Nothing reaches Security.
///
/// Test-only fault knobs and a flat view (the four ported test files use them in place of the removed test hooks):
/// - `unreadableAccounts`: a single read of these account names fails with errSecInteractionNotAllowed, as an unreadable item does.
/// - `writeBudget` and `writeBudgetExemptFields`: nil is unlimited. N lets N successful writes of non-exempt items through; after that each
///   such add, update or delete fails with errSecIO. An exempt field is the part of an account name after its last "|".
/// - `readBackOverride`: after a write of a K item, the first single read of a K item (the read-back of that write) is served. Later single
///   reads of K items return not found until the next K item write. `onReadBackOverride` runs once, at the first refused read.
/// - `values`: a flat view keyed by account name. K items carry the K prefix, so the two services never share a name.
final class MemoryBeamioChatPgpKeyStore: BeamioChatPgpKeyStoring {
	private struct Key: Hashable {
		let service: String
		let account: String
	}

	private static let chatPgpService = "com.beamio.beamio.chat-pgp"
	private static let kService = "com.beamio.beamio.chat-pgp-k"
	private static let kPrefix = "K.v1|"

	private var items: [Key: Data] = [:]
	private let lock = NSLock()

	var unreadableAccounts: Set<String> = []
	var writeBudget: Int?
	var writeBudgetExemptFields: Set<String> = []
	var readBackOverride = false
	var onReadBackOverride: (() -> Void)?
	/// Single K reads since the last K write: nil when no K write has happened yet.
	private var kReadsSinceWrite: Int?

	/// The account names held under one service, for the assertions of a test.
	func accounts(service: String) -> [String] {
		lock.lock()
		defer { lock.unlock() }
		return items.keys.filter { $0.service == service }.map(\.account).sorted()
	}

	/// The value held for one service and account, or nil.
	func value(service: String, account: String) -> Data? {
		lock.lock()
		defer { lock.unlock() }
		return items[Key(service: service, account: account)]
	}

	/// Flat view: account name to the UTF-8 text of every item. Assigning replaces every item; a direct edit bypasses the faults.
	var values: [String: String] {
		get {
			lock.lock()
			defer { lock.unlock() }
			var out: [String: String] = [:]
			for (key, data) in items { out[key.account] = String(decoding: data, as: UTF8.self) }
			return out
		}
		set {
			lock.lock()
			defer { lock.unlock() }
			items = [:]
			for (account, text) in newValue {
				let service = account.hasPrefix(Self.kPrefix) ? Self.kService : Self.chatPgpService
				items[Key(service: service, account: account)] = Data(text.utf8)
			}
		}
	}

	private static func dictionary(_ raw: CFDictionary) -> [String: Any] {
		(raw as NSDictionary) as? [String: Any] ?? [:]
	}

	private static func key(_ query: [String: Any]) -> Key? {
		guard let service = query[kSecAttrService as String] as? String,
		      let account = query[kSecAttrAccount as String] as? String else { return nil }
		return Key(service: service, account: account)
	}

	/// The part of an account name after its last "|" (the field of a scoped item; the workspace of a K item).
	private static func fieldName(_ account: String) -> String {
		account.components(separatedBy: "|").last ?? account
	}

	/// Whether a write of `account` may proceed now. Caller holds the lock.
	private func mayWrite(_ account: String) -> Bool {
		guard let budget = writeBudget else { return true }
		if writeBudgetExemptFields.contains(Self.fieldName(account)) { return true }
		return budget > 0
	}

	/// Counts one successful write of `account` against the budget. Caller holds the lock.
	private func spend(_ account: String) {
		guard let budget = writeBudget, !writeBudgetExemptFields.contains(Self.fieldName(account)) else { return }
		writeBudget = budget - 1
	}

	/// Notes a write of a K item, which restarts the read-back count. Caller holds the lock.
	private func noteWrite(_ key: Key) {
		if key.service == Self.kService { kReadsSinceWrite = 0 }
	}

	func add(_ attributes: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
		let attrs = Self.dictionary(attributes)
		guard let key = Self.key(attrs), let data = attrs[kSecValueData as String] as? Data else { return errSecParam }
		lock.lock()
		defer { lock.unlock() }
		if items[key] != nil { return errSecDuplicateItem }
		guard mayWrite(key.account) else { return errSecIO }
		items[key] = data
		spend(key.account)
		noteWrite(key)
		return errSecSuccess
	}

	func copyMatching(_ query: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
		let q = Self.dictionary(query)
		lock.lock()
		defer { lock.unlock() }
		if (q[kSecMatchLimit as String] as? String) == (kSecMatchLimitAll as String) {
			let service = q[kSecAttrService as String] as? String
			let account = q[kSecAttrAccount as String] as? String
			let rows = items.keys.filter { (service == nil || $0.service == service) && (account == nil || $0.account == account) }
			guard !rows.isEmpty else { return errSecItemNotFound }
			let attributes: [[String: Any]] = rows.map {
				[kSecAttrService as String: $0.service, kSecAttrAccount as String: $0.account]
			}
			result?.pointee = attributes as NSArray
			return errSecSuccess
		}
		guard let key = Self.key(q) else { return errSecParam }
		if unreadableAccounts.contains(key.account) { return errSecInteractionNotAllowed }
		if readBackOverride, key.service == Self.kService, let reads = kReadsSinceWrite {
			kReadsSinceWrite = reads + 1
			if reads >= 1 {
				if reads == 1 { onReadBackOverride?() }
				return errSecItemNotFound
			}
		}
		guard let data = items[key] else { return errSecItemNotFound }
		result?.pointee = data as NSData
		return errSecSuccess
	}

	func update(_ query: CFDictionary, _ attributesToUpdate: CFDictionary) -> OSStatus {
		guard let key = Self.key(Self.dictionary(query)) else { return errSecParam }
		let attrs = Self.dictionary(attributesToUpdate)
		lock.lock()
		defer { lock.unlock() }
		guard items[key] != nil else { return errSecItemNotFound }
		guard let data = attrs[kSecValueData as String] as? Data else { return errSecParam }
		guard mayWrite(key.account) else { return errSecIO }
		items[key] = data
		spend(key.account)
		noteWrite(key)
		return errSecSuccess
	}

	func delete(_ query: CFDictionary) -> OSStatus {
		guard let key = Self.key(Self.dictionary(query)) else { return errSecParam }
		lock.lock()
		defer { lock.unlock() }
		guard items[key] != nil else { return errSecItemNotFound }
		guard mayWrite(key.account) else { return errSecIO }
		items.removeValue(forKey: key)
		spend(key.account)
		return errSecSuccess
	}
}
