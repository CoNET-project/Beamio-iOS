import Foundation
@testable import ConetChatSDK

/// Host-test seam for the chat module gate.
/// The SDK package test target can use `@_private` against `BeamioConetChatModule.swift`; the CashTrees
/// host target cannot (`module was not compiled for private import`). Soft / Announce / FixtureGuardian
/// only need the public account pointer + acceptRun; they do not inject the private Session.
extension BeamioConetChatModule {
	/// Sets the device record account and run accept (G2). `sessionReady` is retained for call-site
	/// compatibility with the SDK-side seam; the host cannot set the private Session.
	static func setNativeGateForTests(account: String?, sessionReady: Bool, synced: Bool = true) {
		_ = sessionReady
		if let account { BeamioNativeAccountPointer.set(account) } else { BeamioNativeAccountPointer.clear() }
		if let account, synced { BeamioNativeAccountPointer.acceptRun(account) } else { BeamioNativeAccountPointer.dropRun() }
	}
}
