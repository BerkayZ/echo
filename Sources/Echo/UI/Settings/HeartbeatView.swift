/// UI/Settings/HeartbeatView.swift
/// Heartbeat Settings pane.
///
/// Layout (top to bottom, SwiftUI Form + grouped style):
///
///   Safety explainer banner:
///     "Heartbeat runs scheduled background tasks. With no user
///      present, any action needing confirmation is skipped and logged
///      for you to review in the Activity Log."
///
///   Section "Scheduling"
///     - Enable Heartbeat  (Toggle, default OFF)
///     - Interval          (Stepper / segmented picker: 5/15/30/60/custom)
///
///   Section "Quiet Hours"
///     - Enable Quiet Hours (Toggle)
///     - Start (DatePicker .hourAndMinute, enabled when toggle on)
///     - End   (DatePicker .hourAndMinute, enabled when toggle on)
///     - Caption: "Echo won't run background tasks during these hours.
///       Overnight windows are supported."
///
///   Section "Tasks"  (skeletonized when tasksUnavailable)
///     - Per-section Toggle rows
///     - "heartbeat.md not yet loaded" placeholder if tasksUnavailable
///     - "Open heartbeat.md" button (user edits tasks there)
///
///   Section "Notifications"
///     - Notification nudge banner (if permission not granted)
///     - Urgency threshold (Picker: Low / Normal / High)
///     - Max per tick      (Picker: 1 / 2)
///
///   Section "Spend"
///     - Per-tick spend cap (Stepper, 1000-step, min 1000)
///       Caption: "Limits token use per scheduled background run."
///
///   Section "Files"
///     - "View heartbeat-log.md" (opens in default app)
///     - "View heartbeat.md"     (opens in default app)
///
///   Section "Background Safety" (always visible, non-interactive)
///     - "Always Allow" foreground policies do not extend to heartbeat.
///
/// Accessibility:
///   - Every Toggle/Picker/Stepper carries .accessibilityLabel.
///   - The safety explainer is read by VoiceOver as a single element.
///   - The "tasksUnavailable" placeholder reads its full text via
///     .accessibilityLabel on the containing VStack.
///   - Dynamic Type: all fonts use semantic sizes (.body, .caption, etc.)
///   - Reduce-motion: no animations (purely static form layout).

import SwiftUI
import AppKit

// MARK: - HeartbeatPane (entry point wired into SettingsRootView)

struct HeartbeatPane: View {
    @EnvironmentObject private var coordinator: SettingsCoordinator
    @StateObject private var viewModel: HeartbeatViewModel

    /// The init accepts concrete dependencies so the coordinator can inject them,
    /// mirroring the SoulPane(soulService:) pattern.
    init(scheduler: HeartbeatScheduler, rpcClient: RPCClient?) {
        let settings = HeartbeatSettings()
        _viewModel = StateObject(
            wrappedValue: HeartbeatViewModel(
                heartbeatSettings: settings,
                scheduler: scheduler,
                rpcClient: rpcClient
            )
        )
    }

    var body: some View {
        HeartbeatPaneContent(viewModel: viewModel)
            .task { await viewModel.load() }
            .navigationTitle("Heartbeat")
    }
}

// MARK: - HeartbeatPaneContent

struct HeartbeatPaneContent: View {
    @ObservedObject var viewModel: HeartbeatViewModel

    var body: some View {
        Form {
            // Safety explainer banner
            HeartbeatExplainerBanner()

            // Scheduling
            Section("Scheduling") {
                Toggle(isOn: Binding(
                    get: { viewModel.enabled },
                    set: { viewModel.setEnabled($0) }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Enable Heartbeat")
                            .font(.body)
                        Text("Heartbeat is disabled by default. Enable it to let Echo run scheduled background tasks.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityLabel("Enable Heartbeat")
                .accessibilityHint("When enabled, Echo runs scheduled tasks in the background at the configured interval.")

                IntervalPicker(intervalMinutes: Binding(
                    get: { viewModel.intervalMinutes },
                    set: { viewModel.setIntervalMinutes($0) }
                ))
                .disabled(!viewModel.enabled)
            }

            // Quiet Hours
            Section {
                Toggle(isOn: Binding(
                    get: { viewModel.quietHoursEnabled },
                    set: { enabled in
                        viewModel.setQuietHours(
                            enabled: enabled,
                            start: viewModel.quietStart,
                            end: viewModel.quietEnd
                        )
                    }
                )) {
                    Text("Enable Quiet Hours")
                }
                .accessibilityLabel("Enable Quiet Hours")
                .accessibilityHint("When enabled, Echo will not run background tasks during the specified time window.")

                if viewModel.quietHoursEnabled {
                    QuietHoursPicker(
                        startTime: Binding(
                            get: { viewModel.quietStart ?? "22:00" },
                            set: { newStart in
                                viewModel.setQuietHours(
                                    enabled: viewModel.quietHoursEnabled,
                                    start: newStart,
                                    end: viewModel.quietEnd
                                )
                            }
                        ),
                        endTime: Binding(
                            get: { viewModel.quietEnd ?? "08:00" },
                            set: { newEnd in
                                viewModel.setQuietHours(
                                    enabled: viewModel.quietHoursEnabled,
                                    start: viewModel.quietStart,
                                    end: newEnd
                                )
                            }
                        )
                    )
                    .disabled(!viewModel.enabled)
                }

                Text("Echo won't run background tasks during these hours. Overnight windows (e.g. 10 PM to 8 AM) are supported.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Quiet hours explanation: Echo won't run background tasks during these hours. Overnight windows are supported.")
            } header: {
                Text("Quiet Hours")
            }

            // Tasks
            Section {
                if viewModel.isLoading {
                    ProgressView("Loading tasks…")
                        .padding(.vertical, 4)
                } else if viewModel.tasksUnavailable {
                    HeartbeatTasksUnavailableView()
                } else if viewModel.tasks.isEmpty {
                    Text("No task sections found in heartbeat.md. Open the file to add tasks.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("No task sections found in heartbeat dot m d. Open the file to add tasks.")
                } else {
                    ForEach($viewModel.tasks) { $task in
                        Toggle(isOn: Binding(
                            get: { task.isEnabled },
                            set: { _ in viewModel.toggleTask(id: task.id) }
                        )) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(task.displayName)
                                    .font(.body)
                                if task.heading != task.displayName {
                                    Text(task.heading)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .accessibilityLabel("Task: \(task.displayName), \(task.isEnabled ? "enabled" : "disabled")")
                        .accessibilityHint("Toggle to enable or disable this task section in heartbeat.md.")
                        .disabled(!viewModel.enabled)
                    }
                }

                HStack(spacing: 8) {
                    Button {
                        viewModel.openHeartbeatMD()
                    } label: {
                        Label("Open heartbeat.md", systemImage: "arrow.up.right.square")
                            .labelStyle(.titleAndIcon)
                            .font(.callout)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Open heartbeat dot m d in your default editor")
                    .accessibilityHint("Edit task definitions directly in the file. Changes are picked up automatically.")

                    Spacer()
                }
                .padding(.top, 4)

                Text("Task content is defined in heartbeat.md. Toggles here only enable or disable individual sections - edit the file to change what each task does.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Note: task content is defined in heartbeat.md. These toggles only enable or disable sections.")

            } header: {
                Text("Tasks")
            }

            // Notifications
            Section("Notifications") {
                // Permission nudge, shown only when not granted.
                switch viewModel.notificationPermissionStatus {
                case .denied:
                    NotificationPermissionBanner(isDenied: true) {
                        viewModel.openNotificationSystemSettings()
                    }
                case .notDetermined:
                    NotificationPermissionBanner(isDenied: false) {
                        viewModel.requestNotificationPermission()
                    }
                default:
                    EmptyView()
                }

                Picker(selection: Binding(
                    get: { viewModel.urgencyThreshold },
                    set: { viewModel.setUrgencyThreshold($0) }
                )) {
                    ForEach(HeartbeatUrgencyThreshold.allCases, id: \.self) { threshold in
                        Text(threshold.displayName).tag(threshold)
                    }
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Minimum Urgency")
                        Text("Only outputs rated at or above this level trigger a notification. Others are appended to the heartbeat log.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityLabel("Minimum urgency threshold for notifications")
                .accessibilityHint("Outputs below this level are written to heartbeat-log.md only, not shown as notifications.")
                .disabled(!viewModel.enabled)

                Picker(selection: Binding(
                    get: { viewModel.notificationsPerTick },
                    set: { viewModel.setNotificationsPerTick($0) }
                )) {
                    Text("1").tag(1)
                    Text("2").tag(2)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Max per Tick")
                        Text("Additional notification requests above this cap are written to the heartbeat log instead.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityLabel("Maximum notifications per heartbeat tick")
                .accessibilityHint("Controls how many notifications Echo can show per scheduled background run.")
                .disabled(!viewModel.enabled)
            }

            // Spend
            Section("Spend") {
                SpendCapStepper(value: Binding(
                    get: { viewModel.tickSpendCapTokens },
                    set: { viewModel.setTickSpendCapTokens($0) }
                ))
                .disabled(!viewModel.enabled)
            }

            // Files
            Section("Files") {
                Button {
                    viewModel.openHeartbeatLogMD()
                } label: {
                    Label("View heartbeat-log.md", systemImage: "doc.text.magnifyingglass")
                        .font(.callout)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Open heartbeat log file")
                .accessibilityHint("Opens notes/heartbeat-log.md, which records what each background tick did.")

                Button {
                    viewModel.openHeartbeatMD()
                } label: {
                    Label("View heartbeat.md", systemImage: "doc.plaintext")
                        .font(.callout)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Open heartbeat task definition file")
                .accessibilityHint("Opens heartbeat.md to view or edit the scheduled task definitions and timing configuration.")
            }

            // Background safety note
            Section("Background Safety") {
                HeartbeatSafetyNote()
            }

            // Error banner (persist failures)
            if let err = viewModel.errorMessage {
                Section {
                    Text(err)
                        .font(.callout)
                        .foregroundStyle(.red)
                        .accessibilityLabel("Error: \(err)")
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Heartbeat")
    }
}

// MARK: - HeartbeatExplainerBanner

/// Safety explainer. Always visible, read aloud by VoiceOver as a
/// single cohesive explanation before the user interacts with any controls.
private struct HeartbeatExplainerBanner: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        Section {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "clock.badge.exclamationmark")
                    .font(.system(size: 22))
                    .foregroundStyle(Color(nsColor: .controlAccentColor))
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 4) {
                    Text("Scheduled background tasks")
                        .font(.headline)

                    Text("Heartbeat runs scheduled background tasks. With no user present, any action needing confirmation is skipped and logged for you to review in the Activity Log.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.vertical, 4)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Heartbeat explanation: Heartbeat runs scheduled background tasks. With no user present, any action needing confirmation is skipped and logged for you to review in the Activity Log.")
        }
    }
}

// MARK: - IntervalPicker

/// Segmented picker for common interval presets, plus a custom stepper for others.
private struct IntervalPicker: View {
    @Binding var intervalMinutes: Int

    private let presets = [5, 15, 30, 60]

    private var isCustom: Bool {
        !presets.contains(intervalMinutes)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                ForEach(presets, id: \.self) { preset in
                    Button {
                        intervalMinutes = preset
                    } label: {
                        Text(presetLabel(preset))
                            .font(.callout)
                            .frame(minWidth: 36)
                    }
                    .buttonStyle(.bordered)
                    .tint(intervalMinutes == preset ? Color(nsColor: .controlAccentColor) : Color(nsColor: .controlColor))
                    .accessibilityLabel("Set interval to \(presetLabel(preset))")
                }

                Button {
                    // Custom: keep current value if already custom, else set to 45.
                    if !isCustom {
                        intervalMinutes = 45
                    }
                } label: {
                    Text("Custom")
                        .font(.callout)
                }
                .buttonStyle(.bordered)
                .tint(isCustom ? Color(nsColor: .controlAccentColor) : Color(nsColor: .controlColor))
                .accessibilityLabel("Set a custom interval")
            }

            if isCustom {
                HStack {
                    Stepper(
                        value: Binding(
                            get: { intervalMinutes },
                            set: { intervalMinutes = max(5, min(1440, $0)) }
                        ),
                        in: 5...1440,
                        step: 5
                    ) {
                        Text("\(intervalMinutes) min")
                            .monospacedDigit()
                            .frame(minWidth: 64, alignment: .trailing)
                    }
                    .frame(maxWidth: 200)
                    .accessibilityLabel("Custom interval: \(intervalMinutes) minutes")
                    .accessibilityHint("Interval must be between 5 and 1440 minutes.")
                }
            }

            Text("How often Echo checks in. Shorter intervals use more battery and compute.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }

    private func presetLabel(_ minutes: Int) -> String {
        switch minutes {
        case 60: return "1 hr"
        default: return "\(minutes) min"
        }
    }
}

// MARK: - QuietHoursPicker

/// Two time pickers for the quiet-hours start and end times.
/// Stores times as "HH:MM" strings and converts through Date for the picker display.
private struct QuietHoursPicker: View {
    @Binding var startTime: String
    @Binding var endTime: String

    var body: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Start")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TimeStringPicker(timeString: $startTime)
                    .accessibilityLabel("Quiet hours start time: \(startTime)")
            }

            Image(systemName: "arrow.right")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text("End")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TimeStringPicker(timeString: $endTime)
                    .accessibilityLabel("Quiet hours end time: \(endTime)")
            }
        }
    }
}

// MARK: - TimeStringPicker

/// DatePicker with `.hourAndMinute` display mode that bridges to/from "HH:MM" strings.
private struct TimeStringPicker: View {
    @Binding var timeString: String

    private var dateBinding: Binding<Date> {
        Binding(
            get: { dateFromHHMM(timeString) ?? Date() },
            set: { timeString = hhmmFromDate($0) }
        )
    }

    var body: some View {
        DatePicker(
            "",
            selection: dateBinding,
            displayedComponents: .hourAndMinute
        )
        .labelsHidden()
        .datePickerStyle(.compact)
        .frame(width: 80)
    }

    private func dateFromHHMM(_ s: String) -> Date? {
        let parts = s.split(separator: ":").map { String($0) }
        guard parts.count == 2,
              let h = Int(parts[0]), let m = Int(parts[1]) else { return nil }
        var comps = Calendar.current.dateComponents([.year, .month, .day], from: Date())
        comps.hour = h; comps.minute = m; comps.second = 0
        return Calendar.current.date(from: comps)
    }

    private func hhmmFromDate(_ d: Date) -> String {
        let comps = Calendar.current.dateComponents([.hour, .minute], from: d)
        let h = comps.hour ?? 0
        let m = comps.minute ?? 0
        return String(format: "%02d:%02d", h, m)
    }
}

// MARK: - SpendCapStepper

/// Stepper for the per-tick token spend cap with a human-readable helper caption.
private struct SpendCapStepper: View {
    @Binding var value: Int

    var body: some View {
        Stepper(
            value: Binding(
                get: { value },
                set: { value = max(1000, $0) }
            ),
            in: 1000...200_000,
            step: 1000
        ) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Per-tick token cap")
                HStack(spacing: 4) {
                    Text("\(value.formatted()) tokens")
                        .font(.callout)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    Text("(~\(estimatedCostHint(value)))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .accessibilityLabel("Per-tick token spend cap: \(value.formatted()) tokens. \(estimatedCostHint(value)).")
        .accessibilityHint("Limits token use per scheduled background run. Minimum is 1000 tokens.")

        Text("Limits Bedrock token use per background run. Ticks exceeding this cap are stopped early.")
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    /// A rough cost hint to help users understand the token count.
    private func estimatedCostHint(_ tokens: Int) -> String {
        // Rough cost for Claude Sonnet 4.6: ~$0.003/1K input, ~$0.015/1K output.
        // Display only a relative scale, not a dollar amount (model pricing changes).
        switch tokens {
        case ..<5_000:   return "very small runs only"
        case ..<15_000:  return "1–2 Sonnet calls"
        case ..<30_000:  return "2–4 Sonnet calls"
        case ..<60_000:  return "4–8 Sonnet calls"
        default:         return "large runs allowed"
        }
    }
}

// MARK: - NotificationPermissionBanner

private struct NotificationPermissionBanner: View {
    let isDenied: Bool
    let action: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: isDenied ? "bell.slash.fill" : "bell.badge")
                .foregroundStyle(isDenied ? Color.orange : Color(nsColor: .controlAccentColor))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(isDenied
                     ? "Notifications are blocked for Echo"
                     : "Notifications not yet authorized")
                    .font(.callout)
                    .fontWeight(.medium)
                Text(isDenied
                     ? "Open System Settings to allow notifications."
                     : "Echo needs notification permission to surface heartbeat alerts.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button(isDenied ? "Open Settings" : "Allow") {
                action()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .accessibilityLabel(isDenied
                                ? "Open System Settings to allow notifications for Echo"
                                : "Allow Echo to send notifications")
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - HeartbeatTasksUnavailableView

private struct HeartbeatTasksUnavailableView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Text("Task list not available")
                    .font(.callout)
                    .fontWeight(.medium)
            }
            Text("heartbeat.md could not be read by Echo yet. This is normal on first launch before the brain has connected. Task toggles will appear here once the brain is running.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Task list not available. heartbeat dot m d could not be read yet. This is normal on first launch. Task toggles will appear once the brain is running.")
    }
}

// MARK: - HeartbeatSafetyNote

/// Explains the ActionGate policy separation: "always allow" for foreground
/// tools does not extend to background heartbeat runs.
private struct HeartbeatSafetyNote: View {
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "lock.shield")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            Text("\"Always allow\" permissions you grant in the foreground do not apply to background heartbeat runs. Actions that require confirmation are always skipped during heartbeat and logged as \"would have\" entries in the Activity Log, regardless of your foreground tool policies.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Background safety note: always allow permissions granted for foreground use do not apply to heartbeat. Actions requiring confirmation are always skipped during heartbeat and logged as would-have entries in the Activity Log.")
    }
}
