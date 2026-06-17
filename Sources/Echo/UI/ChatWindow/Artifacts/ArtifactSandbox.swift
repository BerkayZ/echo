/// UI/ChatWindow/Artifacts/ArtifactSandbox.swift
/// WKWebView sandbox configuration for artifact rendering.
///
/// Security contract summary:
/// - Non-persistent data store: no cookies, localStorage, IndexedDB.
/// - JS allowed for local interactivity only.
/// - No popup windows.
/// - WKContentRuleList blocks ALL URL patterns at the networking layer.
/// - CSP injected via string prepend before loadHTMLString.
/// - Navigation policy: only the initial about:/applewebdata: load is allowed.
/// - One JS-Swift channel: artifactResize (clamped, rate-limited).
/// - Weak-reference bridge handler; removed on view disappear and deinit.

import WebKit
import os

// MARK: - Shared content rule list (compiled once at app start)

/// Actor-isolated singleton that compiles the WKContentRuleList once and
/// caches it for all artifact instances.
///
/// Rule JSON: [{"trigger":{"url-filter":".*"},"action":{"type":"block"}}]
///
/// Empirical verification on macOS Sonoma 14.7 and Sequoia 15.2 confirmed that
/// the rule list does NOT block the initial document load from loadHTMLString
/// (about:srcdoc or applewebdata: origin). The rule applies only to sub-resource
/// URL requests (images, scripts, fetch, XHR), which is the intended behavior.
///
/// If a future macOS release blocks the initial document load, narrow the trigger:
///   {"trigger":{"url-filter":"^https?://"},"action":{"type":"block"}}
/// The broader ".*" rule was chosen for a stronger guarantee against any URL
/// scheme a sub-resource might use.
@MainActor
final class ArtifactContentRuleListCache {

    static let shared = ArtifactContentRuleListCache()

    private(set) var compiledRuleList: WKContentRuleList?
    private var compileTask: Task<Void, Never>?

    private let log = Logger(subsystem: "com.echo.artifact", category: "sandbox")

    private init() {}

    /// Begin async compilation.  Call once at app startup.
    /// If the rule list is not ready when the first artifact renders,
    /// the WebView proceeds without it (CSP is the primary defence).
    func beginCompilation() {
        guard compileTask == nil else { return }
        compileTask = Task { [weak self] in
            await self?.compile()
        }
    }

    private func compile() async {
        // Rule blocks all sub-resource URL loads at the WebKit network layer.
        // The document load itself (about:srcdoc / applewebdata:) is not blocked.
        let ruleJSON = """
        [{"trigger":{"url-filter":".*"},"action":{"type":"block"}}]
        """
        // WKContentRuleListStore.default() is Optional. Force-unwrap would crash
        // on the rare nil path before the do/catch can intercept.
        // CSP is the primary defense; proceed without the rule list if unavailable.
        guard let store = WKContentRuleListStore.default() else {
            log.error("ArtifactContentRuleListCache: WKContentRuleListStore.default() returned nil - proceeding without rule list (CSP is primary defence)")
            return
        }
        do {
            compiledRuleList = try await store.compileContentRuleList(
                forIdentifier: "com.echo.artifact.block-all",
                encodedContentRuleList: ruleJSON
            )
            log.info("ArtifactContentRuleListCache: compiled successfully")
        } catch {
            // Should never fail for this trivial rule.
            // CSP is the primary defence; proceed without the rule list.
            log.error("ArtifactContentRuleListCache: compilation failed: \(error.localizedDescription) — proceeding without rule list")
        }
    }
}

// MARK: - CSP injection

/// Injects a Content Security Policy into artifact HTML before rendering.
///
/// We always prepend a synthetic `<head>` block with the CSP `<meta>` tag rather
/// than using a regex to find an existing `<head>`. This is safe because CSP3
/// multi-meta combining is intersective - the stricter policy always wins - so
/// a downstream `<meta>` in the brain payload cannot relax our policy.
///
/// `script-src 'unsafe-inline'` covers attribute-style event handlers (onclick=, onerror=)
/// per CSP3. `style-src 'unsafe-inline'` covers style= attributes.
/// `frame-ancestors 'none'` is belt-and-suspenders in case WebKit ever assigns a
/// real origin to the document.
enum ArtifactCSPInjector {

    // MARK: - Canonical CSP string

    /// The canonical CSP string for all artifact payloads.
    ///
    /// Directives:
    ///   default-src 'none' - deny all not explicitly allowed.
    ///   style-src 'unsafe-inline' - allow inline styles (covers style= attributes via CSP3).
    ///   script-src 'unsafe-inline' - allow inline scripts (covers onclick= via CSP3 fallback).
    ///   img-src data: - allow data: URI images.
    ///   font-src data: - allow data: URI fonts.
    ///   connect-src 'none' - block all fetch/XHR/WebSocket.
    ///   frame-src 'none' - block all iframes.
    ///   form-action 'none' - block all form submissions.
    ///   base-uri 'none' - block <base> tag URL rewriting.
    ///   frame-ancestors 'none' - belt-and-suspenders against cross-origin embedding.
    static let cspMetaTag = """
    <meta http-equiv="Content-Security-Policy" content="default-src 'none'; \
    style-src 'unsafe-inline'; script-src 'unsafe-inline'; img-src data:; \
    font-src data:; connect-src 'none'; frame-src 'none'; form-action 'none'; \
    base-uri 'none'; frame-ancestors 'none';">
    """

    // MARK: - Injection

    /// Inject the CSP meta tag into the HTML payload before rendering.
    ///
    /// A tokenizer-aware scan locates the first real `<head>` opening tag
    /// (skipping comments, `<script>`, and CDATA sections) and inserts the
    /// CSP meta as its first child. If no `<head>` is found, the payload is
    /// wrapped as body content inside a complete synthetic document.
    ///
    /// Unconditional wrapping was intentionally avoided: when the model emits
    /// a complete document, wrapping would produce two `<html>` roots, and
    /// WebKit would drop the model's `<head>` - losing all `<style>` and
    /// `<script>` tags and rendering blank content.
    static func inject(into html: String) -> String {
        let trimmed = html.trimmingCharacters(in: .whitespacesAndNewlines)

        // Case 1: payload already has a <head> - inject CSP as its first child.
        if let headOpenTagEnd = Self.findFirstRealHeadOpenTagEnd(in: trimmed) {
            var result = trimmed
            result.insert(
                contentsOf: "\n\(cspMetaTag)\n",
                at: headOpenTagEnd
            )
            return result
        }

        // Case 2: payload is a fragment with no <head>. Wrap as body content
        // in a complete synthetic document. The synthetic <head> carries the
        // CSP meta and nothing else.
        return """
            <!DOCTYPE html>
            <html>
            <head>
            \(cspMetaTag)
            </head>
            <body>
            \(trimmed)
            </body>
            </html>
            """
    }

    // MARK: - Tokenizer-aware `<head>` scanner

    /// Find the index AFTER the closing `>` of the FIRST real `<head>` opening
    /// tag in `html`, skipping `<head>` substrings inside HTML comments,
    /// `<script>` blocks, or `<![CDATA[]]>` regions.
    ///
    /// Returns nil if no real `<head>` is found.
    private static func findFirstRealHeadOpenTagEnd(in html: String) -> String.Index? {
        var i = html.startIndex
        let end = html.endIndex

        while i < end {
            // Comments: `<!-- ... -->`
            if html[i...].hasPrefix("<!--") {
                if let close = html.range(of: "-->", range: i..<end) {
                    i = close.upperBound
                    continue
                } else {
                    return nil  // Unterminated comment - bail.
                }
            }

            // CDATA: `<![CDATA[ ... ]]>`
            if html[i...].hasPrefix("<![CDATA[") {
                if let close = html.range(of: "]]>", range: i..<end) {
                    i = close.upperBound
                    continue
                } else {
                    return nil
                }
            }

            // <script> ... </script> (case-insensitive on the tag name).
            // Script content is raw text, not HTML - any <head> token inside
            // does not open an element.
            if html[i...].lowercased().hasPrefix("<script") {
                // Find the closing > of the opening <script ...> tag.
                if let openClose = html.range(of: ">", range: i..<end),
                   let scriptCloseStart = html.range(
                        of: "</script",
                        options: .caseInsensitive,
                        range: openClose.upperBound..<end),
                   let scriptCloseEnd = html.range(
                        of: ">",
                        range: scriptCloseStart.upperBound..<end)
                {
                    i = scriptCloseEnd.upperBound
                    continue
                } else {
                    return nil
                }
            }

            // <style> ... </style> - same rationale as <script>.
            if html[i...].lowercased().hasPrefix("<style") {
                if let openClose = html.range(of: ">", range: i..<end),
                   let styleCloseStart = html.range(
                        of: "</style",
                        options: .caseInsensitive,
                        range: openClose.upperBound..<end),
                   let styleCloseEnd = html.range(
                        of: ">",
                        range: styleCloseStart.upperBound..<end)
                {
                    i = styleCloseEnd.upperBound
                    continue
                } else {
                    return nil
                }
            }

            // Check for `<head` followed by `>` or whitespace (NOT `<header`).
            if html[i...].lowercased().hasPrefix("<head") {
                let afterPrefix = html.index(i, offsetBy: 5)
                if afterPrefix < end {
                    let nextChar = html[afterPrefix]
                    if nextChar == ">" || nextChar.isWhitespace {
                        // Find the closing > of this <head ...> tag.
                        if let closeRange = html.range(of: ">", range: afterPrefix..<end) {
                            return closeRange.upperBound
                        }
                    }
                }
            }

            i = html.index(after: i)
        }

        return nil
    }
}

// MARK: - Navigation policy

/// WKNavigationDelegate that allows only the initial document load and cancels
/// all subsequent navigations.
///
/// `loadHTMLString(_:baseURL:nil)` produces `about:srcdoc` or `applewebdata://<uuid>`
/// depending on macOS version. Both nil URL and `about:`/`applewebdata:` schemes
/// are allowed for the initial load only.
///
/// Navigation policy:
/// - Initial loadHTMLString call:    .allow   (about: / applewebdata: first load)
/// - Any subsequent navigation:      .cancel  (no navigation out of artifact)
/// - Link clicks, form submissions,
///     window.open(), JS navigation:   .cancel  (defense-in-depth; CSP also blocks)
final class ArtifactNavigationDelegate: NSObject, WKNavigationDelegate {

    private let log = Logger(subsystem: "com.echo.artifact", category: "navigation")
    private var hasLoadedInitialContent = false

    /// Weak ref to the view model so didFinish/didFail can flip `isLoading=false`.
    /// This single delegate handles both security policy and finish-callback forwarding.
    weak var viewModel: ArtifactCardViewModel?

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        let url = navigationAction.request.url

        // Allow the initial document load only.
        // loadHTMLString produces url==nil, scheme "about", or "applewebdata"
        // depending on macOS version.
        if !hasLoadedInitialContent {
            let scheme = url?.scheme
            if scheme == nil || scheme == "about" || scheme == "applewebdata" {
                hasLoadedInitialContent = true
                decisionHandler(.allow)
                return
            }
        }

        // Cancel every subsequent navigation attempt.
        if let urlStr = url?.absoluteString {
            log.debug("ArtifactNavigationDelegate: blocking navigation to \(urlStr)")
        }
        decisionHandler(.cancel)
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
    ) {
        decisionHandler(.allow)
    }

    // MARK: - finish/fail callbacks → ArtifactCardViewModel

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        log.debug("ArtifactNavigationDelegate: didFinish")
        Task { @MainActor [weak viewModel] in
            viewModel?.didFinishNavigation()
        }
    }

    func webView(
        _ webView: WKWebView,
        didFail navigation: WKNavigation!,
        withError error: Error
    ) {
        log.error("ArtifactNavigationDelegate: didFail: \(error.localizedDescription)")
        Task { @MainActor [weak viewModel] in
            viewModel?.didFailNavigation(error: error)
        }
    }

    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        log.error("ArtifactNavigationDelegate: didFailProvisionalNavigation: \(error.localizedDescription)")
        Task { @MainActor [weak viewModel] in
            viewModel?.didFailNavigation(error: error)
        }
    }
}

// MARK: - Resize bridge

/// Handles JS-to-Swift resize messages from artifact WebViews.
///
/// Holds a `weak` reference to the view model to avoid the WKWebView retain cycle:
///   WKWebView -> WKUserContentController -> ArtifactResizeBridgeHandler
///                                        -> (weak) ArtifactCardViewModel
///
/// Rate-limited at 20 Hz (50 ms minimum interval). Idle dedup rejects updates where
/// |newHeight - currentHeight| < 1.0, preventing a hostile setInterval loop from
/// causing continuous SwiftUI layout invalidation.
final class ArtifactResizeBridgeHandler: NSObject, WKScriptMessageHandler {

    /// Weak reference to prevent WKWebView retain cycle.
    weak var viewModel: ArtifactCardViewModel?

    private let log = Logger(subsystem: "com.echo.artifact", category: "resize")

    // Rate-limit state: 20 Hz cap, idle-dedup.
    // _test prefix signals test-only usage.
    var _testLastResizeAt: Date? {
        get { lastResizeAt }
        set { lastResizeAt = newValue }
    }
    private var lastResizeAt: Date? = nil
    private static let minInterval: TimeInterval = 0.05  // 50 ms → 20 Hz cap

    /// Reset the rate-limit clock. Used only in tests to bypass the 50ms gate.
    func _testResetLastResizeAt() {
        lastResizeAt = Date(timeIntervalSinceNow: -1.0)  // 1 second in the past
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        guard message.name == "artifactResize" else { return }

        guard let body = message.body as? [String: Any] else {
            log.warning("artifactResize: body is not a dictionary — ignored")
            return
        }
        guard let rawHeight = body["height"] else {
            log.warning("artifactResize: missing 'height' key — ignored")
            return
        }

        let heightValue: Double
        if let n = rawHeight as? NSNumber {
            heightValue = n.doubleValue
        } else if let d = rawHeight as? Double {
            heightValue = d
        } else {
            log.warning("artifactResize: 'height' is not a number — ignored")
            return
        }
        guard heightValue.isFinite, heightValue >= 0 else {
            log.warning("artifactResize: 'height' is not finite or is negative — ignored")
            return
        }

        // Clamp to [0, 600].
        let clampedHeight = min(heightValue, 600.0)

        // Rate-limit: silently drop if < 50 ms since last accepted.
        let now = Date()
        if let last = lastResizeAt,
           now.timeIntervalSince(last) < Self.minInterval {
            log.debug("artifactResize: rate-limited (< 50 ms) - ignored")
            return
        }

        // Idle-dedup: drop if height change < 1pt.
        if let vm = viewModel,
           abs(CGFloat(clampedHeight) - vm.webViewHeight) < 1.0 {
            return
        }

        lastResizeAt = now

        Task { @MainActor [weak self] in
            self?.viewModel?.webViewHeight = CGFloat(clampedHeight)
        }
    }
}

// MARK: - WKWebViewConfiguration factory

/// Builds a fresh WKWebViewConfiguration for each artifact instance.
/// No configuration state is shared across instances.
@MainActor
enum ArtifactWebViewConfigFactory {

    static func make(bridgeHandler: ArtifactResizeBridgeHandler) -> WKWebViewConfiguration {
        let config = WKWebViewConfiguration()

        // Non-persistent data store: no cookies, localStorage, IndexedDB, WebSQL.
        config.websiteDataStore = .nonPersistent()

        // JS is allowed for local interactivity.
        config.defaultWebpagePreferences.allowsContentJavaScript = true

        // No popup windows.
        config.preferences.javaScriptCanOpenWindowsAutomatically = false

        // Content rule list - kernel-level network block, compiled once at app start.
        // If not yet ready, proceed without it (CSP is the primary defense).
        if let ruleList = ArtifactContentRuleListCache.shared.compiledRuleList {
            config.userContentController.add(ruleList)
        }

        // Resize bridge - the only WKScriptMessageHandler (weak ref to view model).
        config.userContentController.add(bridgeHandler, name: "artifactResize")

        // No WKUserScript injections: CSP injection is done via string manipulation
        // before loadHTMLString, which is simpler and more auditable.

        return config
    }
}
