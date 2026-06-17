/// UI/ChatWindow/MarkdownTheme.swift
/// MarkdownUI theme for Echo assistant bubbles.
///
/// Token mapping:
///   Body text:     16pt SF Pro regular (EchoTokens onSurface)
///   H1:            28pt/700
///   H2:            20pt/600
///   H3:            16pt/600
///   H4+:           20pt/600 (inherit H2 style)
///   Code fences:   13pt monospaced, glass-highlight background, 8pt corner radius
///   Inline code:   13pt monospaced, slight bg tint
///   Links:         EchoTokens.Colors.primary; only http/https/mailto opened
///   Blockquote:    3pt left-border at primary 40% opacity, italic body text
///   Tables/Lists:  MarkdownUI defaults
///
/// Link safety: EchoMarkdownLinkHandler only opens http/https/mailto URLs.
/// All other schemes are silently dropped (markdown may come from screen captures).
///
/// MarkdownUI 2.x notes:
///   Inline code uses `.code { }` (not `.inlineCode`).
///   Italic uses `FontStyle(.italic)` inside a `@TextStyleBuilder` closure.

import SwiftUI
import MarkdownUI

// MARK: - EchoMarkdownTheme

extension Theme {
    /// The Luminous-design-system theme for Echo assistant bubbles.
    static var echo: Theme {
        Theme()
            // MARK: Default body text
            .text {
                ForegroundColor(.init(EchoTokens.Colors.onSurface))
                FontSize(16)
            }
            // MARK: Inline code (`.code` is the MarkdownUI 2.x API name)
            .code {
                FontFamilyVariant(.monospaced)
                FontSize(13)
                BackgroundColor(.init(EchoTokens.Colors.glassHighlight))
            }
            // MARK: Links - primary color; scheme enforcement in environment openURL
            .link {
                ForegroundColor(.init(EchoTokens.Colors.primary))
            }
            // MARK: Strong / bold - consistent with bodyLg weight progression
            .strong {
                FontWeight(.semibold)
            }
            // MARK: Emphasis / italic
            .emphasis {
                FontStyle(.italic)
            }
            // MARK: Code fence (fenced code block)
            .codeBlock { configuration in
                ScrollView(.horizontal, showsIndicators: false) {
                    configuration.label
                        .relativeLineSpacing(.em(0.30))
                        .markdownTextStyle {
                            FontFamilyVariant(.monospaced)
                            FontSize(13)
                            ForegroundColor(.init(EchoTokens.Colors.onSurface))
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                }
                .background(
                    EchoTokens.Colors.glassHighlight,
                    in: RoundedRectangle(
                        cornerRadius: EchoTokens.Radius.default,
                        style: .continuous
                    )
                )
                .markdownMargin(top: 4, bottom: 4)
            }
            // MARK: Headings
            .heading1 { configuration in
                configuration.label
                    .relativeLineSpacing(.em(0.20))
                    .markdownTextStyle {
                        FontWeight(.bold)
                        FontSize(28)
                        ForegroundColor(.init(EchoTokens.Colors.onSurface))
                    }
                    .markdownMargin(top: 12, bottom: 4)
            }
            .heading2 { configuration in
                configuration.label
                    .relativeLineSpacing(.em(0.20))
                    .markdownTextStyle {
                        FontWeight(.semibold)
                        FontSize(20)
                        ForegroundColor(.init(EchoTokens.Colors.onSurface))
                    }
                    .markdownMargin(top: 10, bottom: 4)
            }
            .heading3 { configuration in
                configuration.label
                    .relativeLineSpacing(.em(0.15))
                    .markdownTextStyle {
                        FontWeight(.semibold)
                        FontSize(16)
                        ForegroundColor(.init(EchoTokens.Colors.onSurface))
                    }
                    .markdownMargin(top: 8, bottom: 4)
            }
            // H4/H5/H6 inherit H2 style (20pt semibold).
            .heading4 { configuration in
                configuration.label
                    .markdownTextStyle {
                        FontWeight(.semibold)
                        FontSize(20)
                        ForegroundColor(.init(EchoTokens.Colors.onSurface))
                    }
                    .markdownMargin(top: 6, bottom: 2)
            }
            .heading5 { configuration in
                configuration.label
                    .markdownTextStyle {
                        FontWeight(.semibold)
                        FontSize(20)
                        ForegroundColor(.init(EchoTokens.Colors.onSurface))
                    }
                    .markdownMargin(top: 6, bottom: 2)
            }
            .heading6 { configuration in
                configuration.label
                    .markdownTextStyle {
                        FontWeight(.semibold)
                        FontSize(20)
                        ForegroundColor(.init(EchoTokens.Colors.onSurface))
                    }
                    .markdownMargin(top: 6, bottom: 2)
            }
            // MARK: Blockquote - left border + italic body
            .blockquote { configuration in
                HStack(spacing: 0) {
                    EchoTokens.Colors.primary
                        .opacity(0.40)
                        .frame(width: 3)
                    configuration.label
                        .markdownTextStyle { FontStyle(.italic) }
                        .padding(.leading, 10)
                        .padding(.vertical, 2)
                }
                .markdownMargin(top: 4, bottom: 4)
            }
            // MARK: Horizontal rule
            .thematicBreak {
                Divider()
                    .overlay(EchoTokens.Colors.outline)
                    .markdownMargin(top: 8, bottom: 8)
            }
    }
}

// MARK: - EchoMarkdownLinkHandler

/// Routes Markdown link activations through a scheme allowlist.
/// Only http, https, and mailto URLs are opened. All other schemes are dropped.
///
/// Usage:
///   Markdown(text)
///     .environment(\.openURL, EchoMarkdownLinkHandler.openURLAction)
struct EchoMarkdownLinkHandler {

    /// The allowed URL schemes. Only these may be opened via NSWorkspace.
    static let allowedSchemes: Set<String> = ["http", "https", "mailto"]

    static let openURLAction = OpenURLAction { url in
        let scheme = url.scheme?.lowercased() ?? ""
        guard allowedSchemes.contains(scheme) else {
            // Silently drop - scheme not in allowlist.
            return .discarded
        }
        NSWorkspace.shared.open(url)
        return .handled
    }
}
