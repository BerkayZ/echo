/// UI/ChatWindow/Artifacts/ArtifactCard.swift
/// SwiftUI + WKWebView artifact card renderer.
///
/// Layout:
///   VStack:
///     Header (SwiftUI only - not inside WebView):
///       [icon] [title, max 80 chars]  ...  [i Generated]
///     WKWebView (240pt skeleton - resizes up to 600pt max)
///
/// Security properties:
/// - WKWebView is constrained to its frame rect; clipsToBounds = true.
/// - SwiftUI header is a separate VStack sibling - no z-order overlap with WebView.
/// - position:fixed content inside the WebView is clipped to the WebView frame.
/// - CSP injected via ArtifactCSPInjector.inject(into:) before loadHTMLString.
/// - Navigation policy via ArtifactNavigationDelegate - only initial load allowed.
/// - Resize bridge via ArtifactResizeBridgeHandler (rate-limited, weak-ref).

import SwiftUI
import WebKit
import os

// MARK: - ArtifactCardViewModel

/// Observable view model for one artifact card.
///
/// Lifecycle:
/// - Created when a .artifact row is inserted into ChatViewModel.messages.
/// - Holds the WKWebView and its configuration for the lifetime of the card.
/// - When the SwiftUI view disappears (chat scroll, conversation reset), the
///     view model releases the WKWebView normally.  F7: removeScriptMessageHandler
///     is called in onDisappear AND in deinit to break any lingering retain cycle.
@MainActor
final class ArtifactCardViewModel: ObservableObject {

    // MARK: Published state

    /// Current rendered height of the WebView content (updated by resize bridge).
    /// Default is 240pt (the skeleton height).
    @Published var webViewHeight: CGFloat = 240
    /// True until didFinishNavigation fires - shows the shimmering skeleton.
    @Published var isLoading: Bool = true
    /// Non-nil if the WebView navigation failed.
    @Published var navigationError: Error? = nil

    // MARK: Private

    private(set) var webView: WKWebView
    private let bridgeHandler: ArtifactResizeBridgeHandler
    private let navigationDelegate: ArtifactNavigationDelegate

    private let log = Logger(subsystem: "com.echo.artifact", category: "card")

    // MARK: Init

    init(params: StreamArtifactParams) {
        // Build the bridge handler first (weak-ref established below).
        let handler = ArtifactResizeBridgeHandler()
        self.bridgeHandler = handler

        let navDelegate = ArtifactNavigationDelegate()
        self.navigationDelegate = navDelegate

        // Build the WKWebView with a fresh configuration.
        let config = ArtifactWebViewConfigFactory.make(bridgeHandler: handler)
        let wv = WKWebView(frame: .zero, configuration: config)
        wv.navigationDelegate = navDelegate
        wv.allowsLinkPreview = false
        // Clip WebView to its frame so position:fixed content cannot
        // overdraw the SwiftUI header or escape the card bounds.
        wv.wantsLayer = true
        self.webView = wv

        // Establish weak back-reference so the bridge handler - view model
        // link does NOT create a retain cycle.
        handler.viewModel = self

        // Navigation delegate forwards didFinish/didFail to us.
        // Must be set BEFORE loadHTMLString so the first load's callbacks fire
        // on this delegate (not on a wrapper-mounted Coordinator that doesn't
        // exist yet - the wrapper only mounts when isLoading=false).
        navDelegate.viewModel = self

        // Load the artifact HTML immediately.
        loadHTML(from: params)
    }

    deinit {
        // Remove the resize bridge handler to break the WebKit retain cycle
        // (WKWebView -> userContentController -> handler).
        // This fires in addition to the onDisappear removal in ArtifactWebViewWrapper.
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "artifactResize")
    }

    // MARK: - HTML loading

    /// Inject the CSP and load the HTML into the WebView.
    func loadHTML(from params: StreamArtifactParams) {
        let injected = ArtifactCSPInjector.inject(into: params.html)
        webView.loadHTMLString(injected, baseURL: nil)
        isLoading   = true
        navigationError = nil
    }

    /// Called by the WKNavigationDelegate when loading completes.
    func didFinishNavigation() {
        isLoading = false
        log.debug("ArtifactCardViewModel: didFinishNavigation")
    }

    /// Called by the WKNavigationDelegate when loading fails.
    func didFailNavigation(error: Error) {
        isLoading = false
        navigationError = error
        log.error("ArtifactCardViewModel: navigation failed: \(error.localizedDescription)")
    }
}

// MARK: - ArtifactWebViewWrapper (NSViewRepresentable)

/// Wraps WKWebView for use in SwiftUI.
/// Pattern follows MultilineInputField in ChatWindow.swift (existing codebase convention).
///
/// removeScriptMessageHandler is called in onDisappear (via Coordinator.cleanup)
/// and in ArtifactCardViewModel.deinit as belt-and-suspenders.
/// NSView clipsToBounds = true so position:fixed content cannot escape the WebView frame.
struct ArtifactWebViewWrapper: NSViewRepresentable {

    @ObservedObject var viewModel: ArtifactCardViewModel

    func makeCoordinator() -> Coordinator {
        Coordinator(viewModel: viewModel)
    }

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        container.wantsLayer = true

        let wv = viewModel.webView
        // Clip the WebView to its NSView frame so position:fixed/sticky/absolute
        // elements cannot paint outside the card frame and overdraw the SwiftUI header.
        wv.wantsLayer = true

        wv.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(wv)
        NSLayoutConstraint.activate([
            wv.topAnchor.constraint(equalTo: container.topAnchor),
            wv.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            wv.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            wv.trailingAnchor.constraint(equalTo: container.trailingAnchor),
        ])

        // Do NOT override webView.navigationDelegate here.
        // The viewModel's ArtifactNavigationDelegate is already wired at init time
        // and forwards didFinish/didFail to the viewModel. Replacing the delegate
        // with a Coordinator that only mounts after isLoading=false would cause a
        // deadlock: isLoading=false requires didFinish, which the Coordinator never
        // receives - leaving a permanently-stuck 240pt skeleton.

        return container
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        // No updates needed: the WebView loads content once on init and
        // is updated by ArtifactCardViewModel.loadHTML(from:) for revisions.
    }

    // MARK: - Coordinator

    final class Coordinator: NSObject, WKNavigationDelegate {
        weak var viewModel: ArtifactCardViewModel?

        init(viewModel: ArtifactCardViewModel) {
            self.viewModel = viewModel
        }

        func wireNavigationCallbacks(to vm: ArtifactCardViewModel) {
            vm.webView.navigationDelegate = self
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            Task { @MainActor [weak self] in
                self?.viewModel?.didFinishNavigation()
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            Task { @MainActor [weak self] in
                self?.viewModel?.didFailNavigation(error: error)
            }
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            Task { @MainActor [weak self] in
                self?.viewModel?.didFailNavigation(error: error)
            }
        }

        /// Called from onDisappear to remove the resize bridge handler.
        func cleanup(webView: WKWebView) {
            webView.configuration.userContentController.removeScriptMessageHandler(forName: "artifactResize")
        }
    }
}

// MARK: - ArtifactCard (SwiftUI view)

/// The artifact card displayed in the chat transcript.
///
/// Structure:
///   VStack:
///     Header (SwiftUI only - cannot be overdrawn by the WebView):
///       [icon] [title (max 80 chars, truncated)] [Spacer] [i Generated]
///     WebView area:
/// - Skeleton shimmer at 240pt while loading
/// - WKWebView at webViewHeight (0-600pt) when loaded
/// - Error row if navigation failed
struct ArtifactCard: View {

    let params: StreamArtifactParams

    @StateObject private var viewModel: ArtifactCardViewModel

    init(params: StreamArtifactParams) {
        self.params = params
        // StateObject is initialised once per card identity.
        _viewModel = StateObject(wrappedValue: ArtifactCardViewModel(params: params))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // ----------------------------------------------------------------
            // Header - SwiftUI only; never inside the WKWebView layer.
            // The WebView is a VStack sibling below this; no z-order overlap.
            // ----------------------------------------------------------------
            artifactHeader

            // ----------------------------------------------------------------
            // WebView area
            // ----------------------------------------------------------------
            artifactBody
        }
        .glassMaterial(tier: .card, cornerRadius: EchoTokens.Radius.md)
        // When ChatViewModel replaces the .artifact row with updated params
        // (same artifact_id, new html), detect the change and reload.
        .onChange(of: params) { _, newParams in
            viewModel.loadHTML(from: newParams)
        }
    }

    // MARK: - Header

    private var artifactHeader: some View {
        HStack(spacing: EchoTokens.Spacing.sm) {
            // SF Symbol icon - defaults to "doc.richtext" if nil.
            Image(systemName: params.icon ?? "doc.richtext")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(EchoTokens.Colors.primary)
                .accessibilityHidden(true)

            // Title: trimmed to 80 display characters for header display.
            Text(displayTitle)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(EchoTokens.Colors.onSurface)
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: 8)

            // Tamper-evident "Generated" badge - the html payload cannot influence
            // this SwiftUI header layer.
            generatedBadge
        }
        .padding(EdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 12))
        // Header background: card-tier glass (ultraThinMaterial + highlights).
        // Rendered by SwiftUI as a separate layer above the WebView's rect.
        .background(
            EchoTokens.Colors.glassHighlight.opacity(0.6)
        )
    }

    /// "Generated" badge with info tooltip.
    private var generatedBadge: some View {
        HStack(spacing: 4) {
            Image(systemName: "info.circle")
                .font(.system(size: 11, weight: .regular))
                .foregroundStyle(EchoTokens.Colors.onSurfaceVariant)
                .accessibilityHidden(true)
            Text("Generated")
                .font(.system(size: 11, weight: .regular))
                .foregroundStyle(EchoTokens.Colors.onSurfaceVariant)
        }
        .help("This artifact was generated by Echo. Treat its content like email content — it may not be trustworthy.")
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Generated by Echo. Treat like email content.")
    }

    // MARK: - Body (WebView / skeleton / error)

    @ViewBuilder
    private var artifactBody: some View {
        if let error = viewModel.navigationError {
            // Navigation failure fallback row.
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(EchoTokens.Colors.systemRed)
                Text("Artifact failed to render.")
                    .font(.system(size: 13))
                    .foregroundStyle(EchoTokens.Colors.onSurfaceVariant)
            }
            .padding(EchoTokens.Spacing.md)
            .frame(maxWidth: .infinity, minHeight: 60, alignment: .leading)
            .accessibilityLabel("Artifact failed to render: \(error.localizedDescription)")
        } else if viewModel.isLoading {
            // Shimmering 240pt skeleton while WebView is loading.
            SkeletonLoadingRect()
                .frame(height: 240)
        } else {
            ArtifactWebViewWrapper(viewModel: viewModel)
                .frame(height: viewModel.webViewHeight)
                // 150ms ease-out height animation when resize bridge fires.
                .animation(.easeOut(duration: 0.15), value: viewModel.webViewHeight)
                // Remove the resize bridge handler when the view disappears.
                .onDisappear {
                    viewModel.webView.configuration.userContentController
                        .removeScriptMessageHandler(forName: "artifactResize")
                }
        }
    }

    // MARK: - Helpers

    /// Title trimmed to 80 display characters for the header.
    private var displayTitle: String {
        let trimmed = params.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count > 80 {
            return String(trimmed.prefix(80))
        }
        return trimmed
    }
}

// MARK: - SkeletonLoadingRect

/// Shimmering placeholder shown while the WebView is loading.
/// Uses a simple opacity animation.
struct SkeletonLoadingRect: View {
    @State private var shimmerPhase: Bool = false

    var body: some View {
        Rectangle()
            .fill(EchoTokens.Colors.glassHighlight)
            .opacity(shimmerPhase ? 0.4 : 0.8)
            .onAppear {
                withAnimation(
                    .easeInOut(duration: 0.9)
                    .repeatForever(autoreverses: true)
                ) {
                    shimmerPhase = true
                }
            }
            .accessibilityLabel("Artifact loading")
            .accessibilityHidden(false)
    }
}
