import Testing
@testable import CashTrees_iOS

/// The page console relay was removed in strip-QA batch 3. The bridge has no case for `consoleLog`; a trusted message is routed to the
/// bridge switch and falls through its default (no reply, no log line). That default is structural and is not exercised at runtime here
/// (the WKScriptMessage entry has no seam).
struct CashTreesAppLogGateTests {
    @Test func consoleLogIsRoutedButHasNoCommand() {
        #expect(BeamioBridgeRoute.route(action: "consoleLog", trusted: true) == .dispatch)
        #expect(BeamioBridgeRoute.route(action: "consoleLog", trusted: false) == .refuse)
    }
}
