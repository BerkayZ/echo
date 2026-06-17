/// UI/ChatWindow/RecoverableErrorRow.swift
/// Inline recoverable-error row with a "Retry" button.
///
/// When a turn fails with a retriable error (timeout, brain unhealthy, Bedrock
/// unreachable, invalid request, spend-cap exceeded), the view model replaces
/// the empty assistant placeholder with a `.recoverableError` message, which
/// renders as `RecoverableErrorRow`.
///
///   [error icon]  short human-readable text   [Retry]
///
/// Retry calls `ChatViewModel.retryLastTurn()`, which replays the last user
/// message through `send()`. Non-retriable errors use `SystemMessageRow(isError: true)`.
/// All colors are via `EchoTokens.Colors`.

import SwiftUI

// MARK: - ErrorKind

/// Typed RPC error cases that map to retriable user-visible errors.
/// Matches the custom RPC error codes and the metadata.kind values
/// the brain sends via `ui.show_in_chat`.
public enum ErrorKind: Sendable, Equatable, CaseIterable {
    /// `ui.show_in_chat` metadata.kind "timeout" (code -32002)
    case timeout
    /// `ui.show_in_chat` metadata.kind "brain_unhealthy" (code -32003)
    case brainUnhealthy
    /// `ui.show_in_chat` metadata.kind "bedrock_unreachable"
    case bedrockUnreachable
    /// `ui.show_in_chat` metadata.kind "bedrock_invalid_request"
    /// Brain built a malformed request; it repairs history before the next attempt,
    /// so Retry is meaningful.
    case bedrockInvalidRequest
    /// `ui.show_in_chat` metadata.kind "spend_cap"
    case spendCapExceeded

    // MARK: Display strings

    /// Short single-line label shown to the left of the Retry button.
    public var shortDescription: String {
        switch self {
        case .timeout:              return "Request timed out"
        case .brainUnhealthy:       return "Echo is restarting"
        case .bedrockUnreachable:   return "Bedrock unreachable"
        case .bedrockInvalidRequest: return "Invalid request"
        case .spendCapExceeded:     return "Spend cap reached"
        }
    }

    /// SF Symbol name for the leading icon.
    public var iconName: String {
        switch self {
        case .timeout:              return "clock.badge.exclamationmark"
        case .brainUnhealthy:       return "heart.slash"
        case .bedrockUnreachable:   return "wifi.slash"
        case .bedrockInvalidRequest: return "exclamationmark.bubble"
        case .spendCapExceeded:     return "dollarsign.circle"
        }
    }

    /// Whether the Retry button should be shown.
    /// `spendCapExceeded` is technically retriable only after the user adjusts
    /// the cap - we still surface the button so the user sees something actionable.
    public var isRetriable: Bool {
        switch self {
        case .timeout, .brainUnhealthy, .bedrockUnreachable, .bedrockInvalidRequest, .spendCapExceeded:
            return true
        }
    }

    // MARK: RPC-code classification

    /// Classify an `RPCClientError` or `RPCError` code into an `ErrorKind`, if possible.
    /// Returns `nil` for non-retriable error codes.
    public static func classify(_ error: Error) -> ErrorKind? {
        if let rpcErr = error as? RPCClientError {
            switch rpcErr {
            case .connectionClosed: return .brainUnhealthy
            default:                return nil
            }
        }
        if let rpcErr = error as? RPCError {
            switch rpcErr.code {
            case RPCError.timeout:       return .timeout
            case RPCError.brainUnhealthy: return .brainUnhealthy
            default:                     return nil
            }
        }
        return nil
    }

    /// Classify a `metadata.kind` string from `ui.show_in_chat` into an `ErrorKind`.
    public static func classifyKindString(_ kind: String) -> ErrorKind? {
        switch kind.lowercased() {
        case "timeout":                 return .timeout
        case "brain_unhealthy":         return .brainUnhealthy
        case "bedrock_unreachable":     return .bedrockUnreachable
        case "bedrock_invalid_request": return .bedrockInvalidRequest
        case "spend_cap":               return .spendCapExceeded
        default:                        return nil
        }
    }
}

// MARK: - RecoverableErrorRow

/// Inline error row with an optional Retry button.
///
/// Used as the renderer for `ChatMessage.recoverableError`.
/// The row appears inline in the message list at the position where the
/// empty assistant placeholder was before the error arrived.
struct RecoverableErrorRow: View {

    let errorKind: ErrorKind
    let text: String
    /// When non-nil, "Retry" replays this prompt via `onRetry`.
    let retryPrompt: String?
    let onRetry: (() -> Void)?

    var body: some View {
        HStack(alignment: .center, spacing: EchoTokens.Spacing.sm) {
            // Error icon
            Image(systemName: errorKind.iconName)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(Color.orange)
                .frame(width: 20, height: 20)
                .accessibilityHidden(true)

            // Short description / detail text
            VStack(alignment: .leading, spacing: 1) {
                Text(errorKind.shortDescription)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Color.orange)
                    .lineLimit(1)
                if !text.isEmpty && text != errorKind.shortDescription {
                    Text(text)
                        .textStyle(.bodySm)
                        .foregroundStyle(EchoTokens.Colors.onSurfaceVariant)
                        .lineLimit(2)
                }
            }

            Spacer(minLength: 4)

            // Retry button (compact primary style)
            if errorKind.isRetriable, let retry = onRetry, retryPrompt != nil {
                Button {
                    retry()
                } label: {
                    Text("Retry")
                        .textStyle(.labelMd)
                        .foregroundStyle(EchoTokens.Colors.onPrimary)
                        .padding(EdgeInsets(top: 4, leading: 10, bottom: 4, trailing: 10))
                        .background(
                            EchoTokens.Colors.primary,
                            in: RoundedRectangle(cornerRadius: EchoTokens.Radius.default, style: .continuous)
                        )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Retry")
                .accessibilityHint("Resend: \(retryPrompt ?? "")")
            }
        }
        .padding(EdgeInsets(top: 6, leading: 44, bottom: 6, trailing: 12))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(errorKind.shortDescription). \(text)")
    }
}

// MARK: - Preview helper (DEBUG only)

#if DEBUG
struct RecoverableErrorRow_Previews: PreviewProvider {
    static var previews: some View {
        VStack(spacing: 8) {
            RecoverableErrorRow(
                errorKind: .timeout,
                text: "The request timed out after 30 seconds.",
                retryPrompt: "List my files",
                onRetry: {}
            )
            RecoverableErrorRow(
                errorKind: .bedrockUnreachable,
                text: "Bedrock is unreachable. Check your network.",
                retryPrompt: "List my files",
                onRetry: {}
            )
            RecoverableErrorRow(
                errorKind: .bedrockInvalidRequest,
                text: "Echo built an invalid request to the model. The conversation has been repaired — retry should work.",
                retryPrompt: "List my files",
                onRetry: {}
            )
            RecoverableErrorRow(
                errorKind: .spendCapExceeded,
                text: "Monthly spend cap reached. Adjust the cap in Settings.",
                retryPrompt: nil,
                onRetry: {}
            )
            RecoverableErrorRow(
                errorKind: .brainUnhealthy,
                text: "Echo is restarting.",
                retryPrompt: "Hi",
                onRetry: {}
            )
        }
        .padding()
        .background(EchoTokens.Colors.surface)
        .previewDisplayName("RecoverableErrorRow variants")
    }
}
#endif
