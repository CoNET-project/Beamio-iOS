//
//  BeamioDeepLink.swift
//  CashTrees_iOS
//
//  Universal Links (https://beamio.app/...) + custom scheme (beamio://open?...).
//

import Combine
import Foundation
import os
import UIKit

enum BeamioDeepLink {
    private static let acceptLog = Logger(subsystem: "com.beamio.beamio", category: "DeepLink")

    /// Public unified log. `NSLog` is redacted on device and cannot prove invite delivery.
    static func accept(_ message: String) {
        acceptLog.info("\(message, privacy: .public)")
    }

    /// Cold-start `UIOpenURLAction` can arrive before SwiftUI `.onOpenURL` is attached.
    private static var coldOpenURL: URL?

    /// v57: `beamio://busy-chrome-rescue` openURL can surface the system
    /// "paste from …" sheet if we also read UIPasteboard on becomeActive.
    /// Suppress pasteboard deferred-deep-link reads until this deadline.
    private static var pasteboardDeferredDeepLinkSuppressUntil: Date?

    /// Skip pasteboard deep-link consume for `seconds` (busy chrome-rescue).
    static func suppressPasteboardDeferredDeepLink(forSeconds seconds: TimeInterval) {
        let until = Date().addingTimeInterval(max(0.5, seconds))
        if let existing = pasteboardDeferredDeepLinkSuppressUntil, existing > until {
            return
        }
        pasteboardDeferredDeepLinkSuppressUntil = until
        accept("ACCEPT pasteboard-suppress \(Int(seconds))s")
    }

    static var isPasteboardDeferredDeepLinkSuppressed: Bool {
        guard let until = pasteboardDeferredDeepLinkSuppressUntil else { return false }
        if Date() >= until {
            pasteboardDeferredDeepLinkSuppressUntil = nil
            return false
        }
        return true
    }

    static func stashColdOpenURL(_ url: URL) {
        coldOpenURL = url
        accept("ACCEPT stashed-cold-open")
    }

    static func takeColdOpenURL() -> URL? {
        defer { coldOpenURL = nil }
        return coldOpenURL
    }

    /// A cold-start URL is still waiting for the web view (peek, does not take it).
    static var hasColdOpenURL: Bool { coldOpenURL != nil }

    static let customScheme = "beamio"
    static let customOpenHost = "open"
    /// `beamio://incall` — the shell's own wake after a CallKit Answer: activate the
    /// app and show the native call screen (never loads a web page).
    static let inCallHost = "incall"
    /// v26: self-wake after busy secondary while backgrounded — activate then
    /// soft-reassert sticky CallKit A (background `reportNewIncomingCall` fails).
    static let busyChromeRescueHost = "busy-chrome-rescue"

    /// Default in-app WebView entry when custom scheme carries query-only params (remote semantics).
    static let defaultWebAppURL = URL(string: "https://beamio.ca/app/")!

    /// Embedded SilentPassUI served by `WKURLSchemeHandler` on device (`cashtrees-local://localhost/`).
    static let localWebAppBaseURL = URL(string: "\(CashTreesPWAScheme.scheme)://\(CashTreesPWAScheme.host)/")!

    /// HTTPS hosts the WebView may load from deep links (allowlist).
    static let allowedWebHosts: Set<String> = [
        "beamio.ca",
        "www.beamio.ca",
        "beamio.app",
        "www.beamio.app",
        "verra.network",
        "www.verra.network",
    ]

    /// Universal Link path prefixes handled by this consumer shell.
    /// AASA on beamio.app also lists `/app-download` (unwrapped below). POS must not claim these paths.
    static let universalLinkPathPrefixes = ["/app"]

    /// Share / install landing: unwrap `?target=https://beamio.app/app/…` to the inner PWA URL.
    ///
    /// `/app-download` must never load inside the native WKWebView — it is the homepage SPA,
    /// not SilentPassUI `/app/`, and can strand the launch splash on a loading interstitial.
    ///
    /// Personal invite landings may put `invite=0x…` on the **outer** `/app-download` URL
    /// (desktop shows Invited by) without a nested `target=`. Preserve that EOA into `/app/?invite=`.
    static func unwrapAppDownloadLandingURL(_ url: URL) -> URL? {
        let path = url.path
        guard path == "/app-download" || path.hasPrefix("/app-download/") else { return nil }
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let outerInvite = agentInviteQueryValue(from: components.queryItems)

        if let targetRaw = components.queryItems?.first(where: { $0.name == "target" })?.value {
            let decoded = targetRaw.removingPercentEncoding ?? targetRaw
            guard let targetURL = URL(string: decoded),
                  let sanitized = sanitizeHTTPSWebURL(targetURL)
            else { return nil }
            let targetPath = sanitized.path
            guard targetPath == "/app" || targetPath == "/app/" || targetPath.hasPrefix("/app/") else {
                return nil
            }
            let merged = mergeAgentInviteIfNeeded(into: sanitized, outerInvite: outerInvite)
            NSLog("[BeamioDeepLink] unwrap app-download target → %@", merged.absoluteString)
            if merged.absoluteString.localizedCaseInsensitiveContains("invite="),
               !merged.path.localizedCaseInsensitiveContains("app-download") {
                accept("ACCEPT unwrap-target")
            }
            return merged
        }

        // Invite-only landing: `/app-download?invite=0x…` (no target) → `/app/?invite=0x…`
        guard let invite = outerInvite else { return nil }
        guard let inviteOnly = webAppURLWithInvite(invite) else { return nil }
        NSLog("[BeamioDeepLink] unwrap invite-only app-download → %@", inviteOnly.absoluteString)
        accept("ACCEPT unwrap-invite-only")
        return inviteOnly
    }

    /// Build `https://beamio.ca/app/?invite=<eoa>` (`defaultWebAppURL`) for invite-only landings.
    private static func webAppURLWithInvite(_ invite: String) -> URL? {
        var merged = URLComponents(url: defaultWebAppURL, resolvingAgainstBaseURL: false)
        merged?.queryItems = [URLQueryItem(name: "invite", value: invite)]
        guard let resolved = merged?.url else { return nil }
        return sanitizeHTTPSWebURL(resolved) ?? resolved
    }

    /// If outer landing carried `invite=` and the inner `/app/` URL does not, copy it in.
    private static func mergeAgentInviteIfNeeded(into url: URL, outerInvite: String?) -> URL {
        guard let outerInvite else { return url }
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        if agentInviteQueryValue(from: components.queryItems) != nil {
            return url
        }
        var items = components.queryItems ?? []
        items.append(URLQueryItem(name: "invite", value: outerInvite))
        var next = components
        next.queryItems = items
        return next.url ?? url
    }

    /// `invite` / `Invite` query = EOA `0x` + 40 hex (personal referral).
    private static func agentInviteQueryValue(from items: [URLQueryItem]?) -> String? {
        guard let items else { return nil }
        for name in ["invite", "Invite"] {
            guard let raw = items.first(where: { $0.name == name })?.value?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                !raw.isEmpty
            else { continue }
            if raw.range(of: #"^0x[0-9a-fA-F]{40}$"#, options: .regularExpression) != nil {
                return raw
            }
        }
        return nil
    }

    /// Resolve an incoming Universal Link or `beamio://` URL to an allowed HTTPS URL for the WebView.
    static func resolveWebAppURL(from incoming: URL) -> URL? {
        guard let scheme = incoming.scheme?.lowercased() else { return nil }
        switch scheme {
        case customScheme:
            return resolveCustomSchemeURL(incoming)
        case "https":
            return resolveUniversalLinkURL(incoming)
        default:
            return nil
        }
    }

    /// Handle `beamio://incall` — the shell's own wake after a CallKit Answer: show the native call screen (never loads a web page).
    @discardableResult
    static func handleInCallIfPresent(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == customScheme else { return false }
        let host = (url.host ?? "").lowercased()
        guard host == inCallHost else { return false }
        NSLog("[BeamioDeepLink] incall action=%@", "show")
        DispatchQueue.main.async {
            let model = BeamioInCallScreenModel.shared
            model.ensureSurfaceVisible(source: "deepLink-incall")
        }
        return true
    }

    /// Handle `beamio://busy-chrome-rescue` — activate host then restore sticky CallKit A.
    @discardableResult
    static func handleBusyChromeRescueIfPresent(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == customScheme else { return false }
        let host = (url.host ?? "").lowercased()
        let pathHost: String = {
            let p = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return p.lowercased()
        }()
        guard host == busyChromeRescueHost || (host.isEmpty && pathHost == busyChromeRescueHost) else {
            return false
        }
        NSLog("[BeamioDeepLink] busy-chrome-rescue")
        let run = {
            BeamioVoipIncomingBootstrap.shared.callKit.handleBusyChromeRescue()
        }
        if Thread.isMainThread {
            run()
        } else {
            DispatchQueue.main.async(execute: run)
        }
        return true
    }

    // MARK: - Custom scheme

    /// `beamio://open?target=<urlencode(https://…)>` or `beamio://open?beamiocard=…&redeemcode=…`
    private static func resolveCustomSchemeURL(_ url: URL) -> URL? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }

        let host = (components.host ?? "").lowercased()
        let path = components.path
        let isOpenRoute =
            host == customOpenHost
            || host.isEmpty && (path.isEmpty || path == "/" || path == "/open")
        guard isOpenRoute else { return nil }

        if let targetRaw = components.queryItems?.first(where: { $0.name == "target" })?.value {
            let decoded = targetRaw.removingPercentEncoding ?? targetRaw
            guard let targetURL = URL(string: decoded) else { return nil }
            return resolveHTTPSWebTarget(targetURL)
        }

        let passthrough = (components.queryItems ?? []).filter { $0.name != "target" }
        guard !passthrough.isEmpty else { return defaultWebAppURL }

        var merged = URLComponents(url: defaultWebAppURL, resolvingAgainstBaseURL: false)
        merged?.queryItems = passthrough
        guard let resolved = merged?.url else { return defaultWebAppURL }
        return sanitizeHTTPSWebURL(resolved) ?? resolved
    }

    // MARK: - Universal Links

    private static func resolveUniversalLinkURL(_ url: URL) -> URL? {
        guard sanitizeHTTPSWebURL(url) != nil else { return nil }
        if let unwrapped = unwrapAppDownloadLandingURL(url) {
            return unwrapped
        }
        let path = url.path
        guard universalLinkPathPrefixes.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) else {
            return nil
        }
        return url
    }

    private static func resolveHTTPSWebTarget(_ url: URL) -> URL? {
        guard let sanitized = sanitizeHTTPSWebURL(url) else { return nil }
        return unwrapAppDownloadLandingURL(sanitized) ?? sanitized
    }

    private static func sanitizeHTTPSWebURL(_ url: URL) -> URL? {
        guard url.scheme?.lowercased() == "https" else { return nil }
        guard let host = url.host?.lowercased(), allowedWebHosts.contains(host) else { return nil }
        return url
    }

    /// Map an allowed remote PWA URL to the on-device embedded scheme path.
    /// `https://beamio.app/app/?x=1` → `cashtrees-local://localhost/?x=1` (bundle uses root `PUBLIC_URL=/`).
    static func mapResolvedWebAppURLToLocal(_ remote: URL, localBase: URL = localWebAppBaseURL) -> URL {
        guard let components = URLComponents(url: remote, resolvingAgainstBaseURL: false) else {
            return localBase
        }

        var path = components.path
        if path == "/app" {
            path = "/"
        } else if path.hasPrefix("/app/") {
            path = String(path.dropFirst(4))
            if path.isEmpty { path = "/" }
        }

        var local = URLComponents(url: localBase, resolvingAgainstBaseURL: false) ?? URLComponents()
        local.scheme = localBase.scheme
        local.host = localBase.host
        local.port = localBase.port
        local.path = path == "/" ? localBase.path : path
        local.queryItems = components.queryItems
        local.fragment = components.fragment
        return local.url ?? localBase
    }

    /// Pasteboard / Play-referrer style deferred install: merchant/coupon/redeem **or** personal `invite=`.
    static func resolveDeferredInstallDeepLink(from url: URL) -> URL? {
        guard let resolved = resolveWebAppURL(from: url) ?? resolveHTTPSWebTarget(url) else { return nil }
        guard urlCarriesDeferredInstallPayload(resolved) else { return nil }
        return resolved
    }

    /// True when the resolved `/app/` URL should survive post-install pasteboard restore.
    private static func urlCarriesDeferredInstallPayload(_ url: URL) -> Bool {
        if urlCarriesAgentInvite(url) { return true }
        return urlCarriesMerchantOrCouponPayload(url)
    }

    private static func urlCarriesAgentInvite(_ url: URL) -> Bool {
        guard let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else {
            return false
        }
        return agentInviteQueryValue(from: items) != nil
    }

    private static func urlCarriesMerchantOrCouponPayload(_ url: URL) -> Bool {
        guard let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else {
            return false
        }
        var map: [String: String] = [:]
        for item in items {
            guard let value = item.value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
                continue
            }
            let key = item.name.lowercased()
            if map[key] == nil {
                map[key] = value
            }
        }
        let card = map["beamiocard"] ?? ""
        guard !card.isEmpty else { return false }
        if map["redeemcode"] != nil { return true }
        let couponId = map["couponid"] ?? ""
        let claim = (map["claim"] ?? "").lowercased()
        if !couponId.isEmpty {
            return claim.isEmpty || claim == "open" || claim == "1" || claim == "true"
        }
        // Merchant link: `discover=open|1|true`, or a bare `beamiocard` with no `discover`.
        let discover = (map["discover"] ?? "").lowercased()
        return discover.isEmpty || discover == "open" || discover == "1" || discover == "true"
    }
}

/// Queues deep-link targets until the WKWebView can load them.
///
/// `pendingWebURL` is **not** `@Published`: clearing it during `UIViewRepresentable`
/// updates caused "Publishing changes from within view updates" and blocked splash handoff.
final class CashTreesDeepLinkStore: ObservableObject {
    /// Increments when a new deep link arrives; `CashTreesWebView` observes this nonce only.
    @Published private(set) var deepLinkNonce = 0
    private var pendingWebURLStorage: URL?
    private var didAttemptPasteboardDeferredDeepLink = false

    func consumeColdOpenURLIfNeeded() {
        guard let url = BeamioDeepLink.takeColdOpenURL() else { return }
        handleIncomingURL(url)
    }

    func handleIncomingURL(_ url: URL) {
        if BeamioDeepLink.handleInCallIfPresent(url) { return }
        if BeamioDeepLink.handleBusyChromeRescueIfPresent(url) { return }
        guard let resolved = BeamioDeepLink.resolveWebAppURL(from: url) else {
            NSLog("[BeamioDeepLink] handleIncomingURL unresolved %@", url.absoluteString)
            return
        }
        let local = BeamioDeepLink.mapResolvedWebAppURLToLocal(resolved)
        NSLog(
            "[BeamioDeepLink] handleIncomingURL remote=%@ local=%@",
            resolved.absoluteString,
            local.absoluteString
        )
        if local.absoluteString.localizedCaseInsensitiveContains("invite="),
           !local.path.localizedCaseInsensitiveContains("app-download") {
            BeamioDeepLink.accept("ACCEPT incoming")
        }
        pendingWebURLStorage = local
        scheduleDeepLinkArrivalPublish()
    }

    /// After App Store install: landing copied `https://beamio.app/app/?beamiocard=…` or `…?invite=0x…` to the pasteboard.
    /// Tried once per install (UserDefaults flag), never for an existing user, and the
    /// text is read only after a prompt-free check says it looks like a web URL: reading
    /// `UIPasteboard.string` shows iOS's "paste from …" prompt (it ran on every cold start).
    /// The link arrives asynchronously through `deepLinkNonce`.
    func consumeDeferredDeepLinkFromPasteboardIfNeeded() {
        guard !didAttemptPasteboardDeferredDeepLink else { return }
        let defaults = UserDefaults.standard
        let decision = BeamioPasteboardDeepLinkGate.decide(
            attemptedBefore: defaults.bool(forKey: BeamioPasteboardDeepLinkGate.attemptedKey),
            existingUser: CashTreesPushRegistration.boundEoa != nil
                || CashTreesPushRegistration.lastDeviceTokenHex != nil
                || CashTreesPushRegistration.lastVoipDeviceTokenHex != nil,
            // v57: busy-chrome-rescue openURL must not trigger paste sheet.
            suppressed: BeamioDeepLink.isPasteboardDeferredDeepLinkSuppressed,
            hasPendingLink: pendingWebURLStorage != nil || BeamioDeepLink.hasColdOpenURL
        )
        if decision.markAttempted {
            defaults.set(true, forKey: BeamioPasteboardDeepLinkGate.attemptedKey)
        }
        guard case .checkForURL = decision.step else {
            if case .skip(let why) = decision.step, why == "suppressed" {
                BeamioDeepLink.accept("ACCEPT pasteboard-skip-suppressed")
            } else {
                didAttemptPasteboardDeferredDeepLink = true
            }
            return
        }
        didAttemptPasteboardDeferredDeepLink = true
        // No prompt: only asks whether the pasteboard holds something URL-like.
        let urlKey: PartialKeyPath<UIPasteboard.DetectedValues> = \.probableWebURL
        UIPasteboard.general.detectPatterns(for: [urlKey]) { [weak self] result in
            guard case .success(let found) = result, found.contains(urlKey) else { return }
            DispatchQueue.main.async {
                self?.readDeferredDeepLinkFromPasteboard()
            }
        }
    }

    /// Main thread, after the URL check: read, keep only a beamio invite or merchant link.
    private func readDeferredDeepLinkFromPasteboard() {
        guard pendingWebURLStorage == nil else { return }
        guard let raw = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let candidate = URL(string: raw)
        else { return }
        guard let resolved = BeamioDeepLink.resolveDeferredInstallDeepLink(from: candidate) else { return }
        pendingWebURLStorage = BeamioDeepLink.mapResolvedWebAppURLToLocal(resolved)
        // Avoid re-opening the same merchant/coupon on a later start.
        if UIPasteboard.general.string == raw {
            UIPasteboard.general.string = ""
        }
        scheduleDeepLinkArrivalPublish()
    }

    /// Read and clear the queued URL. Does not touch `@Published` state.
    func takePendingWebURL() -> URL? {
        defer { pendingWebURLStorage = nil }
        return pendingWebURLStorage
    }

    /// Never publish synchronously — `onOpenURL` / Universal Links can arrive mid view update.
    private func scheduleDeepLinkArrivalPublish() {
        DispatchQueue.main.async { [weak self] in
            self?.deepLinkNonce += 1
        }
    }
}
