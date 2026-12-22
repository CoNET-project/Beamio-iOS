//
//  ContentView.swift
//  CashTrees_iOS
//
//  Created by peter on 2026-03-27.
//

import Combine
import AVFoundation
import ConetChatSDK
import CoreImage
import CoreNFC
import Photos
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WebKit

/// Consumer shell loads embedded SilentPassUI via `cashtrees-local://` scheme handler.
/// Remote `https://beamio.app/app/` deep links are mapped to the same path on localhost.
private func defaultLocalWebAppURL(from host: CashTreesLocalPWAHost) -> URL {
    host.entryURL
}

/// Launch / splash / empty WebView surface — avoids a pure-black flash when content process dies.
private let cashTreesWebSurfaceColor = UIColor(red: 0 / 255, green: 4 / 255, blue: 20 / 255, alpha: 1)
private let cashTreesWebSurfaceSwiftUIColor = Color(red: 0 / 255, green: 4 / 255, blue: 20 / 255)

/// 与注入脚本 `window.webkit.messageHandlers.CashTreesIOS` 一致
private let cashTreesIOSWKHandlerName = "CashTreesIOS"

/// 与 Android MainActivity.NfcStatusStrings 及 PWA 解析一致
private enum NfcStatusString {
    static let ready = "ready"
    static let noHardware = "no_hardware"
    static let disabled = "disabled"
    static let permissionDenied = "nfc_permission_denied"
}

/// SUN query（与 MainActivity.parseSunParamsFromNdefUrl 一致；模板 e/c/m 全 0 为 nil）
private struct SunParams {
    let uid: String
    let e: String
    let c: String
    let m: String
}

// MARK: - NFC + Web 负载

private func queryDict(from components: URLComponents) -> [String: String] {
    var out: [String: String] = [:]
    for item in components.queryItems ?? [] {
        if let v = item.value { out[item.name] = v }
    }
    return out
}

/// 与 Kotlin Uri.parse + getQueryParameter 对齐；优先 `URLComponents(string:)`，避免 `URL(string:)` 对部分非法字符过严。
private func parseSunParamsFromNdefUrl(_ urlString: String) -> SunParams? {
    let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }

    var comp = URLComponents(string: trimmed.replacingOccurrences(of: " ", with: "%20"))
    if comp?.queryItems == nil, let u = URL(string: trimmed) {
        comp = URLComponents(url: u, resolvingAgainstBaseURL: false)
    }
    guard let comp = comp else { return parseSunParamsFromQueryStringFallback(trimmed) }

    var q = queryDict(from: comp)
    if let fragment = comp.fragment, fragment.contains("=") {
        var fragComp = URLComponents()
        fragComp.query = fragment
        for (k, v) in queryDict(from: fragComp) where q[k] == nil {
            q[k] = v
        }
    }

    guard let uid = q["uid"]?.trimmingCharacters(in: .whitespacesAndNewlines), !uid.isEmpty,
          let e = q["e"]?.trimmingCharacters(in: .whitespacesAndNewlines),
          let c = q["c"]?.trimmingCharacters(in: .whitespacesAndNewlines),
          let m = q["m"]?.trimmingCharacters(in: .whitespacesAndNewlines)
    else { return parseSunParamsFromQueryStringFallback(trimmed) }

    if e.count != 64 || c.count != 6 || m.count != 16 { return nil }
    let hex = CharacterSet(charactersIn: "0123456789abcdefABCDEF")
    if e.unicodeScalars.contains(where: { !hex.contains($0) }) { return nil }
    if c.unicodeScalars.contains(where: { !hex.contains($0) }) { return nil }
    if m.unicodeScalars.contains(where: { !hex.contains($0) }) { return nil }
    let el = e.lowercased(), cl = c.lowercased(), ml = m.lowercased()
    if el.allSatisfy({ $0 == "0" }) && cl.allSatisfy({ $0 == "0" }) && ml.allSatisfy({ $0 == "0" }) {
        return nil
    }
    return SunParams(uid: uid, e: e, c: c, m: m)
}

/// `?` 后手动拆 query，容错未规范编码的 URL。
private func parseSunParamsFromQueryStringFallback(_ raw: String) -> SunParams? {
    guard let idx = raw.firstIndex(of: "?") else { return nil }
    let query = String(raw[raw.index(after: idx)...])
    var q: [String: String] = [:]
    for pair in query.split(separator: "&") {
        let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { continue }
        let key = String(parts[0]).removingPercentEncoding ?? String(parts[0])
        let val = String(parts[1]).removingPercentEncoding ?? String(parts[1])
        q[key] = val
    }
    guard let uid = q["uid"]?.trimmingCharacters(in: .whitespacesAndNewlines), !uid.isEmpty,
          let e = q["e"]?.trimmingCharacters(in: .whitespacesAndNewlines),
          let c = q["c"]?.trimmingCharacters(in: .whitespacesAndNewlines),
          let m = q["m"]?.trimmingCharacters(in: .whitespacesAndNewlines)
    else { return nil }
    if e.count != 64 || c.count != 6 || m.count != 16 { return nil }
    let hex = CharacterSet(charactersIn: "0123456789abcdefABCDEF")
    if e.unicodeScalars.contains(where: { !hex.contains($0) }) { return nil }
    if c.unicodeScalars.contains(where: { !hex.contains($0) }) { return nil }
    if m.unicodeScalars.contains(where: { !hex.contains($0) }) { return nil }
    let el = e.lowercased(), cl = c.lowercased(), ml = m.lowercased()
    if el.allSatisfy({ $0 == "0" }) && cl.allSatisfy({ $0 == "0" }) && ml.allSatisfy({ $0 == "0" }) {
        return nil
    }
    return SunParams(uid: uid, e: e, c: c, m: m)
}

/// NDEF Well-known URI（type "U"）
private func urlString(fromUriNdefPayload payload: Data) -> String? {
    guard !payload.isEmpty else { return nil }
    let prefixes = [
        "", "http://www.", "https://www.", "http://", "https://", "tel:", "mailto:",
        "ftp://anonymous:anonymous@", "ftp://ftp.", "ftps://", "sftp://", "smb://",
        "nfs://", "ftp://", "dav://", "news:", "urn:nfc:", "sip:", "sips:",
    ]
    let code = Int(payload[payload.startIndex])
    let rest = payload.dropFirst()
    guard let suffix = String(data: Data(rest), encoding: .utf8) else { return nil }
    if code < prefixes.count {
        return prefixes[code] + suffix
    }
    return suffix
}

private func firstNdefUriString(from message: NFCNDEFMessage?) -> String? {
    guard let records = message?.records else { return nil }
    for record in records {
        if record.typeNameFormat == .nfcWellKnown {
            if record.type == Data([0x55]) || record.type == "U".data(using: .utf8) {
                if let u = urlString(fromUriNdefPayload: record.payload) { return u }
            }
            if record.type == Data([0x53, 0x70]) || record.type == "Sp".data(using: .utf8) {
                if let nested = NFCNDEFMessage(data: record.payload),
                   let inner = firstNdefUriString(from: nested) {
                    return inner
                }
            }
        }
    }
    return nil
}

private func queryIosNfcStatusString() -> String {
    if !NFCNDEFReaderSession.readingAvailable {
        return NfcStatusString.noHardware
    }
    return NfcStatusString.ready
}

/// 与 Android `MainActivity.shouldBlockBeamioNdefTopLevelNavigation` 一致：拦截 NDEF 写入的 SUN URL，避免 WebView 拾取后跳出。
private func shouldBlockBeamioNdefTopLevelNavigation(_ url: URL, isMainFrame: Bool) -> Bool {
    guard isMainFrame else { return false }
    guard let host = url.host?.lowercased(), BeamioHostRules.isBeamioHost(host) else { return false }
    if host.contains("cashtrees.beamio.app") { return false }
    let path = url.path.lowercased()
    if path.contains("/api/sun") || path.contains("/sun") { return true }
    guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
    let names = Set((components.queryItems ?? []).map(\.name))
    return names.contains("uid") && names.contains("e") && names.contains("c") && names.contains("m")
}

private enum MicrophonePermissionHelper {
    static var isGranted: Bool {
        AVAudioApplication.shared.recordPermission == .granted
    }

    static var isUndetermined: Bool {
        AVAudioApplication.shared.recordPermission == .undetermined
    }

    static func request(_ completion: @escaping (Bool) -> Void) {
        AVAudioApplication.requestRecordPermission(completionHandler: completion)
    }
}

// MARK: - Web load state（首屏 PWA 加载）

final class CashTreesWebLoadState: ObservableObject {
    @Published var isSplashVisible = true
    @Published var shouldAnimateOut = false

    private var splashFallbackWorkItem: DispatchWorkItem?

    /// Safety net when WebView never reports ready (network / JS bridge failure).
    func scheduleSplashFallback(after seconds: TimeInterval = 10) {
        splashFallbackWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.beginSplashHandoff()
        }
        splashFallbackWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func cancelSplashFallback() {
        splashFallbackWorkItem?.cancel()
        splashFallbackWorkItem = nil
    }

    func beginSplashHandoff() {
        guard isSplashVisible, !shouldAnimateOut else { return }
        cancelSplashFallback()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isSplashVisible, !self.shouldAnimateOut else { return }
            self.shouldAnimateOut = true
        }
    }

    func finishSplashHandoff() {
        cancelSplashFallback()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.isSplashVisible = false
            self.shouldAnimateOut = false
        }
    }

    /// The call screen closed. The splash is left out of the view while a call
    /// screen is up, so a handoff asked for during the call (PushKit cold launch,
    /// the page rendered under the call screen) never ran its fade-out; without
    /// this the splash would cover the ready page for good. Before the page has
    /// rendered, keep the splash.
    func callScreenDismissed() {
        guard isSplashVisible, shouldAnimateOut else { return }
        finishSplashHandoff()
    }

    /// Cover a terminated WKWebView process while the replacement document renders.
    /// The OTA check must never be allowed to expose an empty WebView surface.
    func beginRecovery() {
        splashFallbackWorkItem?.cancel()
        splashFallbackWorkItem = nil
        isSplashVisible = true
        shouldAnimateOut = false
    }
}

// MARK: - WK Coordinator

final class CashTreesWebCoordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler, NFCTagReaderSessionDelegate, UIImagePickerControllerDelegate, UINavigationControllerDelegate, UIDocumentPickerDelegate, PHPickerViewControllerDelegate {
    private struct VoiceV4Document {
        let generation: UUID
        let id: String
    }

    weak var webView: WKWebView?
    weak var loadState: CashTreesWebLoadState?


    /// PWA mnemonic sync and native preread are routed through a native-origin trust gate.
    private let pwaWalletSyncGate = PwaWalletSyncGate(engine: PwaWalletSyncSdkEngine())
    /// Record-window messages waiting for their reply: the sending frame stays on the main thread.
    private let shellRecordReplies = ShellRecordReplyTable<WKFrameInfo>()
    private let voiceV4OfferLedger = VoiceV4OfferLedger(verification: CashTrees_iOSApp.voiceV4Verification)
    private let voiceV4EphemeralBridge = VoiceV4EphemeralBridge()
    private lazy var voiceV4OfferFactory = VoiceV4HostOfferFactory(
        ledger: voiceV4OfferLedger, verification: CashTrees_iOSApp.voiceV4Verification)
    private var imageDocument = ChatImageDocument()
    private var fileDocument = ChatFileDocument()
    private var voiceV4Page = UUID()
    private var boundVoiceV4DocumentId: String?

    private var nfcSession: NFCTagReaderSession?
    private var bindSessionActive = false
    private var initialWebRenderReadySignaled = false
    private var webContentProcessNeedsReload = false
    private var lastLoadedWebURLString: String?
    /// Captured by native navigation callbacks, never supplied by page JavaScript.
    /// Bridge trust is revoked whenever the committed document's bundle generation
    /// differs from the currently active reviewed tree.
    private var pendingMainDocumentTreeSHA256: String?
    private var committedMainDocumentTreeSHA256: String?
    private var committedMainDocumentURL: URL?
    /// The document of the last trusted reply on this channel; passcode events go only to it (PasscodeEventOutlet).
    let passcodeReplyProxy = PasscodeReplyProxyStore()
    private var becameActiveObserver: NSObjectProtocol?
    private var didEnterBackgroundObserver: NSObjectProtocol?
    private var embeddedPwaUpdateObserver: NSObjectProtocol?
    private var pushTokenObserver: NSObjectProtocol?
    private var webPushFlushObserver: NSObjectProtocol?
    private var incomingVoiceCallObserver: NSObjectProtocol?
    private var appLifecycleObserver: NSObjectProtocol?
    private var pendingCameraCaptureRequestId = ""
    private var pendingPhotoPickerRequestId = ""
    private var pendingFilePickerCompletion: (([URL]?) -> Void)?
    private var activeFilePickerSecurityScopedURLs: [URL] = []
    /// Set when the app actually enters background (not Control Center / lock peek).
    private var backgroundedAt: Date?
    private var webContentLivenessProbeGeneration = 0
    private var webContentLivenessProbeInFlight = false
    /// PushKit / APNs may fire before WKWebView exists or before PWA attaches
    /// `cashtreesios` listener — queue `pushDeviceToken` until `webContentReady`.
    private var pendingPushTokenPayloads: [[String: Any]] = []
    private var webContentReadyForPush = false
    var lastHandledDeepLinkNonce = 0

    /// JS ping must complete within this window or the content process is treated as dead.
    private let webContentLivenessPingTimeout: TimeInterval = 1.5
    /// Skip ping on ordinary app-switch / lock (seconds).
    private let webContentLivenessMinBackground: TimeInterval = 3
    /// Overnight / long suspend: last compositor frame can look alive while hit-testing is dead.
    private let webContentLongBackgroundReload: TimeInterval = 2 * 60 * 60

    override init() {
        super.init()
        CashTreesG0PrivacyShield.shared.installOnce()
        CashTreesNativeAccountCreateRoute.installOnce()
        // Every cold start, before the WebView exists: keep the page's website data out of backups (the flag comes back after a rebuild).
        CashTreesWebsiteDataBackupExclusion.apply()
        // PushKit + CallKit live in BeamioVoipIncomingBootstrap (AppDelegate).
        // Wire Answer/End into the WebView once the shell is up.
        BeamioVoipIncomingBootstrap.shared.setWebBridge { [weak self] action, callId, sessionId in
            if action == "nativeCallHangup" {
                // v66 §73: a chatModuleEvent with reason and time; the page answers with the one voice_end_v1.
                self?.dispatchIOSBridgeJsonToWeb([
                    "action": "chatModuleEvent",
                    "event": NativeCallHangupEvent.payload(callId: callId, sessionId: sessionId),
                ])
                return
            }
            self?.dispatchIOSBridgeJsonToWeb([
                "action": action,
                "callId": callId,
                "sessionId": sessionId,
            ])
        }
        BeamioVoipIncomingBootstrap.shared.callKit.nativeCallLiveObserver = { [weak self] live in
            self?.dispatchIOSBridgeJsonToWeb(BeamioNativeCallLiveWire.event(live: live))
        }
        becameActiveObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleAppBecameActive()
        }
        didEnterBackgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.backgroundedAt = Date()
        }
        embeddedPwaUpdateObserver = NotificationCenter.default.addObserver(
            forName: .cashTreesEmbeddedPwaUpdateAvailable,
            object: nil,
            queue: .main
        ) { [weak self] note in
            self?.dispatchEmbeddedPwaUpdateAvailable(from: note)
        }
        pushTokenObserver = NotificationCenter.default.addObserver(
            forName: .cashTreesPushDeviceTokenUpdated,
            object: nil,
            queue: .main
        ) { [weak self] note in
            // Empty hex = native cleared stale token — still forward so PWA drops dedupe.
            let hex = (note.userInfo?["deviceToken"] as? String) ?? ""
            let platform = (note.userInfo?["platform"] as? String) ?? "ios"
            self?.dispatchIOSBridgeJsonToWeb(
                CashTreesPushRegistration.payloadForWebEvent(deviceToken: hex, platform: platform)
            )
        }
        webPushFlushObserver = NotificationCenter.default.addObserver(
            forName: .cashTreesRequestWebPushFlush,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.requestWebPushRegisterFlush()
        }
        incomingVoiceCallObserver = NotificationCenter.default.addObserver(
            forName: .cashTreesIncomingVoiceCallPush,
            object: nil,
            queue: .main
        ) { [weak self] note in
            self?.handleIncomingVoiceCallPush(from: note)
        }
        appLifecycleObserver = NotificationCenter.default.addObserver(
            forName: .cashTreesAppLifecycle,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let phase = (note.userInfo?["phase"] as? String) ?? ""
            guard phase == "background" || phase == "active" || phase == "inactive" else { return }
            self?.dispatchIOSBridgeJsonToWeb([
                "action": "appLifecycle",
                "phase": phase,
            ])
        }
    }

    private func handleAppBecameActive() {
        BeamioGuardianRoster.kick()
        // Tapping the green "return to call" bar / unlock after lock Answer.
        // Always re-assert (must not no-op when presented is already true).
        BeamioInCallScreenModel.shared.ensureSurfaceVisible(source: "becameActive")
        // v28–v30: sticky LIVE or busy-guard → leave CallKit alone (force-suspend
        // after Call B openURL collapsed A → Home idle).
        // v31: snap present but sticky DEAD → we are ACTIVE now (best moment to
        // reportNewIncomingCall). restore + private-suspend → Home + banner.
        // Blind LEAVE-ALONE on snap alone left after-b idle when CXEnd killed A
        // in background and soft-reassert never got a foreground report.
        // v35: sticky LIVE never forceReplace (v34 forceReplace+suspend = Home idle).
        let ck = BeamioVoipIncomingBootstrap.shared.callKit
        ck.flushDeferredForegroundWebEmits(reason: "became-active")
        if ck.isStickyPrimaryStillLive() {
            // v61: busy LIVE → absolute leave-alone (v60 tear+report hung).
            // presumedDead kick only for legacy in-memory state from older builds;
            // v61 preserve never marks presumedDead while sticky LIVE.
            if ck.isBusyChromeGuardActive(), ck.isBusyChromePresumedDead() {
                // v64: presumedDead only from legacy / DEAD paths — still suppress
                // pasteboard before any rescue that may openURL.
                BeamioDeepLink.suppressPasteboardDeferredDeepLink(forSeconds: 30)
                NSLog(
                    "[CashTrees] becameActive — busy-guard+LIVE+presumed-dead → zombie-rescue"
                )
                ck.kickBusyZombieRescueIfNeeded(reason: "became-active-zombie-rescue")
            } else if ck.isBusyChromeGuardActive() {
                BeamioDeepLink.suppressPasteboardDeferredDeepLink(forSeconds: 30)
                NSLog(
                    "[CashTrees] becameActive — busy-guard+LIVE absolute leave-alone (v64)"
                )
            } else if ck.isBusyZombieChromeHealArmed() {
                NSLog(
                    "[CashTrees] becameActive — sticky LIVE + zombie-heal armed → kick"
                )
                ck.kickBusyZombieHealIfArmed(reason: "became-active-zombie-heal")
            } else {
                NSLog(
                    "[CashTrees] becameActive — sticky LIVE LEAVE-ALONE absolute-noop (no refresh)"
                )
            }
        } else if ck.hasStickyRingingSnapshot() {
            NSLog(
                "[CashTrees] becameActive — sticky DEAD + snap → restore"
            )
            ck.restoreStickyCallKitChrome(reason: "became-active-dead-snap")
        } else if ck.isBusyChromeGuardActive() {
            NSLog(
                "[CashTrees] becameActive — busy-guard + DEAD/no-snap → kick restore path"
            )
            ck.kickBusyChromeResuspendIfNeeded(reason: "became-active-busy")
        } else if ck.hasAnsweredLiveCall() {
            // v87: Accept / green-bar wake must keep the shell in-call screen
            // foreground. Prior path treated any live CallKit UUID as ringing
            // Incoming and force-suspended → brief show then collapse loop.
            NSLog(
                "[CashTrees] becameActive — answered/in-call LEAVE-ALONE (v87, no force-suspend)"
            )
        } else if ck.hasLiveCallKitCall() {
            ck.refreshLiveIncomingChrome(reason: "became-active")
            ck.scheduleForceSuspendRetries(reason: "became-active")
        }
        // Drop stale offline push tray + badge; PWA re-publishes unread via publishAppState.
        CashTreesNativeAppStateBridge.clearOfflineChatAlerts()
        ck.sweepStaleCallAlerts(reason: "became-active")
        // Recovery is latency-sensitive. Never await the network-backed OTA check
        // before replacing a dead WKWebView content process.
        if webContentProcessNeedsReload {
            loadState?.beginRecovery()
            if let webView {
                performWebContentRecovery(on: webView, localBase: CashTreesLocalPWAHost.shared.baseURL)
            }
        } else {
            recoverWebContentIfNeeded()
            probeWebContentLivenessAndRecoverIfNeeded()
        }
        // Wallet unlock / EIP-191 may finish after first webContentReady flush —
        // re-push cached voip/alert so registerPushDevice can land for CallKit wake.
        if webContentReadyForPush {
            CashTreesPushRegistration.flushCachedTokensToWeb()
            requestWebPushRegisterFlush()
            injectNativePushSnapshotToWeb()
        }
        Task { @MainActor in
            await CashTreesLocalPWAHost.shared.refreshOnForeground()
        }
    }

    deinit {
        BeamioVoipIncomingBootstrap.shared.setWebBridge(nil)
        if let becameActiveObserver {
            NotificationCenter.default.removeObserver(becameActiveObserver)
        }
        if let didEnterBackgroundObserver {
            NotificationCenter.default.removeObserver(didEnterBackgroundObserver)
        }
        if let embeddedPwaUpdateObserver {
            NotificationCenter.default.removeObserver(embeddedPwaUpdateObserver)
        }
        if let pushTokenObserver {
            NotificationCenter.default.removeObserver(pushTokenObserver)
        }
        if let webPushFlushObserver {
            NotificationCenter.default.removeObserver(webPushFlushObserver)
        }
        if let incomingVoiceCallObserver {
            NotificationCenter.default.removeObserver(incomingVoiceCallObserver)
        }
        if let appLifecycleObserver {
            NotificationCenter.default.removeObserver(appLifecycleObserver)
        }
    }

    /// CallKit already reported by AppDelegate bootstrap (VoIP / alert). Forward identity to PWA only.
    private func handleIncomingVoiceCallPush(from note: Notification) {
        let callId = (note.userInfo?["callId"] as? String) ?? ""
        let sessionId = (note.userInfo?["sessionId"] as? String) ?? ""
        let peerAddress = (note.userInfo?["peerAddress"] as? String) ?? ""
        let displayName = (note.userInfo?["displayName"] as? String) ?? "Beamio call"
        let claimedTag = (note.userInfo?["claimedTag"] as? String) ?? ""
        let claimedAddress = (note.userInfo?["claimedAddress"] as? String) ?? ""
        guard !callId.isEmpty else { return }
        // Single-call gate: shell already sendDecline(busy)+emitToWeb(callRejected).
        // Do not inject a second reportIncomingSystemCall into the PWA — that
        // thrashes UI while another CallKit call is ringing/connected.
        if BeamioVoipIncomingBootstrap.shared.callKit.isStickyOrBusyExcluding(
            callId: callId,
            sessionId: sessionId
        ) {
            NSLog(
                "[CashTrees] incoming→PWA SKIP busy callId=%@ sessionId=%@ (chat via callRejected)",
                callId,
                sessionId
            )
            return
        }
        NSLog(
            "[CashTrees] incoming→PWA callId=%@ sessionId=%@ name=%@",
            callId,
            sessionId,
            displayName
        )
        dispatchIOSBridgeJsonToWeb([
            "action": "reportIncomingSystemCall",
            "callId": callId,
            "sessionId": sessionId,
            "peerAddress": peerAddress,
            "displayName": displayName,
            "claimedTag": claimedTag,
            "claimedAddress": claimedAddress,
        ])
    }

    func loadWebAppURL(_ url: URL, in webView: WKWebView, bypassDedup: Bool = false) {
        // Receive-from-wallet callback: prefer CustomEvent inject without full reload so
        // Home's waiting listener survives the return from Coinbase / wallet handoff.
        if let auth = Self.receiveUsdcAuthPayload(from: url), !auth.isEmpty {
            let alreadyLoaded = webView.url != nil && !webView.isLoading
            if alreadyLoaded {
                injectReceiveUsdcAuth(auth, into: webView)
                return
            }
            let key = url.absoluteString
            if !bypassDedup, lastLoadedWebURLString == key {
                injectReceiveUsdcAuth(auth, into: webView)
                return
            }
            lastLoadedWebURLString = key
            var request = URLRequest(url: url)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
            request.setValue("no-cache", forHTTPHeaderField: "Pragma")
            webView.load(request)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self, weak webView] in
                guard let self, let webView else { return }
                self.injectReceiveUsdcAuth(auth, into: webView)
            }
            return
        }
        if let txHash = Self.receiveUsdcTxPayload(from: url), !txHash.isEmpty {
            let alreadyLoaded = webView.url != nil && !webView.isLoading
            if alreadyLoaded {
                injectReceiveUsdcTx(txHash, into: webView)
                return
            }
            let key = url.absoluteString
            if !bypassDedup, lastLoadedWebURLString == key {
                injectReceiveUsdcTx(txHash, into: webView)
                return
            }
            lastLoadedWebURLString = key
            var request = URLRequest(url: url)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
            request.setValue("no-cache", forHTTPHeaderField: "Pragma")
            webView.load(request)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self, weak webView] in
                guard let self, let webView else { return }
                self.injectReceiveUsdcTx(txHash, into: webView)
            }
            return
        }
        let key = url.absoluteString
        if !bypassDedup, lastLoadedWebURLString == key { return }
        lastLoadedWebURLString = key
        if key.localizedCaseInsensitiveContains("invite=") {
            NSLog("[BeamioDeepLink] loadWebAppURL %@", key)
            if key.localizedCaseInsensitiveContains("app-download") {
                BeamioDeepLink.accept("ACCEPT load-still-download")
            } else {
                BeamioDeepLink.accept("ACCEPT load-left-download")
            }
        }
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        request.setValue("no-cache", forHTTPHeaderField: "Pragma")
        webView.load(request)
    }

    private static func receiveUsdcAuthPayload(from url: URL) -> String? {
        guard let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else {
            return nil
        }
        return items.first(where: { $0.name == "receiveUsdcAuth" })?.value?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func receiveUsdcTxPayload(from url: URL) -> String? {
        guard let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else {
            return nil
        }
        return items.first(where: { $0.name == "receiveUsdcTx" })?.value?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Dual channel for PWA `subscribeReceiveUsdcAuth`: CustomEvent + sessionStorage + URL query.
    private func injectReceiveUsdcAuth(_ payload: String, into webView: WKWebView) {
        let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard let data = try? JSONSerialization.data(withJSONObject: [trimmed], options: []),
              let arrayJson = String(data: data, encoding: .utf8),
              arrayJson.count >= 4
        else { return }
        // JSONSerialization wraps as ["…"] — peel the quoted string for a JS literal.
        let quoted = String(arrayJson.dropFirst().dropLast())
        let js = """
        (function(){
          try {
            var detail = \(quoted);
            try { sessionStorage.setItem('beamio:receiveUsdcAuth', detail); } catch (e) {}
            try {
              var u = new URL(window.location.href);
              u.searchParams.set('receiveUsdcAuth', detail);
              history.replaceState({}, '', u.pathname + u.search + u.hash);
            } catch (e) {}
            window.dispatchEvent(new CustomEvent('beamioReceiveUsdcAuth', { detail: detail }));
            try { window.dispatchEvent(new CustomEvent('beamio:deeplink')); } catch (e) {}
          } catch (e) {}
        })();
        """
        webView.evaluateJavaScript(js, completionHandler: nil)
        CashTreesAppLog.appLog("injected beamioReceiveUsdcAuth (\(trimmed.count) chars)")
    }

    /// Dual channel for PWA `subscribeReceiveUsdcTx` (Smart Wallet USDC.transfer).
    private func injectReceiveUsdcTx(_ payload: String, into webView: WKWebView) {
        let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard let data = try? JSONSerialization.data(withJSONObject: [trimmed], options: []),
              let arrayJson = String(data: data, encoding: .utf8),
              arrayJson.count >= 4
        else { return }
        let quoted = String(arrayJson.dropFirst().dropLast())
        let js = """
        (function(){
          try {
            var detail = \(quoted);
            try { sessionStorage.setItem('beamio:receiveUsdcTx', detail); } catch (e) {}
            try {
              var u = new URL(window.location.href);
              u.searchParams.set('receiveUsdcTx', detail);
              history.replaceState({}, '', u.pathname + u.search + u.hash);
            } catch (e) {}
            window.dispatchEvent(new CustomEvent('beamioReceiveUsdcTx', { detail: detail }));
            try { window.dispatchEvent(new CustomEvent('beamio:deeplink')); } catch (e) {}
          } catch (e) {}
        })();
        """
        webView.evaluateJavaScript(js, completionHandler: nil)
        CashTreesAppLog.appLog("injected beamioReceiveUsdcTx (\(trimmed.count) chars)")
    }

    /// Start the splash handoff only after the page reports that it has
    /// completed an actual render pass, so the splash fades into ready content
    /// instead of a white interstitial.
    private func beginInitialWebHandoffIfNeeded() {
        guard !initialWebRenderReadySignaled else { return }
        initialWebRenderReadySignaled = true
        DispatchQueue.main.async { [weak self] in
            self?.loadState?.beginSplashHandoff()
            // PWA listener is attached by init — flush any early PushKit/APNs tokens
            // and re-post cached voip so `ios_voip` reaches registerPushDevice.
            self?.markWebContentReadyForPushAndFlush()
        }
    }

    private func markWebContentReadyForPushAndFlush() {
        webContentReadyForPush = true
        flushPendingPushTokenPayloads()
        CashTreesPushRegistration.flushCachedTokensToWeb()
        injectNativePushSnapshotToWeb()
        requestWebPushRegisterFlush()
        // Wallet unlock often lags first paint — keep kicking register.
        for delay in [3.0, 8.0, 20.0, 45.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.webContentReadyForPush else { return }
                CashTreesPushRegistration.flushCachedTokensToWeb()
                self.injectNativePushSnapshotToWeb()
                self.requestWebPushRegisterFlush()
            }
        }
    }

    /// Kick PWA HTTP `registerPushDevice` after delayed VoIP/alert re-notify
    /// (wallet unlock may lag behind PushKit events past the first flush window).
    private func requestWebPushRegisterFlush() {
        guard let webView, webContentReadyForPush else { return }
        let js = """
        (function(){
          try {
            if (typeof window.__beamioFlushPushRegister === 'function') {
              window.__beamioFlushPushRegister();
            }
          } catch (e) {}
        })();
        """
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    /// Sync UserDefaults voip/alert hex into the PWA even if CustomEvent delivery fails.
    private func injectNativePushSnapshotToWeb() {
        guard let webView, webContentReadyForPush else { return }
        let voip = (CashTreesPushRegistration.lastVoipDeviceTokenHex ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let alert = (CashTreesPushRegistration.lastDeviceTokenHex ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !voip.isEmpty || !alert.isEmpty else { return }
        let voipEsc = voip.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
        let alertEsc = alert.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
        let js = """
        (function(){
          try {
            window.__beamioNativePushSnapshot = { ios: '\(alertEsc)', ios_voip: '\(voipEsc)' };
            if (typeof window.__beamioIngestNativePushSnapshot === 'function') {
              window.__beamioIngestNativePushSnapshot();
            }
          } catch (e) {}
        })();
        """
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    private func flushPendingPushTokenPayloads() {
        guard webContentReadyForPush, webView != nil else { return }
        let queued = pendingPushTokenPayloads
        pendingPushTokenPayloads.removeAll()
        for payload in queued {
            dispatchIOSBridgeJsonToWeb(payload)
        }
    }

    // MARK: WKNavigationDelegate

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        guard let url = navigationAction.request.url else {
            if navigationAction.targetFrame?.isMainFrame == true {
                pendingMainDocumentTreeSHA256 = nil
                committedMainDocumentTreeSHA256 = nil
                committedMainDocumentURL = nil
            }
            decisionHandler(.allow)
            return
        }
        if navigationAction.targetFrame?.isMainFrame == true {
            // The delegate callbacks do not expose a stable WKNavigation identifier on
            // WKNavigationAction. Serialize provisional main-frame loads so a later
            // navigation cannot overwrite the captured generation for an earlier one.
            guard pendingMainDocumentTreeSHA256 == nil else {
                decisionHandler(.cancel)
                return
            }
            if url.scheme?.lowercased() == CashTreesPWAScheme.scheme,
               url.host?.lowercased() == CashTreesPWAScheme.host {
                pendingMainDocumentTreeSHA256 = CashTreesPWABundleStore.shared.activeTreeSHA256(
                    digest: NativeBridgeTrust.treeDigestOfActive
                )
            } else {
                pendingMainDocumentTreeSHA256 = nil
                committedMainDocumentTreeSHA256 = nil
                committedMainDocumentURL = nil
            }
        }
        if shouldBlockBeamioNdefTopLevelNavigation(url, isMainFrame: navigationAction.targetFrame?.isMainFrame ?? false) {
            decisionHandler(.cancel)
            return
        }
        if navigationAction.targetFrame?.isMainFrame ?? false,
           let unwrapped = BeamioDeepLink.unwrapAppDownloadLandingURL(url) {
            let local = BeamioDeepLink.mapResolvedWebAppURLToLocal(unwrapped)
            NSLog(
                "[BeamioDeepLink] nav unwrap app-download → %@",
                local.absoluteString
            )
            if local.absoluteString.localizedCaseInsensitiveContains("invite=") {
                BeamioDeepLink.accept("ACCEPT nav-unwrap")
            }
            decisionHandler(.cancel)
            loadWebAppURL(local, in: webView, bypassDedup: true)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        // A new main document: record-window replies still waiting belong to the old one and are dropped.
        shellRecordReplies.documentDidChange()
        // A committed navigation: the tree digest is taken again, starting with the check below.
        CashTreesPWABundleStore.shared.invalidateTreeDigestCache()
        resetVoiceV4Document()
        if webView.url?.scheme?.lowercased() == CashTreesPWAScheme.scheme,
           webView.url?.host?.lowercased() == CashTreesPWAScheme.host,
           let pending = pendingMainDocumentTreeSHA256,
           CashTreesPWABundleStore.shared.activeTreeSHA256(digest: NativeBridgeTrust.treeDigestOfActive) == pending {
            committedMainDocumentTreeSHA256 = pending
            committedMainDocumentURL = webView.url
        } else {
            committedMainDocumentTreeSHA256 = nil
            committedMainDocumentURL = nil
        }
        pendingMainDocumentTreeSHA256 = nil
        // A new main document: the page that opened an account creation is gone.
        CashTreesAccountCreateSession.shared.pageLeft()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        (webView as? CashTreesWKWebView)?.stripInnerContentInputAccessoryView()
        let activeVer = CashTreesLocalPWAHost.shared.activeVersion()
        let pendingVer = CashTreesLocalPWAHost.shared.pendingUpdateVersion() ?? "none"
        CashTreesAppLog.appLog("PWA bundle active=\(activeVer) pending=\(pendingVer)")
        webView.evaluateJavaScript(
            "(function(){ return { ver: window.__CT_EMBEDDED_PWA_VER__||'', pending: window.__CT_EMBEDDED_PWA_PENDING_VER__||'' }; })();"
        ) { result, _ in
            if let dict = result as? [String: Any] {
                let ver = dict["ver"] as? String ?? ""
                let pending = dict["pending"] as? String ?? ""
                CashTreesAppLog.appLog("PWA JS globals ver=\(ver) pending=\(pending)")
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            self?.beginInitialWebHandoffIfNeeded()
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        pendingMainDocumentTreeSHA256 = nil
        committedMainDocumentTreeSHA256 = nil
        committedMainDocumentURL = nil
        beginInitialWebHandoffIfNeeded()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        pendingMainDocumentTreeSHA256 = nil
        committedMainDocumentTreeSHA256 = nil
        committedMainDocumentURL = nil
        beginInitialWebHandoffIfNeeded()
    }

    /// iOS often kills the WKWebView content process after long background; reload on terminate or next foreground.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        shellRecordReplies.documentDidChange()
        resetVoiceV4Document()
        cancelWebContentLivenessProbe()
        BeamioVoipIncomingBootstrap.shared.callKit.clearPreparedDialReservations()
        CashTreesAccountCreateSession.shared.pageLeft()
        webContentProcessNeedsReload = true
        initialWebRenderReadySignaled = false
        loadState?.beginRecovery()
        guard UIApplication.shared.applicationState == .active else { return }
        performWebContentRecovery(on: webView, localBase: CashTreesLocalPWAHost.shared.baseURL)
    }

    private func resetVoiceV4Document() {
        imageDocument.invalidate()
        imageDocument = ChatImageDocument()
        fileDocument.invalidate()
        fileDocument = ChatFileDocument()
        voiceV4Page = UUID()
        boundVoiceV4DocumentId = nil
        VoiceV4HostCall.shared.pageGone()
        voiceV4OfferLedger.end()
        voiceV4EphemeralBridge.reset()
        voiceV4OfferFactory.reset()
    }

    private func recoverWebContentIfNeeded() {
        guard webContentProcessNeedsReload, let webView else { return }
        performWebContentRecovery(on: webView, localBase: CashTreesLocalPWAHost.shared.baseURL)
    }

    /// Overnight jetsam often leaves the last compositor frame on screen without calling
    /// `webViewWebContentProcessDidTerminate`. A JS ping (or long-background policy) is the
    /// only reliable way to detect a frozen WebContent process.
    private func probeWebContentLivenessAndRecoverIfNeeded() {
        guard !webContentProcessNeedsReload, let webView else { return }
        guard loadState?.isSplashVisible != true else { return }
        // Never reload the page during a call. A lock-screen answer brings the
        // app forward while WebContent is still suspended, the JS ping times
        // out, and the reload's pagehide tore down the chat module mid-answer:
        // the offer was lost and the caller kept ringing. Keep `backgroundedAt`
        // so the check runs on the next foreground after the call.
        if BeamioInCallScreenModel.shared.live {
            CashTreesAppLog.appLog("WKWebView liveness check deferred: call in progress")
            return
        }
        guard let started = backgroundedAt else { return }
        backgroundedAt = nil
        let elapsed = Date().timeIntervalSince(started)
        guard elapsed >= webContentLivenessMinBackground else { return }

        if elapsed >= webContentLongBackgroundReload {
            CashTreesAppLog.appLog(
                "WKWebView long-background \(Int(elapsed))s — reloading last URL"
            )
            beginZombieWebContentRecovery(on: webView)
            return
        }

        guard !webContentLivenessProbeInFlight else { return }
        webContentLivenessProbeInFlight = true
        webContentLivenessProbeGeneration += 1
        let generation = webContentLivenessProbeGeneration
        var finished = false

        let finish: (Bool) -> Void = { [weak self] alive in
            guard let self, !finished else { return }
            finished = true
            self.webContentLivenessProbeInFlight = false
            guard generation == self.webContentLivenessProbeGeneration else { return }
            if alive {
                self.pokeWebViewInteraction(webView)
                return
            }
            CashTreesAppLog.appLog("WKWebView JS ping failed — reloading zombie process")
            self.beginZombieWebContentRecovery(on: webView)
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + webContentLivenessPingTimeout) {
            finish(false)
        }
        webView.evaluateJavaScript("1") { result, error in
            DispatchQueue.main.async {
                if error != nil {
                    finish(false)
                    return
                }
                if let number = result as? NSNumber, number.intValue == 1 {
                    finish(true)
                    return
                }
                finish(result != nil)
            }
        }
    }

    private func cancelWebContentLivenessProbe() {
        webContentLivenessProbeGeneration += 1
        webContentLivenessProbeInFlight = false
    }

    private func beginZombieWebContentRecovery(on webView: WKWebView) {
        cancelWebContentLivenessProbe()
        webContentProcessNeedsReload = true
        initialWebRenderReadySignaled = false
        loadState?.beginRecovery()
        performWebContentRecovery(on: webView, localBase: CashTreesLocalPWAHost.shared.baseURL)
    }

    private func pokeWebViewInteraction(_ webView: WKWebView) {
        webView.isUserInteractionEnabled = false
        webView.scrollView.isScrollEnabled = false
        webView.isUserInteractionEnabled = true
        webView.scrollView.isScrollEnabled = true
        webView.setNeedsLayout()
        webView.layoutIfNeeded()
    }

    private func performWebContentRecovery(on webView: WKWebView, localBase: URL) {
        webContentProcessNeedsReload = false
        initialWebRenderReadySignaled = false
        // Zombie WKWebView often no-ops `reload()`. Always issue a fresh load of the last URL.
        if let current = webView.url {
            loadWebAppURL(current, in: webView, bypassDedup: true)
            return
        }
        if let last = lastLoadedWebURLString, let url = URL(string: last) {
            loadWebAppURL(url, in: webView, bypassDedup: true)
            return
        }
        loadWebAppURL(localBase, in: webView, bypassDedup: true)
    }

    // MARK: WKUIDelegate — PWA getUserMedia 预授权（对齐 Android WebChromeClient.onPermissionRequest）

    @available(iOS 15.0, *)
    func webView(
        _ webView: WKWebView,
        requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType,
        decisionHandler: @escaping (WKPermissionDecision) -> Void
    ) {
        switch type {
        case .camera:
            switch AVCaptureDevice.authorizationStatus(for: .video) {
            case .authorized:
                decisionHandler(.grant)
            case .notDetermined:
                AVCaptureDevice.requestAccess(for: .video) { granted in
                    DispatchQueue.main.async {
                        decisionHandler(granted ? .grant : .deny)
                    }
                }
            default:
                decisionHandler(.deny)
            }
        case .microphone:
            if MicrophonePermissionHelper.isGranted {
                decisionHandler(.grant)
            } else if MicrophonePermissionHelper.isUndetermined {
                MicrophonePermissionHelper.request { granted in
                    DispatchQueue.main.async {
                        decisionHandler(granted ? .grant : .deny)
                    }
                }
            } else {
                decisionHandler(.deny)
            }
        case .cameraAndMicrophone:
            let videoStatus = AVCaptureDevice.authorizationStatus(for: .video)
            let grantVideo = videoStatus == .authorized
            let grantMic = MicrophonePermissionHelper.isGranted
            if grantVideo && grantMic {
                decisionHandler(.grant)
                return
            }
            if videoStatus == .notDetermined {
                AVCaptureDevice.requestAccess(for: .video) { videoGranted in
                    if MicrophonePermissionHelper.isUndetermined {
                        MicrophonePermissionHelper.request { micGranted in
                            DispatchQueue.main.async {
                                decisionHandler(videoGranted && micGranted ? .grant : .deny)
                            }
                        }
                    } else {
                        DispatchQueue.main.async {
                            decisionHandler(videoGranted && grantMic ? .grant : .deny)
                        }
                    }
                }
            } else if MicrophonePermissionHelper.isUndetermined {
                MicrophonePermissionHelper.request { micGranted in
                    DispatchQueue.main.async {
                        decisionHandler(grantVideo && micGranted ? .grant : .deny)
                    }
                }
            } else {
                decisionHandler(.deny)
            }
        @unknown default:
            decisionHandler(.deny)
        }
    }

    // WKWebView does not open <input type="file"> on its own. Without this
    // callback the PWA returns from the native shell with no FileList, which
    // makes Attach files appear to fail only inside iOS.
    func webView(
        _ webView: WKWebView,
        runOpenPanelWith parameters: WKOpenPanelParameters,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping ([URL]?) -> Void
    ) {
        for url in activeFilePickerSecurityScopedURLs {
            url.stopAccessingSecurityScopedResource()
        }
        activeFilePickerSecurityScopedURLs.removeAll()
        pendingFilePickerCompletion?([])
        pendingFilePickerCompletion = completionHandler

        guard let presenter = topViewController() else {
            pendingFilePickerCompletion = nil
            completionHandler(nil)
            return
        }

        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: [UTType.item],
            asCopy: true
        )
        picker.allowsMultipleSelection = parameters.allowsMultipleSelection
        picker.delegate = self
        presenter.present(picker, animated: true)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        let completion = pendingFilePickerCompletion
        pendingFilePickerCompletion = nil
        // Cloud/File Provider URLs may require a security-scoped access
        // assertion even when the picker was opened with `asCopy: true`.
        // Keep the assertion alive while WKWebView consumes the URLs.
        activeFilePickerSecurityScopedURLs = urls.filter {
            $0.startAccessingSecurityScopedResource()
        }
        DispatchQueue.main.async {
            completion?(urls)
        }
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        let completion = pendingFilePickerCompletion
        pendingFilePickerCompletion = nil
        for url in activeFilePickerSecurityScopedURLs {
            url.stopAccessingSecurityScopedResource()
        }
        activeFilePickerSecurityScopedURLs.removeAll()
        completion?(nil)
    }

    static func jsQuote(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
    }

    /// document start 注入用：与 Android `CashTreesAndroid.getNfcStatus()` 字符串一致
    static func bridgeInjectionScript(
        nfcStatus: String,
        embeddedVer: String,
        pendingVer: String
    ) -> String {
        func esc(_ raw: String) -> String {
            Self.jsQuote(raw)
        }
        let nfcEsc = esc(nfcStatus)
        let verEsc = esc(embeddedVer)
        let pendingEsc = esc(pendingVer)
        let capabilityScript = CashTreesIOSCapabilities.assignmentScript()
        return """
        \(capabilityScript)

        window.__CT_IOS_NFC_STATUS__='\(nfcEsc)';
        window.__CT_EMBEDDED_PWA_VER__='\(verEsc)';
        window.__CT_EMBEDDED_PWA_PENDING_VER__='\(pendingEsc)';
        try {
          var consumed = sessionStorage.getItem('__CT_PWA_CONSUMED_PENDING__');
          if (consumed && consumed === window.__CT_EMBEDDED_PWA_PENDING_VER__) {
            window.__CT_EMBEDDED_PWA_PENDING_VER__ = '';
            var applied = sessionStorage.getItem('__CT_PWA_APPLIED_VER__');
            if (applied) window.__CT_EMBEDDED_PWA_VER__ = applied;
          }
        } catch (e) {}
        (function(){
          var H='\(cashTreesIOSWKHandlerName)';
          var voiceV4DocumentId=null;
          try {
            var bytes=window.crypto.getRandomValues(new Uint8Array(16));
            voiceV4DocumentId=Array.from(bytes,function(byte){return byte.toString(16).padStart(2,'0');}).join('');
            Object.defineProperty(window.document,'__CT_IOS_VOICE_V4_DOCUMENT__',{value:voiceV4DocumentId});
          } catch (_) {
            voiceV4DocumentId=null;
          }
          function postVoiceV4(action,payload){
            window.webkit.messageHandlers[H].postMessage(Object.assign({},payload||{},{action:action,voiceV4DocumentId:voiceV4DocumentId}));
          }
          function install(){
            if(!window.webkit||!window.webkit.messageHandlers||!window.webkit.messageHandlers[H])return false;
            if(window.CashTreesIOS&&typeof window.CashTreesIOS.bindPushIdentity==='function')return true;
            window.CashTreesIOS={
            // startSystemCall answers with callDialerStarted / callDialerFailed.
            dialerAck:true,
            getNfcStatus:function(){return window.__CT_IOS_NFC_STATUS__||'no_bridge';},
            getEmbeddedPwaVersion:function(){return window.__CT_EMBEDDED_PWA_VER__||'';},
            getEmbeddedPwaPendingVersion:function(){return window.__CT_EMBEDDED_PWA_PENDING_VER__||'';},
            applyEmbeddedPwaUpdate:function(){
              window.webkit.messageHandlers[H].postMessage({action:'applyEmbeddedPwaUpdate'});
            },
            startPhysicalCardBind:function(){
              window.webkit.messageHandlers[H].postMessage({action:'startPhysicalCardBind'});
            },
            cancelPhysicalCardBind:function(){
              window.webkit.messageHandlers[H].postMessage({action:'cancelPhysicalCardBind'});
            },
            saveRecoveryQrToPhotos:function(payload){
              payload=payload||{};
              window.webkit.messageHandlers[H].postMessage({
                action:'saveRecoveryQrToPhotos',
                dataUrl:payload.dataUrl||'',
                filename:payload.filename||'',
                requestId:payload.requestId||''
              });
            },
            saveFile:function(payload){
              payload=payload||{};
              window.webkit.messageHandlers[H].postMessage({
                action:'saveFile',
                dataUrl:payload.dataUrl||'',
                filename:payload.filename||'',
                mimeType:payload.mimeType||'application/octet-stream',
                requestId:payload.requestId||''
              });
            },
            accountCreateRegister:function(payload){
              payload=payload||{};
              window.webkit.messageHandlers[H].postMessage({action:'accountCreateRegister',reqId:payload.reqId,tag:payload.tag,password:payload.password});
            },
            secureScreen:function(payload){
              payload=payload||{};
              window.webkit.messageHandlers[H].postMessage({action:'secureScreen',on:payload.on===true});
            },
            scanQr:function(payload){
              payload=payload||{};
              window.webkit.messageHandlers[H].postMessage({
                action:'scanQr',
                requestId:payload.requestId||''
              });
            },
            requestCameraCapture:function(payload){
              payload=payload||{};
              window.webkit.messageHandlers[H].postMessage({
                action:'requestCameraCapture',
                requestId:payload.requestId||'',
                mediaType:payload.mediaType||'video'
              });
            },
            requestPhotoPicker:function(payload){
              payload=payload||{};
              window.webkit.messageHandlers[H].postMessage({
                action:'requestPhotoPicker',
                requestId:payload.requestId||''
              });
            },
            prepareSystemCall:function(payload){
              payload=payload||{};
              window.webkit.messageHandlers[H].postMessage({
                action:'prepareSystemCall',
                prepareId:payload.prepareId||'',
                peerAddress:payload.peerAddress||'',
                dialId:payload.dialId||'',
                tapAt:Number(payload.tapAt)||0
              });
            },
            voiceV4NativeCallLiveQuery:function(){
              window.webkit.messageHandlers[H].postMessage({action:'voiceV4NativeCallLiveQuery'});
            },
            cancelPreparedSystemCall:function(payload){
              payload=payload||{};
              window.webkit.messageHandlers[H].postMessage({
                action:'cancelPreparedSystemCall',
                prepareId:payload.prepareId||'',
                error:payload.error||''
              });
            },
            startSystemCall:function(payload){
              payload=payload||{};
              var m={
                action:'startSystemCall',
                prepareId:payload.prepareId||'',
                dialId:payload.dialId||'',
                callId:payload.callId||'',
                sessionId:payload.sessionId||'',
                peerAddress:payload.peerAddress||'',
                displayName:payload.displayName||'',
                dialerProto:Number(payload.dialerProto)||0,
                offerCreatedAt:Number(payload.offerCreatedAt)||0
              };
              if(payload.offer!==undefined)m.offer=payload.offer;
              if(m.dialerProto===4)m.voiceV4DocumentId=voiceV4DocumentId;
              window.webkit.messageHandlers[H].postMessage(m);
            },
            reportIncomingSystemCall:function(payload){
              payload=payload||{};
              var m={
                action:'reportIncomingSystemCall',
                callId:payload.callId||'',
                sessionId:payload.sessionId||'',
                peerAddress:payload.peerAddress||'',
                displayName:payload.displayName||'',
                claimedTag:payload.claimedTag||'',
                claimedAddress:payload.claimedAddress||'',
                identityWarning:payload.identityWarning||'',
                to:payload.to||'',
                proto:Number(payload.proto)||0,
                callerPgp:payload.callerPgp||'',
                callerRoute:payload.callerRoute||''
              };
              if(payload.offer!==undefined)m.offer=payload.offer;
              if(m.proto===4)m.voiceV4DocumentId=voiceV4DocumentId;
              window.webkit.messageHandlers[H].postMessage(m);
            },
            voiceV4AcceptReceived:function(payload){
              postVoiceV4('voiceV4AcceptReceived',payload);
            },
            voiceEphemeralPrepare:function(payload){
              postVoiceV4('voiceEphemeralPrepare',payload);
            },
            voiceEphemeralForget:function(payload){
              postVoiceV4('voiceEphemeralForget',payload);
            },
            voiceV4DecryptInner:function(payload){
              postVoiceV4('voiceV4DecryptInner',payload);
            },
            voiceV4CreateOffer:function(payload){
              postVoiceV4('voiceV4CreateOffer',payload);
            },
            voiceV4ResumeAnswer:function(payload){
              postVoiceV4('voiceV4ResumeAnswer',payload);
            },
            incomingCallUnlockShown:function(payload){
              postVoiceV4('incomingCallUnlockShown',payload);
            },
            voiceV4Hangup:function(payload){
              postVoiceV4('voiceV4Hangup',payload);
            },
            endSystemCall:function(payload){
              payload=payload||{};
              window.webkit.messageHandlers[H].postMessage({
                action:'endSystemCall',
                callId:payload.callId||'',
                sessionId:payload.sessionId||''
              });
            },
            openURL:function(payload){
              payload=payload||{};
              window.webkit.messageHandlers[H].postMessage({
                action:'openURL',
                url:payload.url||''
              });
            },
            openInAppBrowser:function(payload){
              payload=payload||{};
              window.webkit.messageHandlers[H].postMessage({
                action:'openInAppBrowser',
                url:payload.url||'',
                requestId:payload.requestId||''
              });
            },
            queryInstalledApps:function(payload){
              payload=payload||{};
              window.webkit.messageHandlers[H].postMessage({
                action:'queryInstalledApps',
                requestId:payload.requestId||'',
                queries:payload.queries||[]
              });
            },
            listInstalledWalletApps:function(payload){
              payload=payload||{};
              window.webkit.messageHandlers[H].postMessage({
                action:'listInstalledWalletApps',
                requestId:payload.requestId||'',
                queries:payload.queries||[]
              });
            },
            publishAppState:function(state){
              window.webkit.messageHandlers[H].postMessage({
                action:'publishAppState',
                state:state||{}
              });
            },
            clearOfflineChatAlerts:function(){
              window.webkit.messageHandlers[H].postMessage({
                action:'clearOfflineChatAlerts'
              });
            },
            notifyBackgroundChat:function(payload){
              payload=payload||{};
              window.webkit.messageHandlers[H].postMessage({
                action:'notifyBackgroundChat',
                badge:payload.badge,
                appIconBadge:payload.appIconBadge,
                title:payload.title||'',
                body:payload.body||''
              });
            },
            bindPushIdentity:function(payload){
              payload=payload||{};
              window.webkit.messageHandlers[H].postMessage({
                action:'bindPushIdentity',
                eoa:payload.eoa||'',
                pgpKeyId:payload.pgpKeyId||'',
                voiceV4DocumentId:voiceV4DocumentId
              });
            },
            setNativeChatPgpSecrets:function(payload){
              payload=payload||{};
              window.webkit.messageHandlers[H].postMessage({
                action:'setNativeChatPgpSecrets',
                publicKeyArmor:payload.publicKeyArmor||'',
                pgpKeyId:payload.pgpKeyId||'',
                routePublicKeyArmor:payload.routePublicKeyArmor||'',
                entryDomains:Array.isArray(payload.entryDomains)?payload.entryDomains:[],
                siNodes:Array.isArray(payload.siNodes)?payload.siNodes:[],
                mailboxIp:payload.mailboxIp||'',
                eoa:payload.eoa||''
              });
            },
            setNativeSiNodeRoster:function(payload){
              payload=payload||{};
              window.webkit.messageHandlers[H].postMessage({
                action:'setNativeSiNodeRoster',
                siNodes:Array.isArray(payload.siNodes)?payload.siNodes:[],
                mailboxIp:payload.mailboxIp||''
              });
            },
            postPgpCiphertext:function(payload){
              payload=payload||{};
              var m={
                action:'postPgpCiphertext',
                requestId:payload.requestId||'',
                data:payload.data||'',
                excludeIps:Array.isArray(payload.excludeIps)?payload.excludeIps:[]
              };
              if(payload.purpose==='voice-offer'){m.purpose='voice-offer';}
              window.webkit.messageHandlers[H].postMessage(m);
            },
            chatModuleCommand:function(payload){
              payload=payload||{};
              var command=payload.command||payload||{};
              window.webkit.messageHandlers[H].postMessage({
                action:'chatModuleCommand',
                command:command,
                voiceV4DocumentId:command.generation===undefined&&command.type!=='chatImageUpload'&&command.type!=='chatFileUpload'?null:voiceV4DocumentId
              });
            },
            endSystemCall:function(payload){
              payload=payload||{};
              window.webkit.messageHandlers[H].postMessage({action:'chatModuleCommand',command:{type:'endSystemCall',reqId:payload.reqId,callId:payload.callId||'',sessionId:payload.sessionId||''}});
            },
            dismissIncomingSystemCall:function(payload){
              payload=payload||{};
              window.webkit.messageHandlers[H].postMessage({action:'chatModuleCommand',command:{type:'dismissIncomingSystemCall',reqId:payload.reqId,callId:payload.callId||'',sessionId:payload.sessionId||''}});
            },
            uiLockState:function(payload){
              payload=payload||{};
              window.webkit.messageHandlers[H].postMessage({action:'chatModuleCommand',command:{type:'uiLockState',reqId:payload.reqId,locked:payload.locked===true}});
            },
            nativeIdentityCheck:function(payload){
              payload=payload||{};
              var command={type:'nativeIdentityCheck',reqId:payload.reqId,eoa:payload.eoa||''};
              if(payload.generation!==undefined) { command.callId=payload.callId; command.sessionId=payload.sessionId; command.generation=payload.generation; }
              window.webkit.messageHandlers[H].postMessage({action:'chatModuleCommand',command:command,voiceV4DocumentId:payload.generation===undefined?null:voiceV4DocumentId});
            },
            chatModuleSignResponse:function(payload){
              payload=payload||{};
              window.webkit.messageHandlers[H].postMessage({
                action:'chatModuleSignResponse',
                reqId:payload.reqId,
                ok:!!payload.ok,
                signature:payload.signature||'',
                error:payload.error||''
              });
            },
            registerPushDeviceHttp:function(payload){
              payload=payload||{};
              window.webkit.messageHandlers[H].postMessage({
                action:'registerPushDeviceHttp',
                requestId:payload.requestId||'',
                url:payload.url||'',
                body:payload.body||''
              });
            }
          };
            return true;
          }
          if(install())return;
          var n=0;
          var t=setInterval(function(){
            if(install()||++n>=200)clearInterval(t);
          },25);
        })();
        """
    }

    /// Report "render ready" only after `load` plus two animation frames, so
    /// SwiftUI fades the splash into already-painted WebView pixels.
    static func renderReadyInjectionScript() -> String {
        """
        (function(){
          var sent = false;
          function notifyReady() {
            if (sent) return;
            sent = true;
            try {
              window.webkit.messageHandlers.\(cashTreesIOSWKHandlerName).postMessage({action:'webContentReady'});
            } catch (_) {}
          }
          function afterPaint() {
            requestAnimationFrame(function() {
              requestAnimationFrame(function() {
                notifyReady();
              });
            });
          }
          if (document.readyState === 'complete') {
            afterPaint();
            return;
          }
          window.addEventListener('load', function() {
            afterPaint();
          }, { once: true });
          setTimeout(function() {
            afterPaint();
          }, 1800);
        })();
        """
    }

    /// Close the keyboard when a call screen takes over (see `prepareSystemCall`).
    /// Dial screen waiting for the page's offer (main thread only).
    private var pendingPreparedScreen: (prepareId: String, address: String, work: DispatchWorkItem)?
    /// Longest the call screen waits for the offer before it shows anyway.
    static let preparedScreenMaxWait: TimeInterval = 0.6

    func schedulePreparedScreen(prepareId: String, address: String) {
        pendingPreparedScreen?.work.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.presentPreparedScreen(reason: "timeout")
        }
        pendingPreparedScreen = (prepareId, address, work)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.preparedScreenMaxWait, execute: work)
    }

    /// Show the waiting dial screen now. `reason`: offer (signal came), timeout,
    /// start (startSystemCall came first) or failed. A `prepareId` must match.
    func presentPreparedScreen(reason: String, prepareId: String = "") {
        guard let pending = pendingPreparedScreen else { return }
        if !prepareId.isEmpty, !pending.prepareId.isEmpty, prepareId != pending.prepareId { return }
        pendingPreparedScreen = nil
        pending.work.cancel()
        BeamioInCallScreenModel.shared.beginPrepared(prepareId: pending.prepareId, address: pending.address)
        // Then close the keyboard, on the next main-queue turn so the call
        // screen is drawn first (closing it takes ~0.2 s). With it open, a
        // lock during the dial makes iOS rebuild the keyboard for the app
        // snapshot, which hung the main thread past the 10 s watchdog
        // (0x8BADF00D) and killed the dial mid-ring. `startSystemCall`
        // closes it again before CallKit starts.
        DispatchQueue.main.async { [weak self] in
            self?.dismissKeyboardForCall(stage: "prepare")
        }
    }

    /// Drop a dial screen that was never shown. True when one was waiting.
    func dropPreparedScreen(prepareId: String) -> Bool {
        guard let pending = pendingPreparedScreen else { return false }
        if !prepareId.isEmpty, !pending.prepareId.isEmpty, prepareId != pending.prepareId { return false }
        pendingPreparedScreen = nil
        pending.work.cancel()
        return true
    }

    func dismissKeyboardForCall(stage: String) {
        _ = UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil
        )
        webView?.endEditing(true)
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        // The window channel window.BeamioShellRecord (spec r3oq (a)): its own handler name; the CashTreesIOS path below is unchanged.
        if message.name == CashTreesShellRecordWindow.handlerName {
            handleShellRecordWindowMessage(message)
            return
        }
        guard message.name == cashTreesIOSWKHandlerName,
              let body = message.body as? [String: Any],
              let action = body["action"] as? String
        else { return }
        let frame = message.frameInfo
        let trustedNativeSource = NativeBridgeTrust.currentBundleIsTrusted(
            isMainFrame: frame.isMainFrame,
            scheme: frame.securityOrigin.protocol,
            host: frame.securityOrigin.host,
            port: frame.securityOrigin.port,
            documentTreeSHA256: committedMainDocumentTreeSHA256,
            frameDocumentURL: frame.request.url,
            committedDocumentURL: committedMainDocumentURL
        )
        if let command = PwaWalletSyncBridge.walletSyncCommand(in: body) {
            pwaWalletSyncGate.handle(command: command, trustedOrigin: trustedNativeSource) { [weak self] ack in
                DispatchQueue.main.async { self?.dispatchIOSBridgeJsonToWeb(ack) }
            }
            return
        }
        // New-account onboarding on the PWA page: accountCreateRegister and secureScreen, with the same per-message source checks.
        if CashTreesAccountCreateBridge.handles(action) {
            let trusted = CashTreesAccountCreateBridge.isTrustedSource(
                isMainFrame: frame.isMainFrame,
                scheme: frame.securityOrigin.protocol,
                host: frame.securityOrigin.host,
                port: frame.securityOrigin.port,
                bundleTrusted: trustedNativeSource
            )
            if action == CashTreesAccountCreateBridge.secureScreenAction {
                dispatchIOSBridgeJsonToWeb(CashTreesAccountCreateBridge.secureScreenAnswer(body: body, trusted: trusted, shield: CashTreesG0PrivacyShield.shared))
                return
            }
            guard trusted else {
                dispatchIOSBridgeJsonToWeb(CashTreesAccountCreateBridge.refusal(reqId: body["reqId"], error: "origin_refused"))
                return
            }
            guard let command = CashTreesAccountCreateBridge.registerCommand(from: body) else {
                dispatchIOSBridgeJsonToWeb(CashTreesAccountCreateBridge.refusal(reqId: body["reqId"], error: "bad_request"))
                return
            }
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                BeamioConetChatModule.handleCommand(command) { payload in
                    DispatchQueue.main.async { self?.dispatchIOSBridgeJsonToWeb(payload) }
                }
            }
            return
        }
        if let proxy = PasscodeEventOutlet.proxy(
            trusted: trustedNativeSource,
            scheme: frame.securityOrigin.protocol,
            host: frame.securityOrigin.host,
            port: frame.securityOrigin.port,
            documentURL: committedMainDocumentURL?.absoluteString,
            documentTreeSHA256: committedMainDocumentTreeSHA256
        ) {
            passcodeReplyProxy.record(proxy)
        }
        // External links are not gated by the bundle trust check (BeamioExternalURL); only the URL rules apply there.
        // Every other action keeps the trust check below.
        if BeamioBridgeRoute.route(action: action, trusted: trustedNativeSource) == .openExternal {
            let url = body["url"] as? String
            DispatchQueue.main.async { BeamioExternalURL.open(url, opener: BeamioExternalURL.systemOpener) }
            return
        }
        guard trustedNativeSource else {
            if action == "chatModuleCommand" {
                let command = body["command"] as? [String: Any] ?? body
                dispatchIOSBridgeJsonToWeb([
                    "action": "chatModuleEvent",
                    "event": [
                        "type": "ack",
                        "reqId": command["reqId"] ?? NSNull(),
                        "ok": false,
                        "error": NativeBridgeTrust.untrustedSourceErrorCode(forCommand: command["type"] as? String ?? ""),
                    ],
                ])
            }
            return
        }
        let sourceVoiceDocument: VoiceV4Document? = (body["voiceV4DocumentId"] as? String).flatMap { id in
            OfferV4Verifier.hex32(id) ? VoiceV4Document(generation: voiceV4Page, id: id) : nil
        }
        let voiceDocument = sourceVoiceDocument.flatMap { $0.id == boundVoiceV4DocumentId ? $0 : nil }
        let replyVoiceV4 = { [weak self] (ack: [String: Any]) in
            guard let voiceDocument else { return }
            self?.dispatchIOSBridgeJsonToWeb(ack, voiceDocument: voiceDocument)
        }
        switch action {
        case "voiceV4CreateOffer":
            guard let voiceDocument else { break }
            guard let reqId = VoiceV4EphemeralBridge.requestId(body),
                  let to = body["to"] as? String,
                  let eoa = body["eoa"] as? String else {
                if let reqId = VoiceV4EphemeralBridge.requestId(body) {
                    replyVoiceV4(VoiceV4BridgeAck.failure(reqId: reqId, code: "bad_request"))
                }
                break
            }
            let authorized = VoiceV4HostCall.shared.runtimeReady(eoa: eoa)
            // Pin 77a3b5c: cv/cV each carry own receive-relay PGP armor from the verified table.
            VoiceV4RelayTransport.liveIO(localEoa: eoa, peerEoa: to).routes { table in
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.voiceV4Page == voiceDocument.generation else { return }
                    guard let relays = VoiceV4RelayRule.pickOfferRelays(table,
                            sdk: VoiceV4RelaySDKPin.production) else {
                        replyVoiceV4(VoiceV4BridgeAck.failure(reqId: reqId, code: "not_ready"))
                        return
                    }
                    self.voiceV4OfferFactory.create(to: to, eoa: eoa, reqId: reqId, relays: relays,
                        runtimeReady: { authorized }) { [weak self] ack in
                        DispatchQueue.main.async {
                            guard let self, self.voiceV4Page == voiceDocument.generation else { return }
                            if ack["ok"] as? Bool == true, !VoiceV4HostCall.shared.retainOutgoing(ack, reset: {
                                self.voiceV4OfferFactory.reset()
                            }) {
                                self.voiceV4OfferFactory.reset()
                                replyVoiceV4(VoiceV4BridgeAck.failure(reqId: reqId, code: "not_ready"))
                                return
                            }
                            replyVoiceV4(ack)
                        }
                    }
                }
            }
        case "voiceEphemeralPrepare":
            guard voiceDocument != nil else { break }
            voiceV4EphemeralBridge.prepare(body) { ack in
                DispatchQueue.main.async { replyVoiceV4(ack) }
            }
        case "voiceEphemeralForget":
            guard voiceDocument != nil else { break }
            if let sid = body["sid"] as? String, OfferV4Verifier.hex32(sid) {
                VoiceV4HostCall.shared.forgetAbandonedOffer(sid: sid)
            }
            if let ack = voiceV4EphemeralBridge.forget(body) {
                replyVoiceV4(ack)
            }
        case "voiceV4AcceptReceived":
            guard voiceDocument != nil, let reqId = VoiceV4EphemeralBridge.requestId(body),
                  let generation = body["generation"] as? String else { break }
            let verified = body["eoa"] as? String == BeamioConetChatSignBroker.currentSignerEoa().lowercased() &&
                body["eoa"] as? String == BeamioNativeAccountPointer.get().lowercased() &&
                voiceV4OfferLedger.verifyReceivedAccept(body, nowMs: Int64(Date().timeIntervalSince1970 * 1000))
            let ack = verified && VoiceV4HostCall.shared.accept(body)
                ? VoiceV4BridgeAck.generationPhase(reqId: reqId, generation: generation, phase: "verified_accept")
                : VoiceV4BridgeAck.generationFailure(reqId: reqId, generation: generation, code: "invalid_accept")
            if let ack { replyVoiceV4(ack) }
        case "voiceV4DecryptInner":
            guard let voiceDocument else { break }
            guard let reqId = VoiceV4EphemeralBridge.requestId(body),
                  let generation = body["generation"] as? String,
                  OfferV4Verifier.hex32(generation),
                  let armor = body["armor"] as? String,
                  armor.utf8.count <= BeamioVoiceV4.maxChatBytes,
                  body["eoa"] as? String == BeamioNativeAccountPointer.get().lowercased(),
                  let sids = voiceV4OfferLedger.ownSids(
                    for: body, currentEoa: BeamioConetChatSignBroker.currentSignerEoa().lowercased())
            else {
                if let reqId = VoiceV4EphemeralBridge.requestId(body),
                   let generation = body["generation"] as? String,
                   let ack = VoiceV4BridgeAck.generationFailure(
                    reqId: reqId, generation: generation, code: "invalid_call") {
                    replyVoiceV4(ack)
                }
                break
            }
            VoiceV4SdkAdapter.decryptInner(armor: armor, localSids: sids) { [weak self] result in
                DispatchQueue.main.async {
                    guard let self, self.voiceV4Page == voiceDocument.generation else { return }
                    let stillCurrent = self.voiceV4OfferLedger.ownSids(
                        for: body, currentEoa: BeamioConetChatSignBroker.currentSignerEoa().lowercased()) == sids &&
                        body["eoa"] as? String == BeamioNativeAccountPointer.get().lowercased()
                    let ack: [String: Any]
                    switch result {
                    case .success(let plaintext) where stillCurrent:
                        ack = ["type": "ack", "reqId": reqId, "generation": generation,
                               "ok": true, "result": ["plaintext": plaintext]]
                    case .failure(let failure):
                        ack = ["type": "ack", "reqId": reqId, "generation": generation,
                               "ok": false, "error": failure.rawValue]
                    default:
                        ack = ["type": "ack", "reqId": reqId, "generation": generation,
                               "ok": false, "error": "invalid_call"]
                    }
                    replyVoiceV4(ack)
                }
            }
        case "voiceV4ResumeAnswer":
            guard let voiceDocument else { break }
            VoiceV4HostCall.shared.resume(body) { [weak self] ack, next in
                self?.dispatchIOSBridgeJsonToWeb(ack, voiceDocument: voiceDocument, completion: next)
            }
        case "incomingCallUnlockShown":
            guard voiceDocument != nil else { break }
            let ok = VoiceV4HostCall.shared.shown(body)
            if let id = VoiceV4EphemeralBridge.requestId(body), let generation = body["generation"] as? String {
                var ack = ok ? VoiceV4BridgeAck.forget(reqId: id) : VoiceV4BridgeAck.failure(reqId: id, code: "invalid_call")
                ack["generation"] = generation
                replyVoiceV4(ack)
            }
        case "voiceV4Hangup":
            guard voiceDocument != nil else { break }
            _ = VoiceV4HostCall.shared.hangup(body)
        case "startPhysicalCardBind":
            DispatchQueue.main.async { [weak self] in self?.armNfcPhysicalCardRead() }
        case "cancelPhysicalCardBind":
            DispatchQueue.main.async { [weak self] in self?.disarmNfcReader(notifyWeb: true, error: "cancelled") }
        case "saveRecoveryQrToPhotos":
            let dataUrl = body["dataUrl"] as? String
            let filename = body["filename"] as? String
            let requestId = body["requestId"] as? String
            saveRecoveryQrToPhotos(dataUrl: dataUrl, filename: filename, requestId: requestId)
        case "saveFile":
            let dataUrl = body["dataUrl"] as? String
            let filename = body["filename"] as? String
            let mimeType = body["mimeType"] as? String
            let requestId = body["requestId"] as? String
            saveFile(dataUrl: dataUrl, filename: filename, mimeType: mimeType, requestId: requestId)
        case "scanQr":
            let requestId = body["requestId"] as? String
            DispatchQueue.main.async { [weak self] in
                self?.presentGeneralQRScanner(requestId: requestId, filter: .anyText, bridgeAction: "scanQr")
            }
        case "requestCameraCapture":
            let requestId = body["requestId"] as? String ?? ""
            DispatchQueue.main.async { [weak self] in
                self?.presentCameraCapture(requestId: requestId)
            }
        case "requestPhotoPicker":
            let requestId = body["requestId"] as? String ?? ""
            DispatchQueue.main.async { [weak self] in
                self?.presentPhotoPicker(requestId: requestId)
            }
        case "voiceV4NativeCallLiveQuery":
            dispatchIOSBridgeJsonToWeb(BeamioNativeCallLiveWire.queryReply(
                live: BeamioVoipIncomingBootstrap.shared.callKit.hasNativeCallNow()
            ))
        case "prepareSystemCall":
            // Dial pressed: show the native call screen ("Calling…") at once
            // while the PWA still resolves routes and builds the offer.
            let prepareId = body["prepareId"] as? String ?? ""
            let peerAddress = body["peerAddress"] as? String ?? ""
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if BeamioPrepareDialerReply.wantsAnswer(prepareId: prepareId) {
                    let manager = BeamioVoipIncomingBootstrap.shared.callKit
                    guard manager.admitPreparedDial(prepareId: prepareId) else {
                        _ = self.dropPreparedScreen(prepareId: prepareId)
                        _ = BeamioInCallScreenModel.shared.cancelPrepared(prepareId: prepareId)
                        self.dispatchIOSBridgeJsonToWeb(BeamioPrepareDialerReply.answer(prepareId: prepareId, busy: true))
                        return
                    }
                    self.schedulePreparedScreen(prepareId: prepareId, address: peerAddress)
                    self.dispatchIOSBridgeJsonToWeb(BeamioPrepareDialerReply.answer(prepareId: prepareId, busy: false))
                    return
                }
                // The screen waits until the page has handed the signed, encrypted
                // offer to us (`postPgpCiphertext` purpose voice-offer), at most
                // 0.6 s: covering the WebView at once slowed the page's offer work
                // (dial → mailbox 5.6 s median, 1.4 s when it finished first).
                self.schedulePreparedScreen(prepareId: prepareId, address: peerAddress)
            }
        case "cancelPreparedSystemCall":
            let prepareId = body["prepareId"] as? String ?? ""
            let error = (body["error"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            DispatchQueue.main.async { [weak self] in
                BeamioVoipIncomingBootstrap.shared.callKit.releasePreparedDial(prepareId: prepareId)
                if error.isEmpty, self?.dropPreparedScreen(prepareId: prepareId) == true {
                    // Cancelled before the screen was shown: nothing to close.
                    return
                }
                // A failure still shows its reason, so show a screen still waiting first.
                if !error.isEmpty { self?.presentPreparedScreen(reason: "failed", prepareId: prepareId) }
                if !error.isEmpty {
                    // Show why the dial failed on the call screen; End closes it.
                    if BeamioInCallScreenModel.shared.failPrepared(prepareId: prepareId, message: error) {
                        NSLog("[BeamioInCall] prepared dial failed; reason shown on call screen")
                    }
                } else if BeamioInCallScreenModel.shared.cancelPrepared(prepareId: prepareId) {
                    NSLog("[BeamioInCall] prepared call screen closed by PWA")
                }
            }
        case "startSystemCall":
            let callId = body["callId"] as? String ?? ""
            let sessionId = body["sessionId"] as? String ?? ""
            let peerAddress = body["peerAddress"] as? String ?? ""
            let prepareId = body["prepareId"] as? String ?? ""
            let dialerProto = (body["dialerProto"] as? NSNumber)?.intValue ?? 0
            if dialerProto == 4 {
                guard let voiceDocument else { return }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.voiceV4Page == voiceDocument.generation else { return }
                    _ = self.dropPreparedScreen(prepareId: prepareId)
                    let cancelled = BeamioInCallScreenModel.shared.wasPrepareCancelled(prepareId)
                    BeamioVoipIncomingBootstrap.shared.callKit.releasePreparedDial(prepareId: prepareId)
                    if !cancelled, !BeamioVoipIncomingBootstrap.shared.admitOutgoingDial(callId: callId, sessionId: sessionId) {
                        _ = BeamioInCallScreenModel.shared.cancelPrepared(prepareId: prepareId)
                        return
                    }
                    let started = !cancelled && VoiceV4HostCall.shared.startOutgoing(body)
                    if !started { _ = BeamioInCallScreenModel.shared.cancelPrepared(prepareId: prepareId) }
                    replyVoiceV4(["action": started ? "callDialerStarted" : "callDialerFailed",
                                  "callId": callId, "sessionId": sessionId])
                }
                return
            }
            // The offer's createdAt (ms): the dialer's ring window starts there.
            let offerCreatedAtMs: Int = (body["offerCreatedAt"] as? Int)
                ?? Int((body["offerCreatedAt"] as? Double) ?? 0)
            // A dial (voice v3) carries dialerProto; an in-page answer reuses this
            // action without it. The dialer opens no channel until the callee's accept.
            let isDial: Bool = {
                if let n = body["dialerProto"] as? Int { return n == 3 }
                if let n = body["dialerProto"] as? Double { return Int(n) == 3 }
                return false
            }()
            // B35: never pass peer/tag into CallKit — dual EOA/@tag collapses
            // the system in-call bottom bar. Opaque "Beamio" only.
            if isDial {
            }
            DispatchQueue.main.async { [weak self] in
                if BeamioInCallScreenModel.shared.wasPrepareCancelled(prepareId) {
                    // The user hung up on the prepared screen before the offer
                    // was ready. Do not ring the callee; let the PWA clean up.
                    NSLog("[BeamioInCall] startSystemCall dropped; dial was cancelled while preparing")
                    if isDial {
                    }
                    BeamioVoipIncomingBootstrap.shared.emitCallActionToWeb(
                        "callEnded",
                        callId: callId,
                        sessionId: sessionId
                    )
                    return
                }
                if isDial {
                    BeamioVoipIncomingBootstrap.shared.callKit.releasePreparedDial(prepareId: prepareId)
                    guard BeamioVoipIncomingBootstrap.shared.admitOutgoingDial(callId: callId, sessionId: sessionId) else {
                        _ = self?.dropPreparedScreen(prepareId: prepareId)
                        _ = BeamioInCallScreenModel.shared.cancelPrepared(prepareId: prepareId)
                        return
                    }
                }
                // No offer signal came (older page): show the waiting screen now.
                self?.presentPreparedScreen(reason: "start", prepareId: prepareId)
                if isDial {
                    self?.dismissKeyboardForCall(stage: "start")
                    // Attach before CallKit: a dial the shell cannot run never
                    // gets a system call, and its CallKit result finds the dialer.
                    let attached = BeamioNativeVoiceSignaling.attachOutgoingDialer(
                        callId: callId,
                        sessionId: sessionId,
                        peerEoa: peerAddress,
                        offerCreatedAtMs: offerCreatedAtMs
                    )
                    // The page cancels the offer itself when the dialer did not
                    // start (or when this answer never comes).
                    BeamioVoipIncomingBootstrap.shared.emitCallActionToWeb(
                        attached ? "callDialerStarted" : "callDialerFailed",
                        callId: callId,
                        sessionId: sessionId
                    )
                    if !attached {
                        BeamioInCallScreenModel.shared.cancelPrepared(prepareId: prepareId)
                        return
                    }
                }
                BeamioVoipIncomingBootstrap.shared.callKit.startOutgoing(
                    callId: callId,
                    handle: "Beamio",
                    sessionId: sessionId
                )
                // Inside the shell the dialer uses the same native call screen
                // as the callee; the PWA hides its own call page here.
                if isDial {
                    BeamioInCallScreenModel.shared.beginOutgoing(
                        callId: callId,
                        sessionId: sessionId,
                        address: peerAddress
                    )
                }
            }
        case "reportIncomingSystemCall":
            let callId = body["callId"] as? String ?? ""
            let sessionId = body["sessionId"] as? String ?? ""
            let peerAddress = body["peerAddress"] as? String ?? ""
            let displayName = body["displayName"] as? String
                ?? (peerAddress.isEmpty ? "Beamio call" : peerAddress)
            let claimedTag = body["claimedTag"] as? String ?? ""
            let claimedAddress = body["claimedAddress"] as? String ?? ""
            let identityWarning = body["identityWarning"] as? String ?? ""
            let to = body["to"] as? String ?? ""
            // The PWA already verified the v3 offer: cache the caller's keys, so
            // CallKit Answer / Decline need not wait for the mailbox fetch.
            let offerProto: Int = (body["proto"] as? Int) ?? Int((body["proto"] as? Double) ?? 0)
            if offerProto == 4 {
                guard voiceDocument != nil else { return }
                VoiceV4HostCall.shared.reportFromPage(body)
                return
            }
            // A proto 3 page offer is refused whether or not callId is empty; an empty callId must not ring.
            if offerProto == 3 {
                let tagHint = claimedTag.trimmingCharacters(in: .whitespacesAndNewlines)
                let displayHint = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
                let tag: String = {
                    if !tagHint.isEmpty { return tagHint }
                    if !displayHint.isEmpty && displayHint.caseInsensitiveCompare("Beamio") != .orderedSame {
                        return displayHint
                    }
                    return ""
                }()
                let short: String = {
                    if peerAddress.count >= 10 {
                        return String(peerAddress.prefix(6)) + "…" + String(peerAddress.suffix(4))
                    }
                    return peerAddress
                }()
                let pageOffer = BeamioVoiceOfferIdentity.Resolved(
                    callerEoa: peerAddress,
                    beamioTag: tag,
                    shortAddress: short,
                    callId: callId,
                    sessionId: sessionId,
                    to: to.trimmingCharacters(in: .whitespacesAndNewlines),
                    proto: offerProto,
                    callerPgpArmored: BeamioVoiceOfferIdentity.Resolved.decodeArmor(body["callerPgp"] as? String ?? ""),
                    callerRouteArmored: BeamioVoiceOfferIdentity.Resolved.decodeArmor(body["callerRoute"] as? String ?? "")
                )
                // A proto 3 page offer is refused here: declined, no ring, no cache, and no CallKit report below.
                BeamioNativeVoiceSignaling.declineProto3Incoming(pageOffer)
                return
            }
            DispatchQueue.main.async {
                BeamioVoipIncomingBootstrap.shared.reportIncomingCallKit(
                    callId: callId,
                    sessionId: sessionId,
                    peerAddress: peerAddress,
                    displayName: displayName,
                    claimedTag: claimedTag,
                    claimedAddress: claimedAddress,
                    identityWarning: identityWarning
                )
            }
        case "endSystemCall":
            let callId = body["callId"] as? String ?? ""
            let sessionId = body["sessionId"] as? String ?? ""
            DispatchQueue.main.async {
                if VoiceV4HostCall.shared.keepsNativeAnswerFromPage(callId: callId, sessionId: sessionId) { return }
                if VoiceV4HostCall.shared.cancelBeforeSetup(callId: callId, sessionId: sessionId) { return }
                BeamioVoipIncomingBootstrap.shared.callKit.end(callId: callId, sessionId: sessionId)
            }
        case "webContentReady":
            DispatchQueue.main.async { [weak self] in self?.beginInitialWebHandoffIfNeeded() }
        case "openInAppBrowser":
            let inAppUrl = body["url"] as? String
            let inAppRequestId = body["requestId"] as? String
            DispatchQueue.main.async { [weak self] in
                self?.presentInAppBrowserFromBridge(inAppUrl, requestId: inAppRequestId)
            }
        case "queryInstalledApps", "listInstalledWalletApps":
            let walletListRequestId = body["requestId"] as? String
            let queries = body["queries"]
            DispatchQueue.main.async { [weak self] in
                self?.queryInstalledAppsFromBridge(
                    action: action,
                    requestId: walletListRequestId,
                    queriesRaw: queries
                )
            }
        case "applyEmbeddedPwaUpdate":
            Task { @MainActor [weak self] in
                guard let self, let webView = self.webView else { return }
                let host = CashTreesLocalPWAHost.shared
                let consumedPending = host.pendingUpdateVersion() ?? ""
                let ok = await host.applyPendingUpdate()
                let active = host.activeVersion()
                if ok {
                    let consumed = consumedPending
                    // Staging is already active. Remember that pending version so the
                    // document-start script does not paint the update bar again after reload.
                    let js = """
                    try {
                      sessionStorage.setItem('__CT_PWA_APPLIED_VER__', '\(Self.jsQuote(active))');
                      sessionStorage.setItem('__CT_PWA_CONSUMED_PENDING__', '\(Self.jsQuote(consumed))');
                    } catch (e) {}
                    window.__CT_EMBEDDED_PWA_VER__='\(Self.jsQuote(active))';
                    window.__CT_EMBEDDED_PWA_PENDING_VER__='';
                    """
                    _ = try? await webView.evaluateJavaScript(js)
                    webView.reload()
                    return
                }
                let err = host.lastError ?? "No staged update"
                let stale = err == "No staged update" || err == "No staged PWA update"
                if stale {
                    let js = """
                    window.__CT_EMBEDDED_PWA_VER__='\(Self.jsQuote(active))';
                    window.__CT_EMBEDDED_PWA_PENDING_VER__='';
                    """
                    _ = try? await webView.evaluateJavaScript(js)
                    self.dispatchIOSBridgeJsonToWeb([
                        "action": "applyEmbeddedPwaUpdate",
                        "ok": false,
                        "ver": active,
                        "error": err,
                    ])
                    return
                }
                self.dispatchIOSBridgeJsonToWeb([
                    "action": "applyEmbeddedPwaUpdate",
                    "ok": false,
                    "ver": active,
                    "error": err,
                ])
            }
        case "publishAppState":
            let state = body["state"] as? [String: Any]
            DispatchQueue.main.async {
                CashTreesNativeAppStateBridge.applyFromWebPayload(state)
            }
        case "clearOfflineChatAlerts":
            // PWA entered Chat: tray only; unread badge restored by next publishAppState.
            DispatchQueue.main.async {
                CashTreesNativeAppStateBridge.clearOfflineChatAlerts(resetBadge: false)
            }
        case "notifyBackgroundChat":
            DispatchQueue.main.async {
                CashTreesNativeAppStateBridge.notifyBackgroundChat(from: body)
            }
        case "setNativeChatPgpSecrets":
            DispatchQueue.main.async {
                let ok = BeamioChatPgpKeychain.upsert(eoa: BeamioNativeAccountPointer.get(), fromWeb: body)
                NSLog("[CashTreesIOS] setNativeChatPgpSecrets ok=%@", ok ? "true" : "false")
            }
        case "setNativeVoiceRelayNodes":
            // Voice v3: the web list selects nothing and is not stored. It only refreshes the chain-verified table.
            let nodes = body["nodes"] as? [[String: Any]] ?? []
            DispatchQueue.global(qos: .utility).async {
                BeamioVoiceV3.RelayNodes.noteBridgeRoster(nodes)
            }
        case "setNativeSiNodeRoster":
            // The web roster never writes the selection table: it only refreshes the chain-verified table.
            DispatchQueue.global(qos: .utility).async {
                BeamioGuardianRoster.kick()
            }
        case "postPgpCiphertext":
            let requestId = (body["requestId"] as? String) ?? ""
            let armor = (body["data"] as? String) ?? ""
            let excludeRaw = body["excludeIps"] as? [Any] ?? []
            let exclude = Set(excludeRaw.compactMap { $0 as? String })
            if (body["purpose"] as? String) == "voice-offer" {
                // The page handed us the dial's offer: the call screen may cover it now.
                DispatchQueue.main.async { [weak self] in
                    self?.presentPreparedScreen(reason: "offer")
                }
            }
            DispatchQueue.global(qos: .utility).async { [weak self] in
                var blocked = exclude
                let mailbox = BeamioChatPgpKeychain.loadMailboxIp()
                if !mailbox.isEmpty { blocked.insert(mailbox) }
                let result = BeamioSiCipherPost.post(
                    armor: armor,
                    nodes: BeamioChatPgpKeychain.loadSiNodes(),
                    excludeIps: blocked
                )
                DispatchQueue.main.async {
                    self?.dispatchIOSBridgeJsonToWeb([
                        "action": "postPgpCiphertext",
                        "requestId": requestId,
                        "ok": result.ok,
                        "status": result.status,
                        "body": result.body,
                        "error": result.error,
                    ])
                }
            }
        case "chatModuleCommand":
            let command = ChatApiBaseOverride.apply(body["command"] as? [String: Any] ?? body)
            if let type = command["type"] as? String,
               type == "nativeIdentityCheck", command["generation"] != nil {
                guard voiceDocument != nil else { return }
                VoiceV4HostCall.shared.unlock(command) { ack in
                    replyVoiceV4(["action": "chatModuleEvent", "event": ack])
                }
                return
            }
            if command["type"] as? String == "chatImageUpload" {
                guard let document=voiceDocument, currentDocumentPasscodeProxy() != nil,
                      PasscodeCommandWhitelist.refusal(for:command)==nil,
                      let rid=command["reqId"] as? Int else {return}
                let scope=imageDocument
                DispatchQueue.global(qos:.userInitiated).async { [weak self] in
                    BeamioConetChatModule.handleImageUpload(command,document:scope) { [weak self] payload in
                        DispatchQueue.main.async {
                            guard let self, self.imageDocument === scope,
                                  let ack=payload["event"] as? [String:Any], ack["type"] as? String == "ack",
                                  ack["reqId"] as? Int == rid else {return}
                            self.dispatchIOSBridgeJsonToWeb(payload,voiceDocument:document)
                        }
                    }
                }
                return
            }
            if command["type"] as? String == "chatFileUpload" {
                guard let document=voiceDocument, currentDocumentPasscodeProxy() != nil,
                      PasscodeCommandWhitelist.refusal(for:command)==nil,
                      let rid=command["reqId"] as? Int else {return}
                let scope=fileDocument
                DispatchQueue.global(qos:.userInitiated).async { [weak self] in
                    BeamioConetChatModule.handleFileUpload(command,document:scope) { [weak self] payload in
                        DispatchQueue.main.async {
                            guard let self, self.fileDocument === scope,
                                  let ack=payload["event"] as? [String:Any], ack["type"] as? String == "ack",
                                  ack["reqId"] as? Int == rid else {return}
                            self.dispatchIOSBridgeJsonToWeb(payload,voiceDocument:document)
                        }
                    }
                }
                return
            }
            if let refusal = PasscodeCommandWhitelist.refusal(for: command) {
                dispatchIOSBridgeJsonToWeb([
                    "action": "chatModuleEvent",
                    "event": [
                        "type": "ack",
                        "reqId": command["reqId"] ?? NSNull(),
                        "ok": false,
                        "error": refusal,
                    ],
                ])
                return
            }
            // accountCreateRegister is accepted only as the trusted page action above, never over chatModuleCommand.
            if (command["type"] as? String) == CashTreesAccountCreateBridge.registerAction {
                dispatchIOSBridgeJsonToWeb(CashTreesAccountCreateBridge.refusal(reqId: command["reqId"], error: "origin_refused"))
                return
            }
            guard NativeBridgeTrust.allowsPageCommand(command["type"] as? String ?? "") else {
                dispatchIOSBridgeJsonToWeb([
                    "action": "chatModuleEvent",
                    "event": [
                        "type": "ack",
                        "reqId": command["reqId"] ?? NSNull(),
                        "ok": false,
                        "error": "native_only",
                    ],
                ])
                return
            }
            if (command["type"] as? String) == "dismissIncomingSystemCall" || (command["type"] as? String) == "endSystemCall" {
                // v46 §52: local only. Stops the ring and the CallKit UI of an unanswered incoming call. Nothing is sent.
                let cid = (command["callId"] as? String) ?? ""
                let sid = (command["sessionId"] as? String) ?? ""
                if NativeSystemCallActionWhitelist.refusal(for: command) != nil {
                    dispatchIOSBridgeJsonToWeb(["action": "chatModuleEvent", "event": ["type": "ack", "reqId": command["reqId"] ?? NSNull(), "ok": false, "error": "bad_request"]])
                    break
                }
                // v48 §54: a malformed callId (8-128 chars of [A-Za-z0-9_-]) or an empty sessionId is bad_request and acts on nothing.
                // A well-formed request with no matching unanswered call is an idempotent no-op answered ok.
                let cidOK = cid.range(of: "^[A-Za-z0-9_-]{8,128}$", options: .regularExpression) != nil
                let valid = cidOK && !sid.isEmpty
                if valid, (command["type"] as? String) == "endSystemCall",
                   VoiceV4HostCall.shared.keepsNativeAnswerFromPage(callId: cid, sessionId: sid)
                    || VoiceV4HostCall.shared.cancelOutgoingBeforeSetup(callId: cid, sessionId: sid) {
                    // A natively answered call stays as it is (H43 B2). Our own outgoing call that has not connected: the
                    // local end stops the ring-back and the system call. Nothing is sent. Both are answered ok.
                    dispatchIOSBridgeJsonToWeb(["action": "chatModuleEvent", "event": ["type": "ack", "reqId": command["reqId"] ?? NSNull(), "ok": true]])
                    break
                }
                if valid { _ = BeamioVoipIncomingBootstrap.shared.callKit.dismissIncomingSystemCall(callId: cid, sessionId: sid, includeAnswered: (command["type"] as? String) == "endSystemCall") }
                var ack: [String: Any] = ["type": "ack", "reqId": command["reqId"] ?? NSNull(), "ok": valid]
                if !valid { ack["error"] = "bad_request" }
                dispatchIOSBridgeJsonToWeb(["action": "chatModuleEvent", "event": ack])
                break
            }
            // UI lock from the page: only `locked: true` acts. It leaves the native session and
            // the generation alone; the lock is the SDK's uiLock, never lockAll.
            if (command["type"] as? String) == "uiLockState" {
                // v42 §46: only `locked: true` is valid; anything else is answered bad_request. Every case gets an ack.
                let isLock = (command["locked"] as? Bool) == true
                if isLock { BeamioPasscodeSession.shared.uiLock() }
                var ack: [String: Any] = ["type": "ack", "reqId": command["reqId"] ?? NSNull(), "ok": isLock]
                if !isLock { ack["error"] = "bad_request" }
                dispatchIOSBridgeJsonToWeb(["action": "chatModuleEvent", "event": ack])
                break
            }
            // Lock ends a ringing call only when the page sent destroy for this account.
            switch command["type"] as? String {
            case "destroy": BeamioLockEndsRinging.arm(eoa: BeamioNativeAccountPointer.get())
            case "clearIdentity", "init": BeamioLockEndsRinging.clear()
            default: break
            }
            // Caller cancel / hang-up is acted on natively (module observer), before the page sees it.
            BeamioNativeChatHooks.install()
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                // Emit may be chatModuleEvent or chatModuleSignRequest (full bridge payload).
                BeamioConetChatModule.handleCommand(command) { payload in
                    DispatchQueue.main.async {
                        self?.dispatchIOSBridgeJsonToWeb(payload)
                    }
                }
            }
        case "chatModuleSignResponse":
            // Legacy page signing is disabled; signing now completes inside BeamioConetChatModule.
            break
        case "bindPushIdentity":
            let eoa = body["eoa"] as? String
            let pgpKeyId = body["pgpKeyId"] as? String
            let bindRequestId = (body["requestId"] as? String) ?? ""
            DispatchQueue.main.async { [weak self] in
                // PWA already attached `cashtreesios` before calling bind — treat
                // as ready so queued/cached voip reaches registerPushDevice.
                self?.webContentReadyForPush = true
                CashTreesPushRegistration.bindIdentity(eoa: eoa, pgpKeyId: pgpKeyId)
                if let eoa, let sourceVoiceDocument {
                    self?.bindVoiceV4Page(eoa: eoa.lowercased(), document: sourceVoiceDocument)
                }
                self?.flushPendingPushTokenPayloads()
                self?.injectNativePushSnapshotToWeb()
                self?.requestWebPushRegisterFlush()
                // Sync reply with current hex so PWA can HTTP-register immediately
                // (CustomEvent alone was missed when listener/bind raced).
                var reply: [String: Any] = [
                    "action": "bindPushIdentity",
                    "ok": true,
                ]
                if !bindRequestId.isEmpty { reply["requestId"] = bindRequestId }
                if let voip = CashTreesPushRegistration.lastVoipDeviceTokenHex,
                   !voip.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                {
                    reply["ios_voip"] = voip.lowercased()
                }
                if let alert = CashTreesPushRegistration.lastDeviceTokenHex,
                   !alert.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                {
                    reply["ios"] = alert.lowercased()
                }
                self?.dispatchIOSBridgeJsonToWeb(reply)
                for delay in [1.5, 4.0, 10.0] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                        guard let self, self.webContentReadyForPush else { return }
                        CashTreesPushRegistration.flushCachedTokensToWeb()
                        self.injectNativePushSnapshotToWeb()
                        self.requestWebPushRegisterFlush()
                    }
                }
            }
        case "registerPushDeviceHttp":
            // PWA-signed body → native URLSession (a WKWebView custom-scheme fetch to the
            // API host often fails; CallKit wake needs the DB write). Target: beamio.ca only.
            let pushRegRequestId = (body["requestId"] as? String) ?? ""
            let pushRegUrl = (body["url"] as? String) ?? ""
            let pushRegBody = (body["body"] as? String) ?? ""
            DispatchQueue.main.async { [weak self] in
                self?.postRegisterPushDeviceHttp(
                    urlString: pushRegUrl,
                    bodyJson: pushRegBody,
                    requestId: pushRegRequestId
                )
            }
        default:
            break
        }
    }

    /// POST already-signed `registerPushDevice` JSON via `BeamioPushRegistrationHTTP` (push allowlist, redirect guard).
    private func postRegisterPushDeviceHttp(urlString: String, bodyJson: String, requestId: String) {
        let rid = requestId.trimmingCharacters(in: .whitespacesAndNewlines)
        func reply(ok: Bool, status: Int = 0, error: String? = nil) {
            var payload: [String: Any] = [
                "action": "registerPushDeviceHttp",
                "requestId": rid,
                "ok": ok,
            ]
            if status > 0 { payload["status"] = status }
            if let error, !error.isEmpty { payload["error"] = error }
            dispatchIOSBridgeJsonToWeb(payload)
        }
        // Outbound target: exact push allowlist only, never the inbound BeamioHostRules. Dedicated session
        // follows redirects only on the same allowed host.
        BeamioPushRegistrationHTTP.post(urlString: urlString, bodyJson: bodyJson) { outcome in
            DispatchQueue.main.async {
                if let error = outcome.error {
                    reply(ok: false, error: error)
                    return
                }
                CashTreesAppLog.appLog(
                    "registerPushDeviceHttp status=\(outcome.status) ok=\(outcome.ok) rid=\(rid.prefix(12))"
                )
                reply(ok: outcome.ok, status: outcome.status)
            }
        }
    }

    private func dispatchEmbeddedPwaUpdateAvailable(from note: Notification) {
        guard let userInfo = note.userInfo,
              let currentVer = userInfo["currentVer"] as? String,
              let pendingVer = userInfo["pendingVer"] as? String
        else { return }
        dispatchIOSBridgeJsonToWeb([
            "action": "embeddedPwaUpdateAvailable",
            "currentVer": currentVer,
            "pendingVer": pendingVer,
        ])
        if let webView {
            syncEmbeddedPwaVersionGlobals(in: webView, pendingVer: pendingVer)
        }
    }

    private func syncEmbeddedPwaVersionGlobals(in webView: WKWebView, pendingVer: String? = nil) {
        let host = CashTreesLocalPWAHost.shared
        let active = host.activeVersion()
        let pending = pendingVer ?? host.pendingUpdateVersion() ?? ""
        let js = """
        window.__CT_EMBEDDED_PWA_VER__='\(active.replacingOccurrences(of: "'", with: "\\'"))';
        window.__CT_EMBEDDED_PWA_PENDING_VER__='\(pending.replacingOccurrences(of: "'", with: "\\'"))';
        """
        webView.evaluateJavaScript(js, completionHandler: nil)
    }


    /// Full-screen in-app WebView (bottom → top via `coverVertical`). Top Back closes; title = domain.
    /// On dismiss, PWA receives `cashtreesios` `{ action: "inAppBrowserClosed", requestId, url }`.
    private func presentInAppBrowserFromBridge(_ raw: String?, requestId: String?) {
        guard let url = CashTreesInAppBrowserController.sanitizedHTTPURL(from: raw) else { return }
        guard let presenter = topViewController() else { return }
        if presenter is CashTreesInAppBrowserController { return }
        if presenter.presentedViewController is CashTreesInAppBrowserController { return }
        let rid = (requestId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let browser = CashTreesInAppBrowserController(url: url)
        browser.onClosed = { [weak self] in
            self?.dispatchIOSBridgeJsonToWeb([
                "action": "inAppBrowserClosed",
                "ok": true,
                "requestId": rid,
                "url": url.absoluteString,
                "reason": "dismissed",
            ])
        }
        presenter.present(browser, animated: true)
    }

    /// PWA `queryInstalledApps({ requestId, queries })`. Empty / unparseable queries → MetaMask / Coinbase Wallet.
    private func queryInstalledAppsFromBridge(action: String, requestId: String?, queriesRaw: Any?) {
        let queries = parseInstalledAppQueries(queriesRaw)
        let ids: [String]
        if queries.isEmpty {
            ids = legacyInstalledWalletIds()
        } else {
            ids = queries.compactMap { query in
                let installed = query.schemes.contains { scheme in
                    guard let url = URL(string: "\(scheme)://") else { return false }
                    return UIApplication.shared.canOpenURL(url)
                }
                return installed ? query.id : nil
            }
        }
        var payload: [String: Any] = [
            "action": action,
            "ok": true,
            "ids": ids,
        ]
        let rid = requestId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !rid.isEmpty {
            payload["requestId"] = rid
        }
        dispatchIOSBridgeJsonToWeb(payload)
    }

    private struct NativeInstalledAppQuery {
        let id: String
        let schemes: [String]
    }

    private func parseInstalledAppQueries(_ raw: Any?) -> [NativeInstalledAppQuery] {
        guard let list = raw as? [Any] else { return [] }
        var out: [NativeInstalledAppQuery] = []
        for item in list {
            guard let dict = item as? [String: Any] else { continue }
            let id = (dict["id"] as? String ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            guard !id.isEmpty else { continue }
            let schemes = stringList(from: dict["schemes"])
                .map { normalizeQueryScheme($0) }
                .filter { !$0.isEmpty }
            out.append(NativeInstalledAppQuery(id: id, schemes: schemes))
        }
        return out
    }

    private func stringList(from raw: Any?) -> [String] {
        if let arr = raw as? [String] { return arr }
        if let arr = raw as? [Any] { return arr.compactMap { $0 as? String } }
        return []
    }

    private func normalizeQueryScheme(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if s.hasSuffix("://") {
            s = String(s.dropLast(3))
        } else if s.hasSuffix(":") {
            s = String(s.dropLast())
        }
        return s
    }

    private func legacyInstalledWalletIds() -> [String] {
        var ids: [String] = []
        if let metamask = URL(string: "metamask://"), UIApplication.shared.canOpenURL(metamask) {
            ids.append("metamask")
        }
        let coinbaseInstalled =
            (URL(string: "cbwallet://").map { UIApplication.shared.canOpenURL($0) } ?? false)
            || (URL(string: "coinbase://").map { UIApplication.shared.canOpenURL($0) } ?? false)
        if coinbaseInstalled {
            ids.append("base")
        }
        return ids
    }

    private func presentGeneralQRScanner(requestId: String?, filter: GeneralQRScanFilter, bridgeAction: String) {
        let rid = requestId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard let presenter = topViewController() else {
            dispatchQRBridgeResult(
                bridgeAction: bridgeAction,
                ok: false,
                text: nil,
                error: "no_presenter",
                requestId: rid
            )
            return
        }
        let scanner = GeneralQRScannerViewController()
        scanner.filter = filter
        scanner.modalPresentationStyle = .fullScreen
        scanner.onSuccess = { [weak self] text in
            // Native scanner is fully dismissed before this runs; hand control back to the PWA.
            self?.dispatchQRBridgeResult(
                bridgeAction: bridgeAction,
                ok: true,
                text: bridgeAction == "scanQr" ? text : nil,
                error: nil,
                requestId: rid
            )
        }
        scanner.onFailure = { [weak self] failure in
            let error: String
            switch failure {
            case .cancelled:
                error = "cancelled"
            case .cameraUnavailable:
                error = "camera_unavailable"
            case .cameraPermissionDenied:
                error = "camera_permission_denied"
            case .qrNotFound:
                error = "qr_not_found"
            case .unsupportedFile:
                error = "unsupported_file"
            }
            self?.dispatchQRBridgeResult(
                bridgeAction: bridgeAction,
                ok: false,
                text: nil,
                error: error,
                requestId: rid
            )
        }
        presenter.present(scanner, animated: true)
    }

    private func presentCameraCapture(requestId: String) {
        pendingCameraCaptureRequestId = requestId
        guard UIImagePickerController.isSourceTypeAvailable(.camera),
              let presenter = topViewController()
        else {
            pendingCameraCaptureRequestId = ""
            dispatchIOSBridgeJsonToWeb([
                "action": "cameraCapture",
                "ok": false,
                "requestId": requestId,
                "error": "camera_unavailable",
            ])
            return
        }
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.mediaTypes = ["public.movie"]
        picker.videoQuality = .typeHigh
        picker.videoMaximumDuration = 120
        picker.delegate = self
        picker.modalPresentationStyle = .fullScreen
        presenter.present(picker, animated: true)
    }

    private func presentPhotoPicker(requestId: String) {
        guard let presenter = topViewController() else {
            dispatchIOSBridgeJsonToWeb([
                "action": "photoPicker",
                "ok": false,
                "requestId": requestId,
                "error": "no_presenter",
            ])
            return
        }
        pendingPhotoPickerRequestId = requestId
        var configuration = PHPickerConfiguration(photoLibrary: .shared())
        configuration.filter = .any(of: [.images, .videos])
        configuration.selectionLimit = 0
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = self
        presenter.present(picker, animated: true)
    }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        let requestId = pendingPhotoPickerRequestId
        pendingPhotoPickerRequestId = ""
        picker.dismiss(animated: true) { [weak self] in
            guard let self else { return }
            guard !results.isEmpty else {
                self.dispatchIOSBridgeJsonToWeb([
                    "action": "photoPicker",
                    "ok": false,
                    "requestId": requestId,
                    "error": "cancelled",
                ])
                return
            }
            // Never wait synchronously here. `didFinishPicking` is called on the
            // main thread, and blocking it with a semaphore prevents the file
            // provider and WKWebView from completing the hand-off. This was
            // especially visible when returning from iCloud with a large video.
            var sentAnyFile = false

            func reportReadFailure() {
                self.dispatchIOSBridgeJsonToWeb([
                    "action": "photoPicker",
                    "ok": false,
                    "requestId": requestId,
                    "error": PhotoPickerBridgeError.readFailed,
                ])
            }

            // A transfer that had started and then broke. Reported only when the page can still receive it.
            func reportTransferFailure() {
                self.dispatchIOSBridgeJsonToWeb([
                    "action": "photoPicker",
                    "ok": false,
                    "requestId": requestId,
                    "error": PhotoPickerBridgeError.transferFailed,
                ])
            }

            func sendResult(at index: Int) {
                guard index < results.count else {
                    if !sentAnyFile {
                        reportReadFailure()
                    }
                    return
                }

                let provider = results[index].itemProvider
                guard let typeIdentifier = PhotoPickerMediaSelection.typeIdentifier(among: provider.registeredTypeIdentifiers) else {
                    sendResult(at: index + 1)
                    return
                }

                provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { url, _ in
                    guard let url, let data = try? Data(contentsOf: url), !data.isEmpty else {
                        DispatchQueue.main.async {
                            sendResult(at: index + 1)
                        }
                        return
                    }

                    let mimeType = UTType(typeIdentifier)?.preferredMIMEType ?? "application/octet-stream"
                    let filename = url.lastPathComponent.isEmpty
                        ? "photo-\(UUID().uuidString)"
                        : url.lastPathComponent
                    sentAnyFile = true
                    let startPayload: [String: Any] = [
                        "action": "photoPickerStart",
                        "ok": true,
                        "requestId": requestId,
                        "mimeType": mimeType,
                        "filename": filename,
                    ]
                    // 48 KiB is divisible by three, so each independently
                    // encoded slice can be concatenated into the original
                    // Base64 stream. Keeping the encoded slices short avoids
                    // building a second full-size copy of a large video.
                    let dataChunkSize = 48 * 1024
                    let fileIndex = index
                    func sendChunk(at offset: Int, chunkIndex: Int) {
                        guard offset < data.count else {
                            self.dispatchIOSBridgeJsonToWeb([
                                "action": "photoPickerEnd",
                                "ok": true,
                                "requestId": requestId,
                            ], onUndelivered: { reportTransferFailure() }) {
                                sendResult(at: fileIndex + 1)
                            }
                            return
                        }
                        let length = min(dataChunkSize, data.count - offset)
                        let encodedChunk = data.subdata(in: offset..<(offset + length)).base64EncodedString()
                        self.dispatchIOSBridgeJsonToWeb([
                            "action": "photoPickerChunk",
                            "requestId": requestId,
                            "index": chunkIndex,
                            "data": encodedChunk,
                        ], onUndelivered: { reportTransferFailure() }) {
                            sendChunk(at: offset + length, chunkIndex: chunkIndex + 1)
                        }
                    }
                    self.dispatchIOSBridgeJsonToWeb(startPayload, onUndelivered: { reportTransferFailure() }) {
                        sendChunk(at: 0, chunkIndex: 0)
                    }
                }
            }

            sendResult(at: 0)
        }
    }

    func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
        let requestId = pendingCameraCaptureRequestId
        pendingCameraCaptureRequestId = ""
        picker.dismiss(animated: true) { [weak self] in
            self?.dispatchIOSBridgeJsonToWeb([
                "action": "cameraCapture",
                "ok": false,
                "requestId": requestId,
                "error": "cancelled",
            ])
        }
    }

    func imagePickerController(
        _ picker: UIImagePickerController,
        didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any],
    ) {
        let requestId = pendingCameraCaptureRequestId
        pendingCameraCaptureRequestId = ""
        let movieURL = info[.mediaURL] as? URL
        let data = movieURL.flatMap { try? Data(contentsOf: $0) }
        picker.dismiss(animated: true) { [weak self] in
            guard let self else { return }
            guard let data else {
                self.dispatchIOSBridgeJsonToWeb([
                    "action": "cameraCapture",
                    "ok": false,
                    "requestId": requestId,
                    "error": "video_read_failed",
                ])
                if let movieURL {
                    try? FileManager.default.removeItem(at: movieURL)
                }
                return
            }
            // Do not inject the entire video as one JavaScript string. A short
            // recording can exceed WKWebView's evaluateJavaScript payload
            // limit, which used to make the PWA receive no usable result and
            // show a generic camera error. Transfer the base64 body in small
            // ASCII-only chunks instead.
            var payloads: [[String: Any]] = [[
                "action": "cameraCaptureStart",
                "ok": true,
                "requestId": requestId,
                "mimeType": "video/mp4",
            ]]
            let encoded = data.base64EncodedString()
            let chunkSize = 64 * 1024
            var index = 0
            while index < encoded.count {
                let start = encoded.index(encoded.startIndex, offsetBy: index)
                let end = encoded.index(start, offsetBy: min(chunkSize, encoded.count - index))
                payloads.append([
                    "action": "cameraCaptureChunk",
                    "requestId": requestId,
                    "index": index / chunkSize,
                    "data": String(encoded[start..<end]),
                ])
                index += encoded.distance(from: start, to: end)
            }
            payloads.append([
                "action": "cameraCaptureEnd",
                "ok": true,
                "requestId": requestId,
            ])
            self.dispatchIOSBridgeJsonSequenceToWeb(payloads)
            if let movieURL {
                try? FileManager.default.removeItem(at: movieURL)
            }
        }
    }

    private func saveFile(dataUrl: String?, filename: String?, mimeType: String?, requestId: String?) {
        let rid = requestId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let raw = dataUrl?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let comma = raw.firstIndex(of: ",")
        let encoded = comma.map { String(raw[raw.index(after: $0)...]) } ?? raw
        guard !encoded.isEmpty,
              let data = Data(base64Encoded: encoded, options: [.ignoreUnknownCharacters])
        else {
            dispatchIOSBridgeJsonToWeb(["action": "saveFile", "ok": false, "requestId": rid, "error": "invalid_file_data"])
            return
        }
        let safeName = (filename ?? "download")
            .components(separatedBy: CharacterSet(charactersIn: "/\\:"))
            .last?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = (safeName?.isEmpty == false ? safeName! : "download")
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent(finalName)
        do {
            try data.write(to: fileURL, options: [.atomic])
        } catch {
            dispatchIOSBridgeJsonToWeb(["action": "saveFile", "ok": false, "requestId": rid, "error": "file_write_failed"])
            return
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard let presenter = self.topViewController() else {
                self.dispatchIOSBridgeJsonToWeb(["action": "saveFile", "ok": false, "requestId": rid, "error": "no_presenter"])
                return
            }
            let activity = UIActivityViewController(activityItems: [fileURL], applicationActivities: nil)
            if let popover = activity.popoverPresentationController {
                popover.sourceView = self.webView ?? presenter.view
                popover.sourceRect = CGRect(
                    x: (self.webView?.bounds.midX ?? presenter.view.bounds.midX),
                    y: (self.webView?.bounds.midY ?? presenter.view.bounds.midY),
                    width: 1,
                    height: 1
                )
            }
            activity.completionWithItemsHandler = { _, completed, _, _ in
                try? FileManager.default.removeItem(at: fileURL)
                self.dispatchIOSBridgeJsonToWeb([
                    "action": "saveFile",
                    "ok": completed,
                    "requestId": rid,
                ])
            }
            presenter.present(activity, animated: true)
        }
    }

    private func saveRecoveryQrToPhotos(dataUrl: String?, filename: String?, requestId: String?) {
        let rid = requestId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard let raw = dataUrl?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            dispatchPhotoSaveResult(ok: false, error: "missing_data_url", requestId: rid)
            return
        }
        guard let image = imageFromPngDataUrl(raw) else {
            dispatchPhotoSaveResult(ok: false, error: "invalid_image_data", requestId: rid)
            return
        }

        let performSave = { [weak self] in
            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.creationRequestForAsset(from: image)
            }, completionHandler: { success, error in
                self?.dispatchPhotoSaveResult(
                    ok: success,
                    error: success ? nil : (error?.localizedDescription ?? "photo_save_failed"),
                    requestId: rid
                )
            })
        }

        if #available(iOS 14, *) {
            let status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
            switch status {
            case .authorized, .limited:
                performSave()
            case .notDetermined:
                PHPhotoLibrary.requestAuthorization(for: .addOnly) { newStatus in
                    if newStatus == .authorized || newStatus == .limited {
                        performSave()
                    } else {
                        self.dispatchPhotoSaveResult(ok: false, error: "photo_permission_denied", requestId: rid)
                    }
                }
            default:
                dispatchPhotoSaveResult(ok: false, error: "photo_permission_denied", requestId: rid)
            }
        } else {
            let status = PHPhotoLibrary.authorizationStatus()
            switch status {
            case .authorized:
                performSave()
            case .notDetermined:
                PHPhotoLibrary.requestAuthorization { newStatus in
                    if newStatus == .authorized {
                        performSave()
                    } else {
                        self.dispatchPhotoSaveResult(ok: false, error: "photo_permission_denied", requestId: rid)
                    }
                }
            default:
                dispatchPhotoSaveResult(ok: false, error: "photo_permission_denied", requestId: rid)
            }
        }
    }

    private func imageFromPngDataUrl(_ raw: String) -> UIImage? {
        let base64: String
        if let comma = raw.firstIndex(of: ",") {
            base64 = String(raw[raw.index(after: comma)...])
        } else {
            base64 = raw
        }
        guard let data = Data(base64Encoded: base64, options: [.ignoreUnknownCharacters]) else {
            return nil
        }
        return UIImage(data: data)
    }

    private func dispatchPhotoSaveResult(ok: Bool, error: String?, requestId: String) {
        var dict: [String: Any] = [
            "action": "saveRecoveryQrToPhotos",
            "ok": ok,
            "requestId": requestId,
        ]
        if let error = error, !error.isEmpty {
            dict["error"] = error
        }
        dispatchIOSBridgeJsonToWeb(dict)
    }

    private func dispatchQRBridgeResult(
        bridgeAction: String,
        ok: Bool,
        text: String?,
        error: String?,
        requestId: String
    ) {
        var dict: [String: Any] = [
            "action": bridgeAction,
            "ok": ok,
            "requestId": requestId,
        ]
        if let text = text, !text.isEmpty {
            dict["text"] = text
        }
        if let error = error, !error.isEmpty {
            dict["error"] = error
        }
        dispatchIOSBridgeJsonToWeb(dict)
    }

    private func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes
            .flatMap { $0.windows }
            .first { $0.isKeyWindow }
        var top = window?.rootViewController
        while true {
            if let presented = top?.presentedViewController {
                top = presented
            } else if let nav = top as? UINavigationController {
                top = nav.visibleViewController
            } else if let tab = top as? UITabBarController {
                top = tab.selectedViewController
            } else {
                return top
            }
        }
    }

    /// One message on window.BeamioShellRecord: judged per message (main frame, fixed origin, trusted bundle), routed to the SDK handler
    /// of its command, and answered on the page's onmessage. The body is never logged.
    private func handleShellRecordWindowMessage(_ message: WKScriptMessage) {
        // Only values are read here; the trust check (a walk of the active tree) and the routing run off the main thread.
        let frame = message.frameInfo
        let source = CashTreesShellRecordWindow.Source(
            isMainFrame: frame.isMainFrame,
            scheme: frame.securityOrigin.protocol,
            host: frame.securityOrigin.host,
            port: frame.securityOrigin.port,
            documentURL: frame.request.url
        )
        let document = CashTreesShellRecordWindow.Document(
            treeSHA256: committedMainDocumentTreeSHA256,
            url: committedMainDocumentURL
        )
        let ticket = shellRecordReplies.hold(frame)
        let gate = pwaWalletSyncGate
        CashTreesShellRecordWindow.dispatch(
            text: message.body as? String,
            source: source,
            document: document,
            syncGate: { command, trusted, reply in
                gate.handle(command: command, trustedOrigin: trusted, reply: reply)
            },
            emit: { [weak self] trust, reply in
                // §25.52Y.44 item 7: the reply goes back to the frame that sent the message (never to the main frame for a child frame's message).
                DispatchQueue.main.async {
                    guard let self, let webView = self.webView, let frame = self.shellRecordReplies.take(ticket) else { return }
                    CashTreesShellRecordWindow.deliver(reply, trust: trust, to: frame, in: webView)
                }
            }
        )
    }

    /// The proxy of the committed main document now, or nil when the trust gate fails for it (remote, changed, not loaded).
    private func currentDocumentPasscodeProxy() -> PasscodeReplyProxy? {
        guard let url = committedMainDocumentURL else { return nil }
        let scheme = url.scheme ?? ""
        let host = url.host ?? ""
        let port = url.port ?? 0
        let trusted = NativeBridgeTrust.currentBundleIsTrusted(
            isMainFrame: true,
            scheme: scheme,
            host: host,
            port: port,
            documentTreeSHA256: committedMainDocumentTreeSHA256,
            frameDocumentURL: url,
            committedDocumentURL: url
        )
        return PasscodeEventOutlet.proxy(
            trusted: trusted,
            scheme: scheme,
            host: host,
            port: port,
            documentURL: url.absoluteString,
            documentTreeSHA256: committedMainDocumentTreeSHA256
        )
    }

    private func bindVoiceV4Page(eoa: String, document: VoiceV4Document) {
        guard voiceV4Page == document.generation, currentDocumentPasscodeProxy() != nil, let webView else { return }
        webView.evaluateJavaScript(Self.voiceV4DocumentMatches(document.id)) { [weak self] result, error in
            guard let self, error == nil, result as? Bool == true,
                  self.voiceV4Page == document.generation, self.currentDocumentPasscodeProxy() != nil else { return }
            self.boundVoiceV4DocumentId = document.id
            VoiceV4HostCall.shared.pageReady(eoa: eoa) { [weak self] event, next in
                self?.dispatchIOSBridgeJsonToWeb(event, voiceDocument: document, completion: next)
            }
        }
    }

    private static func voiceV4DocumentMatches(_ id: String) -> String {
        "window.document?.__CT_IOS_VOICE_V4_DOCUMENT__==='\(jsQuote(id))'"
    }

    static func bridgeReplyScript(_ payload: String, voiceDocumentId: String? = nil) -> String {
        // A navigation can replace the main frame after Swift sends the IPC.
        // The check inside WebKit prevents dispatch into that replacement.
        let documentCheck = voiceDocumentId.map { "if(!(\(voiceV4DocumentMatches($0))))return false;" } ?? ""
        return """
        (function(){try{\(documentCheck)var d=\(payload);\
        window.dispatchEvent(new CustomEvent('cashtreesios',{detail:d}));\
        if(d&&d.ok&&d.action==='scanQr'){try{window.focus&&window.focus();}catch(_){}}\
        return true;}catch(e){return false;}})();
        """
    }

    private func dispatchIOSBridgeJsonToWeb(_ dict: [String: Any],
                                            voiceDocument: VoiceV4Document? = nil,
                                            onUndelivered: (() -> Void)? = nil,
                                            completion: (() -> Void)? = nil) {
        // Early PushKit before WebView / before PWA listener: queue push tokens.
        if let action = dict["action"] as? String, action == "pushDeviceToken" {
            if webView == nil || !webContentReadyForPush {
                pendingPushTokenPayloads.append(dict)
                // Keep only the latest token per platform (ios vs ios_voip).
                var latestByPlatform: [String: [String: Any]] = [:]
                for item in pendingPushTokenPayloads {
                    let platform = (item["platform"] as? String)?.lowercased() ?? "ios"
                    latestByPlatform[platform] = item
                }
                pendingPushTokenPayloads = Array(latestByPlatform.values)
                NSLog(
                    "[CashTreesPush] queued pushDeviceToken platform=%@ (webReady=%@ webView=%@)",
                    (dict["platform"] as? String) ?? "?",
                    webContentReadyForPush ? "1" : "0",
                    webView == nil ? "nil" : "ok"
                )
                completion?()
                return
            }
        }
        if PasscodeEventOutlet.isPasscodeEvent(dict) {
            let decision = PasscodeEventOutlet.decide(recorded: passcodeReplyProxy.current(), current: currentDocumentPasscodeProxy())
            guard decision == .deliver else {
                NSLog("[CashTreesIOS] passcode event not delivered decision=%@ %@", decision.rawValue, PasscodeEventOutlet.logFields(dict))
                completion?()
                return
            }
        }
        guard let webView = webView else { onUndelivered?(); return }
        guard JSONSerialization.isValidJSONObject(dict),
              let data = try? JSONSerialization.data(withJSONObject: dict, options: []),
              let payload = String(data: data, encoding: .utf8)
        else { onUndelivered?(); return }
        let js = Self.bridgeReplyScript(payload, voiceDocumentId: voiceDocument?.id)
        DispatchQueue.main.async { [weak self] in
            if let voiceDocument {
                guard let self, self.webView === webView, self.voiceV4Page == voiceDocument.generation,
                      self.boundVoiceV4DocumentId == voiceDocument.id,
                      self.currentDocumentPasscodeProxy() != nil else { return }
            }
            webView.evaluateJavaScript(js) { [weak self] result, error in
                if let voiceDocument {
                    guard self?.voiceV4Page == voiceDocument.generation, error == nil, result as? Bool == true else { return }
                } else if let onUndelivered, error != nil {
                    // The script call failed, so the page did not take this payload. Report it only while that page is live.
                    if PhotoPickerBridgeDelivery.reportsTransferFailure(callbackFailed: true, pageIsLive: self?.webView === webView) {
                        onUndelivered()
                    }
                    return
                }
                completion?()
            }
        }
    }

    private func dispatchIOSBridgeJsonSequenceToWeb(
        _ payloads: [[String: Any]],
        completion: (() -> Void)? = nil
    ) {
        guard !payloads.isEmpty else {
            completion?()
            return
        }
        var index = 0
        func sendNext() {
            guard index < payloads.count else {
                completion?()
                return
            }
            let payload = payloads[index]
            index += 1
            self.dispatchIOSBridgeJsonToWeb(payload) {
                sendNext()
            }
        }
        sendNext()
    }

    /// Core NFC：系统会强制展示扫描界面（含 `alertMessage`），无公开 API 可隐藏；仅可改提示文案。
    private func armNfcPhysicalCardRead() {
        guard NFCNDEFReaderSession.readingAvailable else {
            dispatchNfcJsonToWeb(["ok": false, "error": "no_hardware"])
            return
        }
        bindSessionActive = true
        let configuration = NFCTagReaderSession.Configuration(pollingOption: [.iso14443])
        let session = NFCTagReaderSession(configuration: configuration, delegate: self, queue: nil)
        session.alertMessage = "Hold your NFC card near the top of your iPhone."
        nfcSession = session
        session.begin()
    }

    private func disarmNfcReader(notifyWeb: Bool, error: String?) {
        bindSessionActive = false
        nfcSession?.invalidate()
        nfcSession = nil
        if notifyWeb, let error = error {
            dispatchNfcJsonToWeb(["ok": false, "error": error])
        }
    }

    private func dispatchNfcJsonToWeb(_ dict: [String: Any]) {
        guard let webView = webView else { return }
        guard JSONSerialization.isValidJSONObject(dict),
              let data = try? JSONSerialization.data(withJSONObject: dict, options: []),
              let payload = String(data: data, encoding: .utf8)
        else { return }
        let js = """
        (function(){try{var d=\(payload);\
        window.dispatchEvent(new CustomEvent('cashtreesnfc',{detail:d}));\
        }catch(e){}})();
        """
        DispatchQueue.main.async {
            webView.evaluateJavaScript(js, completionHandler: nil)
        }
    }

    // MARK: NFCTagReaderSessionDelegate

    func tagReaderSessionDidBecomeActive(_ session: NFCTagReaderSession) {}

    func tagReaderSession(_ session: NFCTagReaderSession, didInvalidateWithError error: Error) {
        let wasActive = bindSessionActive
        bindSessionActive = false
        nfcSession = nil
        if let nfcErr = error as? NFCReaderError, nfcErr.code == .readerSessionInvalidationErrorUserCanceled {
            if wasActive { dispatchNfcJsonToWeb(["ok": false, "error": "cancelled"]) }
            return
        }
        if wasActive {
            dispatchNfcJsonToWeb(["ok": false, "error": error.localizedDescription])
        }
    }

    func tagReaderSession(_ session: NFCTagReaderSession, didDetect tags: [NFCTag]) {
        guard bindSessionActive, let first = tags.first else { return }
        session.connect(to: first) { [weak self] error in
            guard let self = self else { return }
            if let error = error {
                self.bindSessionActive = false
                self.dispatchNfcJsonToWeb(["ok": false, "error": error.localizedDescription])
                session.invalidate()
                return
            }

            let tagUidHex: String
            let mifare: NFCMiFareTag
            switch first {
            case .miFare(let m):
                mifare = m
                tagUidHex = m.identifier.map { String(format: "%02X", $0) }.joined()
            default:
                self.bindSessionActive = false
                self.dispatchNfcJsonToWeb(["ok": false, "error": "unsupported_tag"])
                session.invalidate()
                return
            }

            mifare.readNDEF { [weak self] message, _ in
                guard let self = self else { return }
                self.bindSessionActive = false
                if tagUidHex.isEmpty {
                    self.dispatchNfcJsonToWeb(["ok": false, "error": "empty_tag_uid"])
                    session.invalidate()
                    return
                }
                let uriString = firstNdefUriString(from: message)
                let sun = uriString.flatMap { parseSunParamsFromNdefUrl($0) }
                let queryUid = sun?.uid ?? tagUidHex
                var payload: [String: Any] = [
                    "ok": true,
                    "tagUidHex": tagUidHex,
                    "queryUid": queryUid,
                ]
                if let u = uriString { payload["ndefUri"] = u }
                if let s = sun {
                    payload["sun"] = [
                        "uid": s.uid,
                        "e": s.e,
                        "c": s.c,
                        "m": s.m,
                    ]
                }
                self.dispatchNfcJsonToWeb(payload)
                session.invalidate()
            }
        }
    }
}

// MARK: - SwiftUI WebView

struct CashTreesWebView: UIViewRepresentable {
    @ObservedObject var loadState: CashTreesWebLoadState
    @ObservedObject var deepLinkStore: CashTreesDeepLinkStore
    @ObservedObject var localPWAHost: CashTreesLocalPWAHost

    func makeCoordinator() -> CashTreesWebCoordinator {
        CashTreesWebCoordinator()
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        // Wallet / mnemonic / privateKeyArmor live in WKWebView IndexedDB (PouchDB "conet")
        // under origin cashtrees-local://localhost → Library/WebKit/WebsiteData.
        // MUST use the shared persistent store so install-over + Embedded OTA keep the wallet.
        // Never assign .nonPersistent() or call WKWebsiteDataStore.removeData here.
        config.websiteDataStore = .default()

        /// 必须含 `viewport-fit=cover`，WKWebView 才会把刘海区安全区暴露给 CSS `env(safe-area-inset-*)`（与 Safari/PWA 一致）。
        /// 若整段覆盖远程 viewport，会抹掉 `viewport-fit` 导致 Web 侧 safe-area 恒为 0、首屏贴顶。
        let viewportJS = """
        (function() {
          var m = document.querySelector('meta[name="viewport"]');
          var fit = 'viewport-fit=cover';
          if (!m) {
            m = document.createElement('meta');
            m.name = 'viewport';
            (document.head || document.documentElement).appendChild(m);
            m.setAttribute('content', 'width=device-width, initial-scale=1, minimum-scale=1, maximum-scale=1, user-scalable=no, ' + fit);
          } else {
            var c = (m.getAttribute('content') || '').trim();
            if (c.indexOf('viewport-fit') === -1) {
              m.setAttribute('content', c ? (c + ', ' + fit) : fit);
            }
          }
          var s = document.createElement('style');
          // Keep the page itself horizontally clipped, but do not block
          // horizontal gestures on nested overflow-x-auto rails.
          s.textContent = 'html,body{overflow-x:hidden!important;max-width:100%;touch-action:pan-x pan-y!important;}';
          (document.head || document.documentElement).appendChild(s);
        })();
        """
        config.userContentController.addUserScript(
            WKUserScript(source: viewportJS, injectionTime: .atDocumentEnd, forMainFrameOnly: true)
        )

        config.setURLSchemeHandler(localPWAHost.schemeHandler, forURLScheme: CashTreesPWAScheme.scheme)

        let coord = context.coordinator
        coord.loadState = loadState
        // Register handlers BEFORE user scripts so documentStart bridge can see
        // messageHandlers.CashTreesIOS (otherwise CashTreesIOS never installs).
        config.userContentController.add(coord, name: cashTreesIOSWKHandlerName)
        // window.BeamioShellRecord (spec r3oq (a)): its own handler; the object is defined by the script below on the fixed origin only.
        config.userContentController.add(coord, name: CashTreesShellRecordWindow.handlerName)

        let status = queryIosNfcStatusString()
        let bridge = CashTreesWebCoordinator.bridgeInjectionScript(
            nfcStatus: status,
            embeddedVer: localPWAHost.activeVersion(),
            pendingVer: localPWAHost.pendingUpdateVersion() ?? ""
        )
        config.userContentController.addUserScript(
            WKUserScript(source: bridge, injectionTime: .atDocumentStart, forMainFrameOnly: true)
        )
        config.userContentController.addUserScript(
            WKUserScript(source: CashTreesShellRecordWindow.injectionScript(), injectionTime: .atDocumentStart, forMainFrameOnly: true)
        )
        let renderReady = CashTreesWebCoordinator.renderReadyInjectionScript()
        config.userContentController.addUserScript(
            WKUserScript(source: renderReady, injectionTime: .atDocumentStart, forMainFrameOnly: true)
        )

        let webView = CashTreesWKWebView(frame: .zero, configuration: config)
        coord.webView = webView
        coord.passcodeReplyProxy.reset()
        webView.navigationDelegate = coord
        webView.uiDelegate = coord
        webView.isOpaque = true
        webView.backgroundColor = cashTreesWebSurfaceColor
        let sv = webView.scrollView
        // 与 `viewport-fit=cover` + 页内 `env(safe-area-inset-*)` 配合：避免 UIScrollView 再自动加一套 safe area inset（叠双层或挤顶）。
        sv.backgroundColor = cashTreesWebSurfaceColor
        sv.contentInsetAdjustmentBehavior = .never
        sv.minimumZoomScale = 1.0
        sv.maximumZoomScale = 1.0
        sv.zoomScale = 1.0
        sv.bouncesZoom = false
        sv.pinchGestureRecognizer?.isEnabled = false
        sv.alwaysBounceHorizontal = false
        sv.showsHorizontalScrollIndicator = false
        sv.bounces = false

        // The pasteboard deferred link is tried once, from the app's onAppear, and
        // arrives through deepLinkNonce (it waits for a prompt-free URL check).
        let pendingRemote: URL? = {
            deepLinkStore.consumeColdOpenURLIfNeeded()
            return deepLinkStore.takePendingWebURL()
        }()
        let initialURL = pendingRemote ?? defaultLocalWebAppURL(from: localPWAHost)
        coord.lastHandledDeepLinkNonce = deepLinkStore.deepLinkNonce
        coord.loadWebAppURL(initialURL, in: webView)
        loadState.scheduleSplashFallback()
        return webView
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: CashTreesWebCoordinator) {
        uiView.navigationDelegate = nil
        uiView.uiDelegate = nil
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: cashTreesIOSWKHandlerName)
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: CashTreesShellRecordWindow.handlerName)
        coordinator.webView = nil
        coordinator.passcodeReplyProxy.reset()
        coordinator.loadState = nil
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        context.coordinator.loadState = loadState
        let nonce = deepLinkStore.deepLinkNonce
        guard nonce != context.coordinator.lastHandledDeepLinkNonce else { return }
        DispatchQueue.main.async {
            guard nonce == deepLinkStore.deepLinkNonce else { return }
            context.coordinator.lastHandledDeepLinkNonce = nonce
            guard let url = deepLinkStore.takePendingWebURL() else { return }
            context.coordinator.loadWebAppURL(url, in: uiView, bypassDedup: true)
        }
    }
}

// MARK: - Splash（WebView 首屏加载前；与系统 LaunchScreen 保持同一视觉）

private struct CashTreesSplashOverlay: View {
    let animateOut: Bool
    let onAnimationCompleted: () -> Void

    /// Match the POS launch handoff background so the splash sits on the same
    /// deep navy surface during the full-screen phase and dismissal.
    private let splashBackground = cashTreesWebSurfaceSwiftUIColor
    private let burstTargetScale: CGFloat = 2.55
    private let burstDuration: Double = 0.52

    private enum Phase {
        case fullScreen
        case dismissing
    }

    @State private var phase: Phase = .fullScreen
    @State private var logoScale: CGFloat = 1.0
    @State private var overlayOpacity: CGFloat = 1.0
    @State private var animationCycle = 0

    var body: some View {
        Group {
            switch phase {
            case .fullScreen:
                splashBody
                    .allowsHitTesting(true)
            case .dismissing:
                splashBody
                    .opacity(overlayOpacity)
                    .allowsHitTesting(true)
            }
        }
        .ignoresSafeArea()
        // Back in the view after a call screen with the handoff already asked
        // for: onChange never fires for that, so start the fade-out here.
        .onAppear {
            if animateOut { startLogoBurst() }
        }
        .onChange(of: animateOut) { _, newValue in
            guard newValue else { return }
            startLogoBurst()
        }
    }

    private var splashBody: some View {
        ZStack {
            splashBackground
                .ignoresSafeArea()
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                splashLogo
                    .scaleEffect(logoScale, anchor: .center)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Loading")
        }
    }

    private var splashLogo: some View {
        Image("SplashAppLogo")
            .resizable()
            .scaledToFit()
            .frame(width: 120, height: 120)
    }

    private func startLogoBurst() {
        guard phase == .fullScreen else { return }
        animationCycle += 1
        let cycle = animationCycle
        phase = .dismissing
        logoScale = 1.0
        overlayOpacity = 1.0
        withAnimation(.easeInOut(duration: burstDuration)) {
            logoScale = burstTargetScale
            overlayOpacity = 0.0
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + burstDuration + 0.05) {
            guard cycle == animationCycle else { return }
            onAnimationCompleted()
        }
    }
}

struct ContentView: View {
    @ObservedObject var deepLinkStore: CashTreesDeepLinkStore
    @ObservedObject private var localPWAHost = CashTreesLocalPWAHost.shared
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var webLoadState = CashTreesWebLoadState()
    @ObservedObject private var legacyGate = CashTreesLegacyStoreGate.shared
    @ObservedObject private var inCall = BeamioInCallScreenModel.shared
    @State private var webContentVisible = false

    var body: some View {
        ZStack {
            cashTreesWebSurfaceSwiftUIColor
                .ignoresSafeArea()
            // The WebView is created only after the legacy store report is written (see CashTreesLegacyStoreGate).
            if localPWAHost.isReady && legacyGate.isReady {
                CashTreesWebView(
                    loadState: webLoadState,
                    deepLinkStore: deepLinkStore,
                    localPWAHost: localPWAHost
                )
                .opacity(webContentVisible ? 1 : 0)
                .ignoresSafeArea()
            }
            // Splash below in-call: after lock Answer, splash must not cover
            // BeamioInCallScreen while the scene is still finishing handoff.
            if webLoadState.isSplashVisible && !inCall.presented {
                CashTreesSplashOverlay(
                    animateOut: webLoadState.shouldAnimateOut,
                    onAnimationCompleted: {
                        webLoadState.finishSplashHandoff()
                    }
                )
                .zIndex(5)
            }
            // The local PWA could not be prepared. Show the error and a retry control instead of an
            // endless splash. Native only; no page data is involved.
            if !localPWAHost.isReady, let error = localPWAHost.lastError {
                CashTreesStartErrorView(kind: localPWAHost.errorKind, detail: error) {
                    localPWAHost.retryStart()
                }
                .zIndex(6)
            }
            // Shell-answered InCall (see BeamioInCallScreenModel). When the app
            // is `.active`, the model tears down the staging host window so this
            // ContentView overlay is the product UI. While inactive/background,
            // `externalHostActive` may be true (staging only — cannot cover
            // SpringBoard CallKit). Live + minimized → green return pill only.
            if inCall.live && !inCall.presented {
                BeamioInCallReturnPill(model: inCall)
                    .zIndex(90)
            }
            if inCall.presented && !inCall.externalHostActive {
                BeamioInCallScreen(model: inCall)
                    .transition(BeamioInCallScreen.presentationTransition)
                    .zIndex(100)
            }
        }
        .animation(BeamioInCallScreen.presentationAnimation, value: inCall.presented)
        .onChange(of: inCall.presented) { _, presented in
            if !presented { webLoadState.callScreenDismissed() }
        }
        .onAppear {
            // Legacy store report first; the WebView is created only after it is written (the native splash shows meanwhile).
            legacyGate.start()
            localPWAHost.startIfNeeded()
            webLoadState.scheduleSplashFallback()
            if inCall.live {
                BeamioInCallScreenModel.shared.ensureSurfaceVisible(source: "contentView-onAppear")
            }
        }
        .onChange(of: webLoadState.shouldAnimateOut) { _, newValue in
            guard newValue else { return }
            DispatchQueue.main.async {
                webContentVisible = true
            }
        }
        .onChange(of: webLoadState.isSplashVisible) { _, newValue in
            DispatchQueue.main.async {
                webContentVisible = !newValue
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            let phase: String
            switch newPhase {
            case .background:
                phase = "background"
            case .inactive:
                phase = "inactive"
            case .active:
                phase = "active"
            @unknown default:
                phase = "active"
            }
            NotificationCenter.default.post(
                name: .cashTreesAppLifecycle,
                object: nil,
                userInfo: ["phase": phase]
            )
            if newPhase == .background {
                // Keep brand surface visible; server may be killed while WebView process survives.
                webContentVisible = !webLoadState.isSplashVisible
                return
            }
            guard newPhase == .active else { return }
            // Lock-screen slide-to-answer: after unlock / scene activation, force
            // BeamioInCallScreen (aligned layout) over CallKit system chrome.
            BeamioInCallScreenModel.shared.ensureSurfaceVisible(source: "scenePhase-active")
            // Keep the current pixels visible during an ordinary app switch.
            // If WKWebView was terminated, the coordinator has already restored
            // the splash before reloading and will reveal the page after render.
            guard !webLoadState.isSplashVisible || inCall.presented else { return }
            webContentVisible = true
        }
    }
}

#Preview {
    ContentView(deepLinkStore: CashTreesDeepLinkStore())
}
