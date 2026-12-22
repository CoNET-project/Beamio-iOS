//
//  ShellRecordOffMainTests.swift
//  CashTrees_iOSTests
//
//  The record window judges and routes off the main thread without loosening trust, never answers a new document with an
//  old reply, and reuses the tree digest only within one generation. The media outer PGP layer runs on the voice host
//  and never hands back the inner armor.
//

import ConetChatSDK
import Foundation
import Testing
import WebKit
import ZIPFoundation
@testable import CashTrees_iOS

/// Thread-safe record of what ran where.
nonisolated private final class Trace: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []

    func add(_ entry: String) {
        lock.lock(); entries.append(entry + (Thread.isMainThread ? " main" : " background")); lock.unlock()
    }

    var all: [String] {
        lock.lock(); defer { lock.unlock() }
        return entries
    }
}

nonisolated private final class Replies: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [(WindowTrust, [String: Any])] = []

    func add(_ trust: WindowTrust, _ reply: [String: Any]) {
        lock.lock(); entries.append((trust, reply)); lock.unlock()
    }

    var all: [(WindowTrust, [String: Any])] {
        lock.lock(); defer { lock.unlock() }
        return entries
    }
}

extension SdkStateSuite {
    @Suite(.serialized)
    struct ShellRecordOffMainTests {
        private typealias Window = CashTreesShellRecordWindow

        private let documentURL = URL(string: "cashtrees-local://localhost/index.html")!
        private let tree = String(repeating: "a", count: 64)

        private func source(main: Bool = true, scheme: String = "cashtrees-local", host: String = "localhost",
                            port: Int = 0) -> Window.Source {
            Window.Source(isMainFrame: main, scheme: scheme, host: host, port: port, documentURL: documentURL)
        }

        private func sdk(_ trace: Trace) -> Window.Sdk {
            var sdk = Window.Sdk()
            sdk.shellRecordRead = { body, trust, emit in
                trace.add("sdk \(trust)")
                emit(["type": "ack", "reqId": body["reqId"] ?? NSNull(), "ok": trust == .trusted])
            }
            return sdk
        }

        private func drain() {
            Window.workQueue.sync {}
        }

        // MARK: Off the main thread

        @Test func theTrustCheckAndTheRecordHandlerRunOffTheMainThread() {
            let trace = Trace(), replies = Replies()
            Window.dispatch(
                text: #"{"type":"shellRecordRead","reqId":7}"#, source: source(),
                document: .init(treeSHA256: tree, url: documentURL),
                bundleTrusted: { received, document in
                    trace.add("trust \(received.scheme)://\(received.host):\(received.port) \(received.isMainFrame) "
                        + "\(received.documentURL?.absoluteString ?? "-") \(document.treeSHA256 ?? "-") \(document.url?.absoluteString ?? "-")")
                    return true
                },
                sdk: sdk(trace), syncGate: { _, _, _ in trace.add("gate") },
                emit: { replies.add($0, $1) })
            drain()
            let url = documentURL.absoluteString
            #expect(trace.all == [
                "trust cashtrees-local://localhost:0 true \(url) \(tree) \(url) background",
                "sdk trusted background",
            ])
            #expect(replies.all.count == 1)
            #expect(replies.all.first?.0 == .trusted)
            #expect(replies.all.first?.1["ok"] as? Bool == true)
        }

        @Test func repliesKeepTheOrderTheMessagesArrivedIn() {
            let trace = Trace(), replies = Replies()
            for reqId in 1...20 {
                Window.dispatch(text: "{\"type\":\"shellRecordRead\",\"reqId\":\(reqId)}", source: source(),
                                document: .init(treeSHA256: tree, url: documentURL), bundleTrusted: { _, _ in true },
                                sdk: sdk(trace), syncGate: { _, _, _ in }, emit: { replies.add($0, $1) })
            }
            drain()
            #expect(replies.all.map { $0.1["reqId"] as? Int ?? -1 } == Array(1...20))
        }

        @Test func theWalletSyncGateRunsOnTheMainThread() async {
            let trace = Trace(), replies = Replies()
            await withCheckedContinuation { done in
                Window.dispatch(
                    text: #"{"type":"pwaWalletSync","reqId":3}"#, source: source(),
                    document: .init(treeSHA256: tree, url: documentURL), bundleTrusted: { _, _ in true },
                    sdk: sdk(trace),
                    syncGate: { command, trusted, reply in
                        trace.add("gate \(command["type"] as? String ?? "-") \(trusted)")
                        reply(["type": "ack", "reqId": 3, "ok": true])
                    },
                    emit: {
                        replies.add($0, $1)
                        done.resume()
                    })
            }
            #expect(trace.all == ["gate pwaWalletSync true main"])
            #expect(replies.all.count == 1)
        }

        // MARK: Trust is not loosened

        @Test func aWrongFrameOrOriginIsRefusedAndReadsNothing() {
            let cases: [(String, Window.Source)] = [
                ("frame", source(main: false)), ("scheme", source(scheme: "https")),
                ("host", source(host: "localhost.evil.example")), ("port", source(port: 8443)),
            ]
            for (axis, refused) in cases {
                let trace = Trace(), replies = Replies()
                Window.dispatch(text: #"{"type":"shellRecordRead","reqId":1}"#, source: refused,
                                document: .init(treeSHA256: tree, url: documentURL), bundleTrusted: { _, _ in true },
                                sdk: sdk(trace), syncGate: { _, _, _ in }, emit: { replies.add($0, $1) })
                drain()
                #expect(trace.all.isEmpty, "axis=\(axis)")
                #expect(replies.all.first?.0 == .originRefused, "axis=\(axis)")
                #expect(replies.all.first?.1["error"] as? String == "origin_refused", "axis=\(axis)")
            }
        }

        @Test func anUntrustedBundleReachesTheHandlerAsNotTrusted() {
            let trace = Trace(), replies = Replies()
            Window.dispatch(text: #"{"type":"shellRecordRead","reqId":1}"#, source: source(),
                            document: .init(treeSHA256: nil, url: nil), bundleTrusted: { _, _ in false },
                            sdk: sdk(trace), syncGate: { _, _, _ in }, emit: { replies.add($0, $1) })
            drain()
            #expect(trace.all == ["sdk notTrusted background"])
            #expect(replies.all.first?.0 == .notTrusted)
        }

        /// The production gate over the installed bundle: one positive control, then the document axis one piece at a time.
        @Test func theProductionGateRefusesAnotherDocument() throws {
            let identity = try #require(NativeBridgeTrust.resolvedIdentity())
            func gate(_ treeSHA256: String?, _ committed: URL?, _ from: Window.Source? = nil) -> Bool {
                Window.currentBundleTrusted(from ?? source(), .init(treeSHA256: treeSHA256, url: committed))
            }
            #expect(gate(identity.treeSHA256, documentURL), "positive control")
            #expect(!gate(nil, documentURL))
            #expect(!gate(tree, documentURL))
            #expect(!gate(identity.treeSHA256, nil))
            #expect(!gate(identity.treeSHA256, URL(string: "cashtrees-local://localhost/other.html")))
            #expect(!gate(identity.treeSHA256, documentURL, source(main: false)))
            #expect(!gate(identity.treeSHA256, documentURL, source(port: 8443)))
        }

        /// One gate check walks the active tree's fingerprint once (it was twice).
        @Test func oneGateCheckScansTheActiveTreeOnce() {
            drain()
            let before = CashTreesPWABundleStore.shared.trustFingerprintScans
            _ = Window.currentBundleTrusted(source(), .init(treeSHA256: tree, url: documentURL))
            #expect(CashTreesPWABundleStore.shared.trustFingerprintScans - before == 1)
        }

        // MARK: A new document never gets an old reply

        @Test func aDocumentChangeDropsTheRepliesStillWaiting() {
            let table = ShellRecordReplyTable<String>()
            let first = table.hold("old document")
            let second = table.hold("old document, second")
            #expect(table.take(second) == "old document, second")
            #expect(table.take(second) == nil, "a reply is delivered at most once")
            table.documentDidChange()
            let third = table.hold("new document")
            #expect(table.take(first) == nil)
            #expect(third != first && third != second)
            #expect(table.take(third) == "new document")
        }

        @Test func aDeliveryFailureLogsOnlyACategoryAndACode() {
            let error = NSError(domain: WKError.errorDomain, code: WKError.Code.javaScriptInvalidFrameTarget.rawValue,
                                userInfo: [NSLocalizedDescriptionKey: "0x1111111111111111111111111111111111111111 /private/var/x",
                                           "WKJavaScriptExceptionMessage": "secret"])
            #expect(Window.deliveryFailureLine(error)
                == "[BeamioShellRecord] reply delivery failed category=webkit code=\(error.code)")
            #expect(Window.deliveryFailureLine(NSError(domain: "x/private", code: 4))
                == "[BeamioShellRecord] reply delivery failed category=other code=4")
        }

        // MARK: The tree digest is reused only within one generation

        private func tempRoot() throws -> URL {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("shell-record-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir
        }

        @Test func aNavigationCommitAndARecoveryDigestTheTreeAgain() throws {
            let root = try tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
            let store = CashTreesPWABundleStore(testRootDir: root)
            try FileManager.default.createDirectory(at: store.activeDir, withIntermediateDirectories: true)
            try Data("<html>a</html>".utf8).write(to: store.activeDir.appendingPathComponent("index.html"))
            func read() -> String? {
                store.activeTrustSnapshot(embeddedVersion: "1", embeddedTree: "t", digest: { _ in "digest" }).activeTree
            }
            #expect(read() == "digest")
            #expect(read() == "digest")
            #expect(store.trustDigestComputations == 1)
            #expect(store.trustFingerprintScans == 2, "one scan for each read")
            store.invalidateTreeDigestCache()
            #expect(read() == "digest")
            #expect(store.trustDigestComputations == 2, "after a navigation commit")
            store.recoverInterruptedSwap()
            #expect(read() == "digest")
            #expect(store.trustDigestComputations == 3, "after a swap recovery")
            try Data("<html>changed</html>".utf8).write(to: store.activeDir.appendingPathComponent("index.html"))
            #expect(read() == "digest")
            #expect(store.trustDigestComputations == 4, "after the files changed")
        }

        @Test func aBundleSwitchNeverAnswersWithThePreviousTree() throws {
            let root = try tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
            let source = try tempRoot(); defer { try? FileManager.default.removeItem(at: source) }
            try Data("<html>new</html>".utf8).write(to: source.appendingPathComponent("index.html"))
            try Data("{\"ver\":\"0.53.42\",\"filename\":\"SilentPassUI-0.53.42.zip\"}".utf8)
                .write(to: source.appendingPathComponent("update.json"))
            let zip = root.appendingPathComponent("bundle.zip")
            try FileManager.default.zipItem(at: source, to: zip, shouldKeepParent: false)
            let newTree = try #require(CashTreesPWASameVersionRule.treeDigest(at: source))
            let store = CashTreesPWABundleStore(testRootDir: root.appendingPathComponent("store", isDirectory: true))
            try FileManager.default.createDirectory(at: store.activeDir, withIntermediateDirectories: true)
            try Data("<html>old</html>".utf8).write(to: store.activeDir.appendingPathComponent("index.html"))
            try Data("{\"ver\":\"0.53.42\",\"filename\":\"SilentPassUI-0.53.42.zip\"}".utf8)
                .write(to: store.activeDir.appendingPathComponent("update.json"))
            func read() -> String? {
                store.activeTrustSnapshot(embeddedVersion: "0.53.42", embeddedTree: newTree,
                                          digest: NativeBridgeTrust.treeDigestOfActive).activeTree
            }
            let oldTree = read()
            #expect(oldTree != nil && oldTree != newTree)
            try store.bootstrap(bundledZip: zip, embeddedTreeDigest: newTree,
                                embeddedZipSha256: CashTreesPWASameVersionRule.fileSHA256(at: zip))
            #expect(read() == newTree, "decision=\(store.lastColdStart.decision)")
        }

        // MARK: Media outer layer on the voice PGP host

        @MainActor private func wrap(_ inner: String, _ entry: String) async -> Result<String, Error> {
            await withCheckedContinuation { done in
                BeamioVoiceRoutePgp.shared.wrapArmorToEntryRoute(innerArmor: inner, entryRoutePublicArmor: entry) {
                    done.resume(returning: $0)
                }
            }
        }

        @Test func theOuterLayerIsAddressedToItsOwnEntryAndOpensToTheInnerArmor() async throws {
            let pgp = try await PgpFixture.make()
            let peer = try await pgp.key(), entryA = try await pgp.key(), entryB = try await pgp.key()
            let inner = try await pgp.encrypt("frame", to: peer.publicKey)
            // A, then B, then A again: a cached entry key is used only for its own entry.
            for entry in [entryA, entryB, entryA] {
                let outer = try await wrap(inner, entry.publicKey).get()
                #expect(outer != inner)
                #expect(outer.contains("BEGIN PGP MESSAGE"))
                let recipients = try await pgp.recipients(outer)
                let entryIDs = try await pgp.keyIDs(entry.publicKey)
                #expect(!recipients.isEmpty && recipients.allSatisfy(entryIDs.contains))
                let opened = try await pgp.decrypt(outer, with: entry.privateKey)
                #expect(opened == inner)
                let peerOpens = await pgp.opens(outer, with: peer.privateKey)
                #expect(!peerOpens)
            }
        }

        @Test func aWrapThatCannotBeMadeFailsAndNeverHandsBackTheInnerArmor() async throws {
            let pgp = try await PgpFixture.make()
            let peer = try await pgp.key(), entry = try await pgp.key()
            let inner = try await pgp.encrypt("frame", to: peer.publicKey)
            let toEntry = try await pgp.encrypt("frame", to: entry.publicKey)
            let brokenKey = "-----BEGIN PGP PUBLIC KEY BLOCK-----\n\nAAAA\n-----END PGP PUBLIC KEY BLOCK-----"
            let brokenInner = "-----BEGIN PGP MESSAGE-----\n\nAAAA\n-----END PGP MESSAGE-----"
            let cases: [(String, String, String)] = [
                ("inner is not armor", "plain frame", entry.publicKey),
                ("inner armor is broken", brokenInner, entry.publicKey),
                ("entry key is missing", inner, ""),
                ("entry key is a message", inner, inner),
                ("entry key is broken", inner, brokenKey),
                ("inner is already addressed to the entry", toEntry, entry.publicKey),
            ]
            for (name, message, key) in cases {
                switch await wrap(message, key) {
                case .success:
                    Issue.record("case=\(name) produced an armor")
                case .failure(let error):
                    #expect((error as NSError).domain == "BeamioVoiceRoutePgp", "case=\(name)")
                }
            }
        }
    }
}

/// Real OpenPGP keys and reads in a web view of its own, so the host under test is checked from outside.
private final class PgpFixture: NSObject, WKNavigationDelegate {
    struct Key { let publicKey: String; let privateKey: String }

    private let webView = WKWebView(frame: .zero)
    private var loaded: CheckedContinuation<Void, Never>?

    static func make() async throws -> PgpFixture {
        let fixture = PgpFixture()
        let resources = try #require(Bundle.main.resourceURL)
        let bundles = try FileManager.default.contentsOfDirectory(at: resources, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "bundle" && $0.lastPathComponent.contains("ConetChatSDK") }
        let script = try #require(bundles.flatMap { [$0.appendingPathComponent("openpgp.min.js"),
                                                     $0.appendingPathComponent("ChatCrypto/openpgp.min.js")] }
            .first { FileManager.default.fileExists(atPath: $0.path) })
        let openpgp = try String(contentsOf: script, encoding: .utf8)
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            fixture.loaded = done
            fixture.webView.navigationDelegate = fixture
            fixture.webView.loadHTMLString(
                "<!DOCTYPE html><html><head><meta charset=\"utf-8\"/></head><body><script>\(openpgp)</script></body></html>",
                baseURL: script.deletingLastPathComponent())
        }
        return fixture
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loaded?.resume()
        loaded = nil
    }

    private func run(_ body: String, _ arguments: [String: Any] = [:]) async throws -> Any? {
        try await webView.callAsyncJavaScript(body, arguments: arguments, in: nil, contentWorld: .page)
    }

    func key() async throws -> Key {
        let value = try await run("""
            const k = await openpgp.generateKey({ type: 'ecc', curve: 'curve25519Legacy', userIDs: [{ name: 't' }] });
            return [k.publicKey, k.privateKey];
            """)
        let pair = try #require(value as? [String])
        return Key(publicKey: pair[0], privateKey: pair[1])
    }

    func encrypt(_ text: String, to publicKey: String) async throws -> String {
        let value = try await run("""
            const key = await openpgp.readKey({ armoredKey: armor });
            return await openpgp.encrypt({ message: await openpgp.createMessage({ text }), encryptionKeys: key });
            """, ["armor": publicKey, "text": text])
        return try #require(value as? String)
    }

    func keyIDs(_ publicKey: String) async throws -> [String] {
        let value = try await run("return (await openpgp.readKey({ armoredKey: armor })).getKeyIDs().map(id => id.toHex());",
                                  ["armor": publicKey])
        return try #require(value as? [String])
    }

    func recipients(_ message: String) async throws -> [String] {
        let value = try await run(
            "return (await openpgp.readMessage({ armoredMessage: armor })).getEncryptionKeyIDs().map(id => id.toHex());",
            ["armor": message])
        return try #require(value as? [String])
    }

    func decrypt(_ message: String, with privateKey: String) async throws -> String {
        let value = try await run("""
            const key = await openpgp.readPrivateKey({ armoredKey: key_ });
            const out = await openpgp.decrypt({ message: await openpgp.readMessage({ armoredMessage: armor }), decryptionKeys: key });
            return out.data;
            """, ["armor": message, "key_": privateKey])
        return try #require(value as? String)
    }

    func opens(_ message: String, with privateKey: String) async -> Bool {
        do {
            _ = try await decrypt(message, with: privateKey)
            return true
        } catch {
            return false
        }
    }
}
