/// UI/Settings/ModelsView.swift
/// Models Settings pane.
///
/// Contents:
/// - Main model picker (Sonnet 4.6 default, Sonnet 4.5 fallback)
/// - Reflection/Summarization model picker (Haiku 4.5 default)
/// - Embeddings model (Titan Embed v2, fixed, no picker in v1)
/// - Region picker (mirrors credential region; configurable separately)
/// - "Verify availability" button per model (calls verify_model_availability RPC)
/// - On model change, calls set_model_config RPC (graceful degrade if not available)
///
/// Main model inference-profile ARN / model ID is required (non-empty).
/// It is the effective main_model_id; the picker is a role/label hint only.
/// The same requirement is enforced during onboarding in CredentialsView.
/// Validation: non-empty is a hard block. Non-`arn:aws:bedrock:` shapes get a
/// non-blocking soft warning since custom model IDs are valid.
///
/// macOS HIG: Form + grouped style, SF Symbols, system colors.
/// Accessibility: all interactive elements labelled.

import SwiftUI

// MARK: - Model catalog

struct EchoModel: Identifiable, Equatable {
    let id: String        // Bedrock model ID
    let displayName: String
    let role: String      // human-readable role label
    let isBeta: Bool      // true if the model ID requires verification at deploy
}

let availableMainModels: [EchoModel] = [
    EchoModel(
        id: "us.anthropic.claude-sonnet-4-6",
        displayName: "Claude Sonnet 4.6 (recommended)",
        role: "Main agent",
        isBeta: true  // verify availability at deploy
    ),
    EchoModel(
        id: "us.anthropic.claude-sonnet-4-5-20251101-v1:0",
        displayName: "Claude Sonnet 4.5 (fallback)",
        role: "Main agent",
        isBeta: false
    ),
]

let availableReflectionModels: [EchoModel] = [
    EchoModel(
        id: "us.anthropic.claude-haiku-4-5-20251101-v1:0",
        displayName: "Claude Haiku 4.5 (recommended)",
        role: "Reflection / summarization",
        isBeta: false
    ),
]

let embeddingsModel = EchoModel(
    id: "amazon.titan-embed-text-v2:0",
    displayName: "Amazon Titan Embeddings v2 (1536-dim)",
    role: "Embeddings",
    isBeta: false
)

// MARK: - ModelsViewModel

@MainActor
final class ModelsViewModel: ObservableObject {

    // MARK: - Published state

    @Published var selectedMainModelID: String
    @Published var selectedReflectionModelID: String
    @Published var region: String = "us-east-1"

    // The main model inference-profile ARN / model ID is REQUIRED.
    // It is the effective main_model_id; the picker is a role/label hint only.
    // The reflection ARN stays OPTIONAL.
    @Published var mainModelARN: String = ""
    @Published var reflectionModelARN: String = ""

    // MARK: - Validation (main ARN)

    /// True when the main ARN field contains a non-empty value after trimming.
    var mainARNIsValid: Bool {
        !mainModelARN.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Non-nil when the main ARN is non-empty but does not start with the
    /// expected `arn:aws:bedrock:` prefix. This is a soft warning only -
    /// custom model IDs are valid and must not be hard-rejected.
    var mainARNShapeWarning: String? {
        let trimmed = mainModelARN.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard !trimmed.hasPrefix("arn:aws:bedrock:") else { return nil }
        return "This doesn't look like a Bedrock ARN, but that may be fine if it's a custom model ID. Verify to confirm."
    }

    /// Non-nil when the main ARN field is empty - blocks apply/verify.
    var mainARNRequiredError: String? {
        mainARNIsValid ? nil : "A main-model inference-profile ARN or model ID is required."
    }

    /// Effective main model identifier. Always the (trimmed) ARN value since it
    /// is now required. Falls back to the picker only if the field is somehow
    /// empty (installs without a saved ARN).
    var effectiveMainModelID: String {
        let trimmed = mainModelARN.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? selectedMainModelID : trimmed
    }

    /// Effective reflection model identifier.
    var effectiveReflectionModelID: String {
        let trimmed = reflectionModelARN.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? selectedReflectionModelID : trimmed
    }

    // Verification states per model ID
    @Published var verificationResults: [String: VerificationState] = [:]

    // RPC feedback
    @Published var setConfigError: String? = nil
    @Published var setConfigSuccess: Bool = false

    enum VerificationState {
        case checking
        case available(String)
        case unavailable(String)
    }

    // MARK: - Dependencies

    private let rpcClient: RPCClient?
    private let settingsURL: URL

    /// Debounce timer for ARN auto-save. Without this, every keystroke would
    /// fire an `applyModelConfig` (which does a Bedrock RPC). Coalescing into
    /// a single call ~600 ms after the last edit is plenty responsive.
    private var arnDebounceTask: Task<Void, Never>?

    /// Trigger a debounced persist + `set_model_config` push. Called from the
    /// SwiftUI `.onChange` handlers for `mainModelARN` / `reflectionModelARN`.
    /// Does not fire the RPC when the main ARN is empty; only persists
    /// so the inline required-error stays visible without a spurious RPC.
    func scheduleARNCommit() {
        arnDebounceTask?.cancel()
        arnDebounceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 600_000_000) // 600 ms
            guard let self, !Task.isCancelled else { return }
            await MainActor.run {
                // Only commit when the required field is non-empty.
                if self.mainARNIsValid {
                    self.applyModelConfig()
                } else {
                    // Persist the partial state (e.g. reflect reflectionModelARN
                    // changes) but do not fire set_model_config with an empty main.
                    self.persistConfigInternal()
                }
            }
        }
    }

    // MARK: - Init

    init(rpcClient: RPCClient? = nil, settingsURL: URL = EchoAppPaths.settingsURL) {
        self.rpcClient = rpcClient
        self.settingsURL = settingsURL
        // Default model selections
        self.selectedMainModelID = availableMainModels[0].id
        self.selectedReflectionModelID = availableReflectionModels[0].id
        loadPersistedConfig()
    }

    // MARK: - Load

    private func loadPersistedConfig() {
        guard let data = try? Data(contentsOf: settingsURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return }
        if let main = json["main_model_id"] as? String { selectedMainModelID = main }
        if let ref = json["reflection_model_id"] as? String { selectedReflectionModelID = ref }
        if let reg = json["bedrock_region"] as? String { region = reg }
        if let arn = json["main_model_arn"] as? String { mainModelARN = arn }
        if let arn = json["reflection_model_arn"] as? String { reflectionModelARN = arn }
    }

    // MARK: - Apply model change

    func applyModelConfig() {
        // Block the RPC when the main ARN field is empty.
        guard mainARNIsValid else {
            setConfigError = mainARNRequiredError
            setConfigSuccess = false
            persistConfigInternal()
            return
        }
        setConfigError = nil
        persistConfigInternal()
        guard let client = rpcClient else { return }
        let params = SetModelConfigParams(
            main_model_id: effectiveMainModelID,
            reflection_model_id: effectiveReflectionModelID,
            embeddings_model_id: embeddingsModel.id,
            region: region
        )
        Task {
            do {
                let result: SetModelConfigResult = try await client.call("set_model_config", params: params)
                self.setConfigSuccess = result.ok
                self.setConfigError = result.ok ? nil : (result.error ?? "Brain rejected model config.")
            } catch let error as RPCClientError {
                // -32601: Python handler not yet deployed. Degrade gracefully.
                if case .remoteError(-32601, _) = error {
                    self.setConfigSuccess = true // local persist succeeded
                    return
                }
                self.setConfigError = "Could not apply model config: \(error.localizedDescription)"
            } catch {
                self.setConfigError = "Could not apply model config."
            }
        }
    }

    // MARK: - Verify availability

    func verifyModel(id: String) {
        // The main model requires a non-empty ARN before we can verify.
        // Only gate when verifying the main model (id matches effective main).
        if id == effectiveMainModelID, !mainARNIsValid {
            verificationResults[id] = .unavailable("Enter an inference-profile ARN or model ID first.")
            setConfigError = mainARNRequiredError
            return
        }
        verificationResults[id] = .checking
        guard let client = rpcClient else {
            verificationResults[id] = .unavailable("Brain not connected - cannot verify.")
            return
        }
        // Ensure the current ARN (which may include text the user just typed
        // without pressing Enter) is persisted and pushed to the brain BEFORE
        // we ask Bedrock to verify it. Otherwise the brain's BedrockClient
        // would still hold the previous model_id and the user's next chat
        // turn would silently fail even though Verify shows success.
        arnDebounceTask?.cancel()
        applyModelConfig()
        let params = VerifyModelAvailabilityParams(model_id: id, region: region)
        Task {
            do {
                let result: VerifyModelAvailabilityResult = try await client.call(
                    "verify_model_availability", params: params)
                self.verificationResults[id] = result.available
                    ? .available(result.displayStatus)
                    : .unavailable(result.displayStatus)
            } catch let error as RPCClientError {
                if case .remoteError(-32601, _) = error {
                    self.verificationResults[id] = .unavailable(
                        "Verify not available yet - Python handler pending.")
                    return
                }
                self.verificationResults[id] = .unavailable(error.localizedDescription)
            } catch {
                self.verificationResults[id] = .unavailable("Verification failed.")
            }
        }
    }

    // MARK: - Persistence

    /// Internal persist - always writes current state to settings.json.
    /// Called by both `applyModelConfig` and `scheduleARNCommit` (when the main ARN
    /// is temporarily empty, to capture reflection-ARN or region changes without firing a bad RPC).
    func persistConfigInternal() {
        var settings: [String: Any] = [:]
        if let data = try? Data(contentsOf: settingsURL),
           let existing = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            settings = existing
        }
        settings["main_model_id"] = selectedMainModelID
        settings["reflection_model_id"] = selectedReflectionModelID
        settings["bedrock_region"] = region
        // Persist ARN overrides; empty string clears them so the
        // picker selection becomes effective on next launch.
        // Use .whitespacesAndNewlines to match mainARNIsValid's trim logic —
        // avoids a bare-newline input passing validation but persisting as non-empty.
        let mainTrim = mainModelARN.trimmingCharacters(in: .whitespacesAndNewlines)
        let refTrim = reflectionModelARN.trimmingCharacters(in: .whitespacesAndNewlines)
        if mainTrim.isEmpty {
            settings.removeValue(forKey: "main_model_arn")
        } else {
            settings["main_model_arn"] = mainTrim
        }
        if refTrim.isEmpty {
            settings.removeValue(forKey: "reflection_model_arn")
        } else {
            settings["reflection_model_arn"] = refTrim
        }
        guard let data = try? JSONSerialization.data(
            withJSONObject: settings, options: [.prettyPrinted, .sortedKeys]) else { return }
        try? data.write(to: settingsURL, options: .atomic)
    }
}

// MARK: - ModelsPane

struct ModelsPane: View {
    @StateObject private var viewModel: ModelsViewModel

    init(rpcClient: RPCClient? = nil) {
        _viewModel = StateObject(wrappedValue: ModelsViewModel(rpcClient: rpcClient))
    }

    var body: some View {
        Form {
            // MARK: Main model
            Section {
                Picker("Main model", selection: $viewModel.selectedMainModelID) {
                    ForEach(availableMainModels) { model in
                        Text(model.displayName).tag(model.id)
                    }
                }
                .accessibilityLabel("Main model")
                .accessibilityHint("The primary model used for chat and agent tasks")
                .onChange(of: viewModel.selectedMainModelID) { _, _ in
                    viewModel.setConfigError = nil
                    viewModel.setConfigSuccess = false
                    viewModel.applyModelConfig()
                }

                ModelIDRow(modelID: viewModel.effectiveMainModelID)
                ARNOverrideField(
                    arnBinding: $viewModel.mainModelARN,
                    placeholder: "arn:aws:bedrock:…:inference-profile/…  (required)",
                    isRequired: true,
                    onCommit: { viewModel.applyModelConfig() }
                )
                .onChange(of: viewModel.mainModelARN) { _, _ in
                    // Auto-save: TextField doesn't fire .onSubmit until Enter is
                    // pressed, but users often type-and-click-elsewhere. Debounced
                    // commit ensures the ARN reaches settings.json and the brain
                    // before they leave the pane.
                    viewModel.scheduleARNCommit()
                }
                VerifyRow(modelID: viewModel.effectiveMainModelID, viewModel: viewModel)

                if let model = availableMainModels.first(where: { $0.id == viewModel.selectedMainModelID }),
                   model.isBeta,
                   viewModel.mainModelARN.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .accessibilityHidden(true)
                        Text("Sonnet 4.6 model ID requires deploy-time verification. Use \"Verify\" above to confirm availability in your region — if your AWS account requires the inference-profile ARN, paste it into the override field above.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("Warning: Sonnet 4.6 model ID requires deploy-time verification")
                }
            } header: {
                Text("Main Agent Model")
            } footer: {
                Text("Used for all chat conversations and agent tool-use turns. If your AWS account does not auto-resolve inference-profile IDs, paste the full inference-profile ARN into the override field — when set, it replaces the picker selection.")
            }

            // MARK: Reflection model
            Section {
                Picker("Reflection model", selection: $viewModel.selectedReflectionModelID) {
                    ForEach(availableReflectionModels) { model in
                        Text(model.displayName).tag(model.id)
                    }
                }
                .accessibilityLabel("Reflection and summarization model")
                .accessibilityHint("Used for memory extraction and conversation summarization")
                .onChange(of: viewModel.selectedReflectionModelID) { _, _ in
                    viewModel.applyModelConfig()
                }

                ModelIDRow(modelID: viewModel.effectiveReflectionModelID)
                ARNOverrideField(
                    arnBinding: $viewModel.reflectionModelARN,
                    placeholder: "arn:aws:bedrock:…:inference-profile/…  (optional)",
                    isRequired: false,
                    onCommit: { viewModel.applyModelConfig() }
                )
                .onChange(of: viewModel.reflectionModelARN) { _, _ in
                    viewModel.scheduleARNCommit()
                }
                VerifyRow(modelID: viewModel.effectiveReflectionModelID, viewModel: viewModel)
            } header: {
                Text("Reflection / Summarization Model")
            } footer: {
                Text("Used for post-turn reflection, fact extraction, and rolling conversation summaries. A smaller model is appropriate here. The ARN override behaves like the one above.")
            }

            // MARK: Embeddings model (fixed in v1)
            Section {
                LabeledContent("Model") {
                    Text(embeddingsModel.displayName)
                        .foregroundStyle(.secondary)
                }
                ModelIDRow(modelID: embeddingsModel.id)
            } header: {
                Text("Embeddings Model")
            } footer: {
                Text("Used for semantic memory storage and retrieval. Fixed at Titan Embeddings v2 in v1.")
            }

            // MARK: Region
            Section {
                Picker("AWS Region", selection: $viewModel.region) {
                    ForEach(bedrockRegions, id: \.code) { region in
                        Text("\(region.label) (\(region.code))").tag(region.code)
                    }
                }
                .accessibilityLabel("AWS Region for Bedrock")
                .accessibilityHint("Region used for model availability checks and Bedrock API calls")
                .onChange(of: viewModel.region) { _, _ in
                    // Use the debounced path so a region change on an install
                    // without a saved ARN only persists via persistConfigInternal()
                    // rather than displaying a spurious "ARN required" error.
                    viewModel.scheduleARNCommit()
                }
            } header: {
                Text("Region")
            }

            // MARK: RPC feedback
            if let error = viewModel.setConfigError {
                Section {
                    Text(error)
                        .foregroundStyle(.red)
                        .font(.callout)
                        .accessibilityLabel("Error: \(error)")
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Models")
    }
}

// MARK: - ModelIDRow helper

private struct ModelIDRow: View {
    let modelID: String

    var body: some View {
        LabeledContent("Model ID") {
            Text(modelID)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        }
        .accessibilityLabel("Model ID: \(modelID)")
    }
}

// MARK: - ARNOverrideField helper
//
// User-editable field for an inference-profile ARN (or any custom model ID).
// When non-empty, its value overrides the picker selection for
// verify_model_availability and set_model_config, allowing users on AWS
// accounts that don't auto-resolve cross-region inference IDs to paste
// the full ARN from the Bedrock console.
//
// `isRequired` distinguishes the main-model field (required, non-empty must be
// provided before the config can be applied) from the reflection-model field
// (optional, leave empty to use the picker). The parameter drives:
//   - the label suffix ("(required)" vs "(optional)")
//   - the placeholder text
//   - the accessibility hint
//   - whether a missing-value inline error is shown
private struct ARNOverrideField: View {
    @Binding var arnBinding: String
    let placeholder: String
    /// When true the field is required: the label reads "(required)", the
    /// placeholder communicates the requirement, and an inline error appears
    /// when the field is empty. When false the field is optional.
    var isRequired: Bool = false
    let onCommit: () -> Void

    private var labelSuffix: String { isRequired ? "(required)" : "(optional)" }

    private var accessibilityHint: String {
        isRequired
            ? "Required. Enter the inference-profile ARN or custom model ID that Echo will use for chat and agent tasks."
            : "Optional. When set, overrides the model picker selection for both verification and inference. Leave empty to use the picker."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            LabeledContent("Custom ID / ARN \(labelSuffix)") {
                TextField(placeholder, text: $arnBinding)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.caption, design: .monospaced))
                    .disableAutocorrection(true)
                    .accessibilityLabel("Custom inference-profile ARN or model ID \(labelSuffix)")
                    .accessibilityHint(accessibilityHint)
                    .onSubmit { onCommit() }
            }
            // Inline required-error: shown only for the required field when empty.
            // Trim with .whitespacesAndNewlines to stay in sync with
            // ModelsViewModel.mainARNIsValid, which uses the same character set.
            // This prevents a state where the ViewModel blocks apply but the
            // inline error is invisible (e.g. a newline-only input).
            if isRequired && arnBinding.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .foregroundStyle(.red)
                        .imageScale(.small)
                        .accessibilityHidden(true)
                    Text("An inference-profile ARN or model ID is required.")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Error: An inference-profile ARN or model ID is required.")
            }
            if !arnBinding.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text("Override active — picker selection ignored until cleared.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - VerifyRow helper

private struct VerifyRow: View {
    let modelID: String
    @ObservedObject var viewModel: ModelsViewModel

    var body: some View {
        HStack(spacing: 8) {
            Button("Verify availability") {
                viewModel.verifyModel(id: modelID)
            }
            .accessibilityLabel("Verify model availability for \(modelID)")
            .accessibilityHint("Checks if this model is accessible in your selected region")

            switch viewModel.verificationResults[modelID] {
            case .none:
                EmptyView()
            case .checking:
                ProgressView().controlSize(.small)
                    .accessibilityLabel("Checking availability")
            case .available(let status):
                Label(status, systemImage: "checkmark.circle.fill")
                    .font(.caption).foregroundStyle(.green)
                    .accessibilityLabel("Available: \(status)")
            case .unavailable(let status):
                Label(status, systemImage: "xmark.circle.fill")
                    .font(.caption).foregroundStyle(.red)
                    .accessibilityLabel("Unavailable: \(status)")
            }
        }
    }
}
