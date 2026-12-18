import Foundation
import UniformTypeIdentifiers

/// Error values of the photo picker bridge (`photoPicker` action, `ok` false).
enum PhotoPickerBridgeError {
	/// Nothing could be read from the selected items. Nothing was sent for them.
	static let readFailed = "file_read_failed"
	/// A transfer had started and then broke, for example the page could not take a frame.
	static let transferFailed = "transfer_failed"
}

/// Decides whether a picker transfer that broke after it started is reported as `transfer_failed`.
enum PhotoPickerBridgeDelivery {
	/// Reported only when the script call failed and the page that made the call is still the live page.
	/// A page that was replaced or released cannot take the report, so nothing is sent.
	static func reportsTransferFailure(callbackFailed: Bool, pageIsLive: Bool) -> Bool {
		callbackFailed && pageIsLive
	}
}

/// Chooses which registered representation of a picker item to load.
enum PhotoPickerMediaSelection {
	/// Movie first, then image. Bundle-like representations (such as the Live Photo package) are skipped.
	/// When neither kind matches, the first registered type is used, as before.
	static func typeIdentifier(among registered: [String]) -> String? {
		let readable = registered.filter { !isBundleLike($0) }
		if let movie = readable.first(where: { UTType($0)?.conforms(to: .movie) == true }) {
			return movie
		}
		if let image = readable.first(where: { UTType($0)?.conforms(to: .image) == true }) {
			return image
		}
		return registered.first
	}

	static func isBundleLike(_ identifier: String) -> Bool {
		if identifier.lowercased().contains("bundle") {
			return true
		}
		guard let type = UTType(identifier) else {
			return false
		}
		return type.conforms(to: .bundle) || type.conforms(to: .package)
	}
}
