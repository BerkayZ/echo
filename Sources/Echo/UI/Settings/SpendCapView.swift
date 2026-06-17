/// UI/Settings/SpendCapView.swift
/// Spend Cap Settings pane.
///
/// Contents:
///   - Monthly cap (USD) editable field, default $50
///   - Current month-to-date spend (from get_spend_status RPC, read-only)
///     with a colour-coded progress bar (green/yellow/red)
///   - "Reset cap counter" button (calls reset_spend_counter RPC)
///   - Behaviour explainer
///
/// RPCs: get_spend_status, set_spend_cap, reset_spend_counter.
/// Graceful degrade: -32601 shows "spend tracking not yet active" banner.
///
/// macOS HIG: Form + grouped style, SF Symbols, system colors.
/// Accessibility: all interactive elements labelled.

import SwiftUI

// MARK: - SpendCapViewModel

@MainActor
final class SpendCapViewModel: ObservableObject {

    // MARK: - Published state

    @Published var monthlyCap: Double = 50.0
    @Published var monthlyCapString: String = "50.00"
    @Published var capValidationError: String? = nil

    // Live spend from brain
    @Published var spendStatus: GetSpendStatusResult? = nil
    @Published var isLoadingSpend: Bool = false
    @Published var spendError: String? = nil

    // Reset
    @Published var isResetting: Bool = false
    @Published var resetResult: String? = nil

    // Whether Python handler is available
    @Published var spendTrackingAvailable: Bool = true

    // MARK: - Dependencies

    private let rpcClient: RPCClient?
    private let settingsURL: URL

    // MARK: - Init

    init(rpcClient: RPCClient? = nil, settingsURL: URL = EchoAppPaths.settingsURL) {
        self.rpcClient = rpcClient
        self.settingsURL = settingsURL
        loadPersistedCap()
    }

    // MARK: - Load

    private func loadPersistedCap() {
        guard let data = try? Data(contentsOf: settingsURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cap = json["monthly_cap_usd"] as? Double
        else { return }
        monthlyCap = cap
        monthlyCapString = String(format: "%.2f", cap)
    }

    func loadSpendStatus() {
        guard let client = rpcClient else {
            spendStatus = nil
            spendTrackingAvailable = false
            return
        }
        isLoadingSpend = true
        spendError = nil
        Task {
            do {
                let result: GetSpendStatusResult = try await client.call(
                    "get_spend_status", params: GetSpendStatusParams())
                self.spendStatus = result
                self.spendTrackingAvailable = true
            } catch let error as RPCClientError {
                if case .remoteError(-32601, _) = error {
                    // Python handler not yet available. Degrade gracefully.
                    self.spendTrackingAvailable = false
                } else {
                    self.spendError = "Could not load spend status."
                }
            } catch {
                self.spendError = "Could not load spend status."
            }
            self.isLoadingSpend = false
        }
    }

    // MARK: - Cap editing

    func commitCapString() {
        let cleaned = monthlyCapString.trimmingCharacters(in: .whitespaces)
        guard let value = Double(cleaned), value > 0 else {
            capValidationError = "Enter a positive number (e.g. 50.00)"
            monthlyCapString = String(format: "%.2f", monthlyCap)
            return
        }
        capValidationError = nil
        monthlyCap = value
        monthlyCapString = String(format: "%.2f", value)
        persistCap(value)
        pushCapToBrain(value)
    }

    private func persistCap(_ value: Double) {
        var settings: [String: Any] = [:]
        if let data = try? Data(contentsOf: settingsURL),
           let existing = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            settings = existing
        }
        settings["monthly_cap_usd"] = value
        guard let data = try? JSONSerialization.data(
            withJSONObject: settings, options: [.prettyPrinted, .sortedKeys]) else { return }
        try? data.write(to: settingsURL, options: .atomic)
    }

    private func pushCapToBrain(_ value: Double) {
        guard let client = rpcClient else { return }
        Task {
            do {
                let _: SetSpendCapResult = try await client.call(
                    "set_spend_cap", params: SetSpendCapParams(monthly_cap_usd: value))
            } catch let error as RPCClientError {
                if case .remoteError(-32601, _) = error { return } // method not found, degrade gracefully
                EchoLogger.app.warning("set_spend_cap failed: \(error.localizedDescription)")
            } catch {}
        }
    }

    // MARK: - Reset counter

    func resetSpendCounter() {
        guard let client = rpcClient else { return }
        isResetting = true
        resetResult = nil
        Task {
            do {
                let result: ResetSpendCounterResult = try await client.call(
                    "reset_spend_counter", params: ResetSpendCounterParams())
                self.isResetting = false
                if result.ok {
                    self.resetResult = "Counter reset. Month-to-date: $\(String(format: "%.2f", result.month_to_date_usd))"
                    // Reload spend status to reflect the reset.
                    loadSpendStatus()
                } else {
                    self.resetResult = "Reset failed - try again."
                }
            } catch let error as RPCClientError {
                self.isResetting = false
                if case .remoteError(-32601, _) = error {
                    self.resetResult = "Spend counter reset not available yet."
                    return
                }
                self.resetResult = "Reset failed: \(error.localizedDescription)"
            } catch {
                self.isResetting = false
                self.resetResult = "Reset failed."
            }
        }
    }

    // MARK: - Helpers

    var percentUsed: Double {
        spendStatus?.percent_used ?? 0
    }

    var progressBarColor: Color {
        if percentUsed >= 100 { return .red }
        if percentUsed >= 80  { return .orange }
        return .green
    }

    var hardStopActive: Bool {
        spendStatus?.hard_stop_active ?? false
    }
}

// MARK: - SpendCapPane

struct SpendCapPane: View {
    @StateObject private var viewModel: SpendCapViewModel

    init(rpcClient: RPCClient? = nil) {
        _viewModel = StateObject(wrappedValue: SpendCapViewModel(rpcClient: rpcClient))
    }

    var body: some View {
        Form {
            // MARK: Monthly cap
            Section {
                HStack(spacing: 6) {
                    Text("$")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    TextField("50.00", text: $viewModel.monthlyCapString)
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 120)
                        .accessibilityLabel("Monthly spend cap in US dollars")
                        .accessibilityHint("Enter the maximum amount in USD you want to spend on Bedrock per month")
                        .onSubmit { viewModel.commitCapString() }

                    Text("USD / month")
                        .foregroundStyle(.secondary)
                }

                if let err = viewModel.capValidationError {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .accessibilityLabel("Validation error: \(err)")
                }

                if viewModel.monthlyCap < 10 {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .accessibilityHidden(true)
                        Text("Caps below $10 may cause Echo to stop responding frequently.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("Monthly Spend Cap")
            } footer: {
                Text("When the estimated cost of a turn would push month-to-date spend over the cap, Echo asks for your confirmation before proceeding.")
            }

            // MARK: Current spend
            Section {
                if !viewModel.spendTrackingAvailable {
                    Text("Spend tracking is not yet active. The monthly spend tracker will be available after the next brain update.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Spend tracking not yet active")
                } else if viewModel.isLoadingSpend {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Loading spend status…").foregroundStyle(.secondary)
                    }
                } else if let error = viewModel.spendError {
                    Text(error)
                        .font(.callout)
                        .foregroundStyle(.red)
                        .accessibilityLabel("Error: \(error)")
                } else if let status = viewModel.spendStatus {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("$\(String(format: "%.2f", status.month_to_date_usd)) of $\(String(format: "%.2f", status.monthly_cap_usd))")
                                .font(.headline)
                                .accessibilityLabel("Month to date: $\(String(format: "%.2f", status.month_to_date_usd)) of $\(String(format: "%.2f", status.monthly_cap_usd))")
                            Spacer()
                            Text("\(Int(status.percent_used))% used")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }

                        ProgressView(value: min(status.percent_used / 100.0, 1.1))
                            .tint(viewModel.progressBarColor)
                            .accessibilityLabel("Spend progress: \(Int(status.percent_used)) percent of monthly cap used")

                        Text("Billing cycle started \(status.cycle_start)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if viewModel.hardStopActive {
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: "stop.circle.fill")
                                .foregroundStyle(.red)
                                .accessibilityHidden(true)
                            Text("Hard stop active: spend has reached 110% of your monthly cap. New turns are blocked until next month or until you raise the cap.")
                                .font(.callout)
                                .foregroundStyle(.red)
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("Hard stop active. Spend has exceeded 110 percent of your monthly cap. New turns are blocked.")
                    }
                }

                Button("Reload") { viewModel.loadSpendStatus() }
                    .accessibilityLabel("Reload spend status from brain")
            } header: {
                Text("Current Month")
            }

            // MARK: Reset counter
            Section {
                if viewModel.isResetting {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Resetting…").foregroundStyle(.secondary)
                    }
                } else {
                    Button("Reset cap counter") { viewModel.resetSpendCounter() }
                        .accessibilityLabel("Reset month-to-date spend counter")
                        .accessibilityHint("Clears the running spend total. Use for testing or after a manual billing cycle confirmation.")
                }

                if let result = viewModel.resetResult {
                    Text(result)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel(result)
                }
            } header: {
                Text("Counter Management")
            } footer: {
                Text("Use Reset only for testing or after you have confirmed the billing cycle has rolled over and the AWS invoice is settled.")
            }

            // MARK: Behaviour explainer
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    BehaviourRow(icon: "dollarsign.circle.fill",
                                 text: "When the estimated cost of a turn would push month-to-date spend over the cap, Echo asks for your confirmation before continuing.")
                    BehaviourRow(icon: "exclamationmark.circle.fill",
                                 text: "At 110% of the cap, Echo hard-stops new turns until the next calendar month or until you raise the cap.")
                    BehaviourRow(icon: "timer",
                                 text: "The heartbeat is the first feature disabled when the hard stop activates.")
                }
            } header: {
                Text("How It Works")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Spend Cap")
        .task { viewModel.loadSpendStatus() }
    }
}

// MARK: - BehaviourRow helper

private struct BehaviourRow: View {
    let icon: String
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .font(.callout)
                .foregroundStyle(Color(nsColor: .controlAccentColor))
                .frame(width: 18)
                .accessibilityHidden(true)
            Text(text)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
