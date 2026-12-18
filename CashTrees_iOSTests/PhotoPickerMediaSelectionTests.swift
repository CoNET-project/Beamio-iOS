import Foundation
import Testing
@testable import CashTrees_iOS

// Photo picker: type choice for a registered item, and the separation of read and transfer failures.
// Synthetic identifiers only: no file, no picker, no WebView.
struct PhotoPickerMediaSelectionTests {
	@Test func movieIsChosenOverImageWhenBothAreRegistered() {
		let chosen = PhotoPickerMediaSelection.typeIdentifier(among: ["public.jpeg", "com.apple.quicktime-movie"])
		#expect(chosen == "com.apple.quicktime-movie")
	}

	@Test func mpeg4IsChosenAsAMovie() {
		let chosen = PhotoPickerMediaSelection.typeIdentifier(among: ["public.jpeg", "public.mpeg-4"])
		#expect(chosen == "public.mpeg-4")
	}

	@Test func livePhotoBundleIsSkippedForItsImageRepresentation() {
		let chosen = PhotoPickerMediaSelection.typeIdentifier(among: ["com.apple.live-photo-bundle", "public.jpeg"])
		#expect(chosen == "public.jpeg")
	}

	@Test func bundleLikeIdentifiersAreRecognised() {
		#expect(PhotoPickerMediaSelection.isBundleLike("com.apple.live-photo-bundle"))
		#expect(!PhotoPickerMediaSelection.isBundleLike("public.jpeg"))
		#expect(!PhotoPickerMediaSelection.isBundleLike("com.apple.quicktime-movie"))
	}

	@Test func unknownIdentifiersFallBackToTheFirstRegisteredType() {
		let chosen = PhotoPickerMediaSelection.typeIdentifier(among: ["com.example.unknown", "com.example.other"])
		#expect(chosen == "com.example.unknown")
	}

	@Test func noRegisteredTypeGivesNil() {
		#expect(PhotoPickerMediaSelection.typeIdentifier(among: []) == nil)
	}

	@Test func callbackFailureOnALivePageReportsTransferFailure() {
		#expect(PhotoPickerBridgeDelivery.reportsTransferFailure(callbackFailed: true, pageIsLive: true))
	}

	@Test func aSuccessfulCallbackReportsNothing() {
		#expect(!PhotoPickerBridgeDelivery.reportsTransferFailure(callbackFailed: false, pageIsLive: true))
	}

	@Test func callbackFailureOnAReplacedOrReleasedPageReportsNothing() {
		#expect(!PhotoPickerBridgeDelivery.reportsTransferFailure(callbackFailed: true, pageIsLive: false))
	}

	@Test func aSuccessfulCallbackOnADeadPageReportsNothing() {
		#expect(!PhotoPickerBridgeDelivery.reportsTransferFailure(callbackFailed: false, pageIsLive: false))
	}

	@Test func readFailureAndTransferFailureAreDistinctValues() {
		#expect(PhotoPickerBridgeError.readFailed == "file_read_failed")
		#expect(PhotoPickerBridgeError.transferFailed == "transfer_failed")
		#expect(PhotoPickerBridgeError.readFailed != PhotoPickerBridgeError.transferFailed)
	}
}
