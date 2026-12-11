import Foundation
import Testing
@testable import CashTrees_iOS

/// The capabilities the shell declares to the page.
struct CashTreesIOSCapabilityTests {
    @Test func capsContainDialReserve() {
        let script = CashTreesIOSCapabilities.assignmentScript()
        #expect(script.contains("'voice.dial-reserve.v1':true"))
    }

    @Test func capsDoNotContainEmbeddedOta() {
        let script = CashTreesIOSCapabilities.assignmentScript()
        #expect(!script.contains("pwa.embedded-ota.v1"))
    }

    @Test func capsKeepTheAccountCreateCapabilityWithoutRecovery() {
        let script = CashTreesIOSCapabilities.assignmentScript()
        #expect(script.contains("'\(CashTreesAccountCreateBridge.capability)':true"))
        #expect(!script.contains("recovery.page-input.v1"), "the page-input recovery capability is gone")
    }

    @Test func noRecoverySymbolsInShellSource() throws {
        let testsDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let sourceDir = testsDir.deletingLastPathComponent().appendingPathComponent("CashTrees_iOS")
        let files = try FileManager.default.contentsOfDirectory(at: sourceDir, includingPropertiesForKeys: nil)
        let banned = ["nativeRecovery", "CashTreesRecovery", "recovery.page-input"]
        for file in files where file.pathExtension == "swift" {
            let text = try String(contentsOf: file, encoding: .utf8)
            for word in banned {
                #expect(!text.contains(word), "\(file.lastPathComponent) still mentions \(word)")
            }
        }
    }
}
