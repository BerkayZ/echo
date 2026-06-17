/// UI/Onboarding/CredentialsView.swift
/// Bedrock BYOK credential entry form.
///
/// Responsibilities:
///   - Explain to the user that Echo uses AWS Bedrock BYOK (no network test here;
///     the first actual Bedrock call in chat is the reachability test).
///   - Text fields for Access Key ID, Secret Access Key (secure), Region
///     (picker with common Bedrock regions, default us-east-1), optional
///     Session Token.
///   - Required "Main model inference-profile ARN / model ID" field.
///     Blocks save until non-empty. Soft shape-hint for non-ARN values.
///     On save, written to settings.json under "main_model_arn" (same key
///     ModelsViewModel reads/writes so Settings picks it up automatically).
///   - Save button: calls KeychainStore.saveBedrockCredentials then invokes
///     the onSave closure so the parent can coordinate the RPC call and
///     transition to the chat window.
///   - Basic form validation: keys non-empty, region from allowed list,
///     mainModelARN non-empty.
///     Save button disabled while invalid or while save is in progress.
///
/// Out of scope here: network test, RPC dispatch. The parent coordinates those.

import SwiftUI

// MARK: - Allowed Bedrock regions

/// Regions where Bedrock Claude models are generally available.
/// Add new regions here as AWS expands availability.
let bedrockRegions: [(code: String, label: String)] = [
    ("us-east-1",      "US East (N. Virginia)"),
    ("us-west-2",      "US West (Oregon)"),
    ("eu-west-1",      "Europe (Ireland)"),
    ("eu-central-1",   "Europe (Frankfurt)"),
    ("ap-southeast-1", "Asia Pacific (Singapore)"),
    ("ap-northeast-1", "Asia Pacific (Tokyo)"),
    ("ap-south-1",     "Asia Pacific (Mumbai)"),
]

// MARK: - CredentialsViewModel

/// Validation and save-action logic, separated for testability.
@MainActor
final class CredentialsViewModel: ObservableObject {

    // MARK: - Published form state

    @Published var accessKeyID: String = ""
    @Published var secretAccessKey: String = ""
    @Published var region: String = "us-east-1"
    @Published var sessionToken: String = ""

    // Required during onboarding so it cannot be bypassed on first run.
    // Persisted to settings.json under "main_model_arn", the same key
    // ModelsViewModel reads/writes, so Settings picks it up without migration.
    @Published var mainModelARN: String = ""

    // MARK: - UI feedback state

    @Published var isSaving: Bool = false
    @Published var saveError: String? = nil

    // MARK: - Validation

    /// True when all required fields satisfy the save preconditions.
    /// mainModelARN must be non-empty.
    var isValid: Bool {
        !accessKeyID.trimmingCharacters(in: .whitespaces).isEmpty &&
        !secretAccessKey.trimmingCharacters(in: .whitespaces).isEmpty &&
        bedrockRegions.map(\.code).contains(region) &&
        !mainModelARN.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var canSave: Bool { isValid && !isSaving }

    /// Non-nil when the ARN value is non-empty but does not start with
    /// `arn:aws:bedrock:`. Soft hint only. Custom model IDs are valid.
    var mainARNShapeWarning: String? {
        let trimmed = mainModelARN.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard !trimmed.hasPrefix("arn:aws:bedrock:") else { return nil }
        return "This doesn't look like a Bedrock ARN, but may be fine if it's a custom model ID."
    }

    // MARK: - Save action

    /// Persist credentials to Keychain, write main_model_arn to settings.json,
    /// and call onSave on success. Errors are surfaced in saveError.
    func save(store: KeychainStore, settingsURL: URL = EchoAppPaths.settingsURL, onSave: @escaping () -> Void) {
        guard canSave else { return }
        isSaving = true
        saveError = nil

        let key    = accessKeyID.trimmingCharacters(in: .whitespaces)
        let secret = secretAccessKey // not trimmed: secrets may have leading spaces
        let reg    = region
        let token  = sessionToken.trimmingCharacters(in: .whitespaces)
        let tokenOrNil = token.isEmpty ? nil : token
        let arnTrim = mainModelARN.trimmingCharacters(in: .whitespacesAndNewlines)

        Task {
            do {
                try await store.saveBedrockCredentials(
                    accessKey: key,
                    secretKey: secret,
                    region: reg,
                    sessionToken: tokenOrNil
                )
                // Persist main_model_arn to settings.json immediately after
                // credential save so AppDelegate.pushPersistedModelConfig can read
                // it when the brain connects. Mirrors ModelsViewModel.persistConfigInternal().
                self.persistMainModelARN(arnTrim, region: reg, to: settingsURL)
                isSaving = false
                onSave()
            } catch {
                isSaving = false
                saveError = error.localizedDescription
            }
        }
    }

    // MARK: - Settings.json persistence (main_model_arn)

    /// Merge-read settings.json, write main_model_arn + bedrock_region, atomic write.
    /// Mirrors the pattern used by ModelsViewModel.persistConfigInternal().
    private func persistMainModelARN(_ arn: String, region: String, to settingsURL: URL) {
        var settings: [String: Any] = [:]
        if let data = try? Data(contentsOf: settingsURL),
           let existing = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            settings = existing
        }
        settings["main_model_arn"] = arn
        // Also write the region since the user chose it here; ModelsViewModel
        // will read it on first open without the user needing to visit that pane.
        settings["bedrock_region"] = region
        guard let data = try? JSONSerialization.data(
            withJSONObject: settings, options: [.prettyPrinted, .sortedKeys]) else { return }
        do {
            try FileManager.default.createDirectory(
                at: settingsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: settingsURL, options: .atomic)
        } catch {
            // Non-fatal: onboarding still advances. The user can enter the
            // ARN again in Settings, under Models.
        }
    }
}

// MARK: - CredentialsView

struct CredentialsView: View {

    @StateObject private var viewModel = CredentialsViewModel()

    /// Injected KeychainStore actor.
    let keychainStore: KeychainStore

    /// Called by parent when credentials have been saved to Keychain.
    /// Parent is responsible for dispatching set_credentials RPC and
    /// transitioning to the chat window.
    let onSave: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: EchoTokens.Spacing.lg) {

                    // MARK: Step header
                    HStack(spacing: EchoTokens.Spacing.md) {
                        Image(systemName: "key.fill")
                            .font(.system(size: 22, weight: .medium))
                            .foregroundStyle(EchoTokens.Colors.primary)
                            .frame(width: 44, height: 44)
                            .background(
                                EchoTokens.Colors.primary.opacity(0.12),
                                in: RoundedRectangle(cornerRadius: EchoTokens.Radius.sm, style: .continuous)
                            )
                            .accessibilityHidden(true)

                        VStack(alignment: .leading, spacing: EchoTokens.Spacing.xs) {
                            Text("Connect AWS Bedrock")
                                .textStyle(.headlineMd)
                                .foregroundStyle(EchoTokens.Colors.onSurface)
                            Text("Echo uses your own AWS account to run Claude on Bedrock (BYOK). Your credentials are stored only in the macOS Keychain - never uploaded or logged.")
                                .textStyle(.bodySm)
                                .foregroundStyle(EchoTokens.Colors.onSurfaceVariant)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    // MARK: Form card
                    VStack(alignment: .leading, spacing: EchoTokens.Spacing.md) {

                        // Access Key ID
                        CredentialField(label: "Access Key ID", required: true) {
                            TextField("AKIAIOSFODNN7EXAMPLE", text: $viewModel.accessKeyID)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(.body, design: .monospaced))
                                .accessibilityLabel("Access Key ID")
                                .accessibilityHint("Your AWS IAM access key identifier")
                                .autocorrectionDisabled()
                        }

                        Divider()

                        // Secret Access Key
                        CredentialField(label: "Secret Access Key", required: true) {
                            SecureField("wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY", text: $viewModel.secretAccessKey)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(.body, design: .monospaced))
                                .accessibilityLabel("Secret Access Key")
                                .accessibilityHint("Your AWS IAM secret access key. This is stored securely in the macOS Keychain.")
                                .autocorrectionDisabled()
                        }

                        Divider()

                        // Region picker
                        CredentialField(label: "AWS Region", required: true) {
                            Picker("AWS Region", selection: $viewModel.region) {
                                ForEach(bedrockRegions, id: \.code) { region in
                                    Text("\(region.label) (\(region.code))")
                                        .tag(region.code)
                                }
                            }
                            .labelsHidden()
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityLabel("AWS Region")
                            .accessibilityHint("Select the AWS region where your Bedrock models are enabled")
                        }

                        Divider()

                        // Optional session token
                        CredentialField(label: "Session Token", required: false) {
                            SecureField("Optional - for temporary credentials (STS)", text: $viewModel.sessionToken)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(.body, design: .monospaced))
                                .accessibilityLabel("Session Token")
                                .accessibilityHint("Optional. Required only when using temporary credentials from AWS STS.")
                                .autocorrectionDisabled()
                        }

                        Divider()

                        // Main model ARN. Required before proceeding.
                        // Blocks the Save button until non-empty.
                        CredentialField(label: "Main Model ARN / Model ID", required: true) {
                            TextField(
                                "arn:aws:bedrock:…:inference-profile/…",
                                text: $viewModel.mainModelARN
                            )
                            .textFieldStyle(.roundedBorder)
                            .font(.system(.body, design: .monospaced))
                            .accessibilityLabel("Main model inference-profile ARN or model ID (required)")
                            .accessibilityHint("Required. Enter the ARN or model ID from the Bedrock console. Echo uses this to call Claude.")
                            .autocorrectionDisabled()
                        }

                        // Soft shape-hint (non-blocking).
                        if let shapeWarning = viewModel.mainARNShapeWarning {
                            HStack(alignment: .top, spacing: EchoTokens.Spacing.xs) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(.orange)
                                    .accessibilityHidden(true)
                                Text(shapeWarning)
                                    .textStyle(.bodySm)
                                    .foregroundStyle(EchoTokens.Colors.onSurfaceVariant)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .accessibilityElement(children: .combine)
                            .accessibilityLabel("Note: \(shapeWarning)")
                        }

                        // Save error banner
                        if let error = viewModel.saveError {
                            HStack(alignment: .top, spacing: EchoTokens.Spacing.sm) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundStyle(EchoTokens.Colors.systemRed)
                                    .accessibilityHidden(true)
                                Text(error)
                                    .textStyle(.bodyMd)
                                    .foregroundStyle(EchoTokens.Colors.systemRed)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(EchoTokens.Spacing.sm)
                            .background(
                                EchoTokens.Colors.systemRed.opacity(0.08),
                                in: RoundedRectangle(cornerRadius: EchoTokens.Radius.sm, style: .continuous)
                            )
                            .accessibilityElement(children: .combine)
                            .accessibilityLabel("Error: \(error)")
                        }
                    }
                    .padding(EchoTokens.Spacing.md)
                    .glassMaterial(tier: .card, cornerRadius: EchoTokens.Radius.md)

                    // MARK: Info links
                    VStack(alignment: .leading, spacing: EchoTokens.Spacing.xs) {
                        HStack(spacing: EchoTokens.Spacing.sm) {
                            Image(systemName: "info.circle")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(EchoTokens.Colors.primary)
                                .accessibilityHidden(true)
                            Link("What is AWS Bedrock?",
                                 destination: URL(string: "https://aws.amazon.com/bedrock/")!)
                                .textStyle(.bodySm)
                        }
                        HStack(spacing: EchoTokens.Spacing.sm) {
                            Image(systemName: "info.circle")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(EchoTokens.Colors.primary)
                                .accessibilityHidden(true)
                            Link("Find your inference-profile ARN in the Bedrock console",
                                 destination: URL(string: "https://console.aws.amazon.com/bedrock/home#/inference-profiles")!)
                                .textStyle(.bodySm)
                                .accessibilityHint("Opens the AWS Bedrock console inference profiles page")
                        }
                    }
                }
                .padding(.horizontal, EchoTokens.Spacing.lg)
                .padding(.vertical, EchoTokens.Spacing.lg)
            }

            // MARK: Footer
            Divider()

            HStack {
                Label("Stored in macOS Keychain only", systemImage: "lock.shield.fill")
                    .textStyle(.bodySm)
                    .foregroundStyle(EchoTokens.Colors.onSurfaceVariant)
                    .accessibilityLabel("Your credentials are stored only in the macOS Keychain")

                Spacer()

                Button {
                    viewModel.save(store: keychainStore, onSave: onSave)
                } label: {
                    if viewModel.isSaving {
                        HStack(spacing: EchoTokens.Spacing.sm) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Saving…")
                        }
                    } else {
                        Text("Save Credentials")
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(!viewModel.canSave)
                .keyboardShortcut(.defaultAction)
                .accessibilityLabel("Save Credentials")
                .accessibilityHint(viewModel.isValid
                    ? "Save your AWS Bedrock credentials and model ARN"
                    : "Fill in Access Key ID, Secret Access Key, Region, and Main Model ARN to enable this button")
            }
            .padding(.horizontal, EchoTokens.Spacing.lg)
            .padding(.vertical, EchoTokens.Spacing.md)
        }
    }
}

// MARK: - CredentialField helper

/// A label + content column respecting the glass card form layout.
private struct CredentialField<Content: View>: View {

    let label: String
    let required: Bool
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: EchoTokens.Spacing.xs) {
            HStack(spacing: 2) {
                Text(label)
                    .textStyle(.labelMd)
                    .foregroundStyle(EchoTokens.Colors.onSurfaceVariant)
                if required {
                    Text("*")
                        .textStyle(.labelMd)
                        .foregroundStyle(EchoTokens.Colors.systemRed)
                        .accessibilityHidden(true)
                }
            }
            content()
        }
    }
}
