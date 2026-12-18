import Foundation
import Testing
@testable import ConetChatSDK
@testable import CashTrees_iOS

/// chatFileUpload (chat PDF and video only) is routed like chatImageUpload. Synthetic values only.
/// The source checks fail when the host route line is removed; the SDK check confirms the file handler ignores other types.
struct ChatFileUploadRouteTests {
    private let source = ProductSourceReader.read("ContentView.swift")

    @Test func hostRoutesChatFileUploadToTheSdkFileHandler() {
        #expect(source.contains(#"if command["type"] as? String == "chatFileUpload" {"#))
        #expect(source.contains("BeamioConetChatModule.handleFileUpload(command,document:scope)"))
    }

    @Test func hostKeepsAFileDocumentSeparateFromTheImageDocument() {
        #expect(source.contains("private var fileDocument = ChatFileDocument()"))
        #expect(source.contains("let scope=fileDocument"))
        #expect(source.contains("self.fileDocument === scope"))
    }

    @Test func jsBridgeCarriesTheVoiceDocumentIdForChatFileUpload() {
        #expect(source.contains("command.type!=='chatImageUpload'&&command.type!=='chatFileUpload'"))
    }

    @Test func sdkFileHandlerIgnoresOtherCommandTypes() {
        final class Counter { var emitted = 0 }
        let counter = Counter()
        BeamioConetChatModule.handleFileUpload(["type": "chatImageUpload", "reqId": 1], document: ChatFileDocument()) { _ in
            counter.emitted += 1
        }
        #expect(counter.emitted == 0)
    }
}
