import Testing
import WebKit
@testable import CashTrees_iOS

/// Release builds leave WKWebView inspectable at WebKit's default (false).
/// scripts/verify-ios-webinspector-off.sh checks the built Release Mach-O has no setInspectable reference.
struct CashTreesWebInspectionTests {
    @MainActor @Test func aFreshWebViewIsNotInspectable() {
        if #available(iOS 16.4, *) {
            #expect(WKWebView(frame: .zero).isInspectable == false)
        }
    }
}
