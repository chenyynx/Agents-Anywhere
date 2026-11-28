import SwiftUI
import UIKit

/// A quiet status dot for the settings row: green when the retained window has
/// no diagnostic entries, orange when it has any. It deliberately shows no
/// count or summary text.
struct DiagnosticsStatusDot: View {
    @State private var hasEntries = false

    var body: some View {
        Circle()
            .fill(hasEntries ? Color.orange : Color.green)
            .frame(width: 8, height: 8)
            .accessibilityHidden(true)
            .task { hasEntries = ClientDiagnosticsLog.shared.hasRecentEntries() }
    }
}

/// Daily client diagnostics: a toggle (on by default) and the retained daily
/// files.
/// Each row is a file; tapping it opens the raw log exactly as stored, with
/// copy and share in the navigation bar. It does not reuse the developer
/// diagnostics panel.
struct DiagnosticsLogSettingsView: View {
    @AppStorage(ClientDiagnosticsLog.enabledKey) private var enabled = true
    /// Kill switch for the hidden-tab timeline pause (default on). Off
    /// restores the pre-pause behaviour: hidden pages keep applying live.
    @AppStorage(ShellTabPreferences.hiddenPauseKey) private var hiddenPause = true
    @AppStorage(PerfRunController.uploadEnabledKey) private var perfUpload = true
    @AppStorage(PerfRunController.sessionKey) private var perfLabSession = ""
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    @State private var days: [DiagnosticsDay] = []
    @State private var perfFiles: [URL] = []
    @State private var didLoad = false
    @State private var shareItems: [Any] = []
    @State private var showsShare = false
    @State private var confirmsClear = false
    @State private var keepAlive = KeepAliveCoordinator.shared

    var body: some View {
        SettingsScreen(title: String(localized: "Diagnostics log")) {
            SettingsSection(footer: String(localized: "Diagnostics stay on this device, never include message content, and are kept for 7 days.")) {
                SettingsToggleRow(icon: "anthropicon.research",
                                  title: String(localized: "Record diagnostics"),
                                  isOn: $enabled)
            }

            SettingsSection(footer: String(localized: "Experimental. A tab that is off screen stops applying streamed updates; returning replays the backlog at the streaming pace. Turn off to keep hidden tabs updating live.")) {
                SettingsToggleRow(icon: "anthropicon.chat",
                                  title: String(localized: "Pause timeline updates on hidden tabs"),
                                  isOn: $hiddenPause)
            }

            SettingsSection(footer: String(localized: "P0 probe: the keep-alive ladder runs continued processing → silent audio → coarse location. Start it, send the app to the background, then read the keepalive.* lines in today's log. Test only.")) {
                SettingsRowContainer {
                    HStack {
                        Text(String(localized: "Keep-alive level"))
                            .font(SettingsStyle.text(16))
                            .foregroundStyle(SettingsStyle.ink(colorScheme))
                        Spacer(minLength: 8)
                        Text(keepAlive.level.rawValue)
                            .font(SettingsStyle.text(15))
                            .foregroundStyle(SettingsStyle.secondary(colorScheme))
                    }
                }
                SettingsRowDivider()
                SettingsRowContainer {
                    HStack {
                        Text(String(localized: "Location permission"))
                            .font(SettingsStyle.text(16))
                            .foregroundStyle(SettingsStyle.ink(colorScheme))
                        Spacer(minLength: 8)
                        Text(keepAlive.locationAuthorizationLabel)
                            .font(SettingsStyle.text(15))
                            .foregroundStyle(SettingsStyle.secondary(colorScheme))
                    }
                }
                SettingsRowDivider()
                Button {
                    toggleKeepAlive()
                } label: {
                    HStack(spacing: SettingsStyle.iconGap) {
                        AppSymbol("timer", size: 18)
                            .frame(width: SettingsStyle.iconFrame)
                        Text(keepAlive.isOn
                            ? String(localized: "Stop keep-alive")
                            : String(localized: "Start keep-alive"))
                            .font(SettingsStyle.text(16))
                        Spacer(minLength: 0)
                    }
                    .foregroundStyle(SettingsStyle.ink(colorScheme))
                    .padding(.horizontal, SettingsStyle.rowPadding)
                    .padding(.vertical, 12)
                    .frame(minHeight: SettingsStyle.rowMinHeight)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            SettingsSection(footer: String(localized: "Performance runs record frame timing while a run is active. Uploaded files go to the Perf Lab session as attachments and never become messages. Leave the session id empty to keep files on this device.")) {
                SettingsToggleRow(icon: "clock",
                                  title: String(localized: "Upload performance runs"),
                                  isOn: $perfUpload)
                SettingsRowDivider()
                SettingsRowContainer {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(String(localized: "Perf Lab session"))
                            .font(SettingsStyle.text(16))
                            .foregroundStyle(SettingsStyle.ink(colorScheme))
                        TextField("sess_...", text: $perfLabSession)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.system(.footnote, design: .monospaced))
                            .foregroundStyle(SettingsStyle.secondary(colorScheme))
                            .onSubmit {
                                perfLabSession = perfLabSession
                                    .trimmingCharacters(in: .whitespacesAndNewlines)
                            }
                    }
                    .padding(.vertical, 2)
                }
                SettingsRowDivider()
                SettingsRowContainer {
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(PerfRunProbe.shared.isRecording
                                 ? String(localized: "Recording a performance run")
                                 : String(localized: "Not recording"))
                                .font(SettingsStyle.text(16))
                                .foregroundStyle(SettingsStyle.ink(colorScheme))
                            Text(perfStatusLine)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(SettingsStyle.secondary(colorScheme))
                                .lineLimit(2)
                        }
                        Spacer(minLength: 8)
                        Button {
                            if PerfRunProbe.shared.isRecording {
                                PerfRunController.shared.stopManualRun(appState: appState)
                            } else {
                                PerfRunController.shared.startManualRun()
                            }
                            reload()
                        } label: {
                            Text(PerfRunProbe.shared.isRecording
                                 ? String(localized: "Stop & upload")
                                 : String(localized: "Start"))
                                .font(SettingsStyle.text(15))
                        }
                        .buttonStyle(.bordered)
                    }
                }
                if !perfFiles.isEmpty {
                    SettingsRowDivider()
                    SettingsRowContainer {
                        HStack {
                            Text(String(localized: "Pending local runs"))
                                .font(SettingsStyle.text(16))
                                .foregroundStyle(SettingsStyle.ink(colorScheme))
                            Spacer(minLength: 8)
                            Text("\(perfFiles.count)")
                                .font(SettingsStyle.text(15))
                                .foregroundStyle(SettingsStyle.secondary(colorScheme))
                        }
                    }
                    SettingsRowDivider()
                    Button {
                        PerfRunController.shared.retryPendingUploads(appState: appState)
                        reload()
                    } label: {
                        HStack(spacing: SettingsStyle.iconGap) {
                            AppSymbol("arrow.clockwise", size: 18)
                                .frame(width: SettingsStyle.iconFrame)
                            Text(String(localized: "Retry uploads"))
                                .font(SettingsStyle.text(16))
                            Spacer(minLength: 0)
                        }
                        .foregroundStyle(SettingsStyle.ink(colorScheme))
                        .padding(.horizontal, SettingsStyle.rowPadding)
                        .padding(.vertical, 12)
                        .frame(minHeight: SettingsStyle.rowMinHeight)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    ForEach(perfFiles, id: \.self) { url in
                        SettingsRowDivider()
                        Button {
                            shareItems = [url]
                            showsShare = true
                        } label: {
                            HStack(spacing: SettingsStyle.iconGap) {
                                AppSymbol("doc.text", size: 18)
                                    .frame(width: SettingsStyle.iconFrame)
                                    .foregroundStyle(SettingsStyle.icon(colorScheme))
                                Text(url.lastPathComponent)
                                    .font(SettingsStyle.text(16))
                                    .foregroundStyle(SettingsStyle.ink(colorScheme))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer(minLength: 8)
                                Text(DiagnosticsFormat.bytes(PerfRunPaths.size(of: url)))
                                    .font(SettingsStyle.text(15))
                                    .foregroundStyle(SettingsStyle.secondary(colorScheme))
                                Image(systemName: "square.and.arrow.up")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(SettingsStyle.secondary(colorScheme))
                            }
                            .padding(.horizontal, SettingsStyle.rowPadding)
                            .padding(.vertical, 12)
                            .frame(minHeight: SettingsStyle.rowMinHeight)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            SettingsSection(String(localized: "Log files")) {
                if !didLoad {
                    // A spinner, not "No diagnostics yet": the directory read
                    // is fast but still finishes after the first frame, and the
                    // false empty state read as a flash of missing files.
                    SettingsRowContainer {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                    }
                } else if days.isEmpty {
                    SettingsRowContainer {
                        Text(String(localized: "No diagnostics yet"))
                            .font(SettingsStyle.text(16))
                            .foregroundStyle(SettingsStyle.secondary(colorScheme))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                } else {
                    ForEach(Array(days.enumerated()), id: \.element.id) { index, day in
                        if index > 0 {
                            SettingsRowDivider()
                        }
                        dayRow(day)
                    }
                }
            }

            SettingsSection {
                Button(role: .destructive) {
                    confirmsClear = true
                } label: {
                    HStack(spacing: SettingsStyle.iconGap) {
                        AppSymbol("trash", size: 18)
                            .frame(width: SettingsStyle.iconFrame)
                        Text(String(localized: "Clear diagnostics"))
                            .font(SettingsStyle.text(16))
                        Spacer(minLength: 0)
                    }
                    .foregroundStyle(.red)
                    .padding(.horizontal, SettingsStyle.rowPadding)
                    .padding(.vertical, 12)
                    .frame(minHeight: SettingsStyle.rowMinHeight)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(days.isEmpty)
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    if let url = ClientDiagnosticsLog.shared.exportFile() {
                        shareItems = [url]
                        showsShare = true
                    }
                } label: {
                    Image(systemName: "square.and.arrow.up")
                }
                .disabled(days.isEmpty)
                .accessibilityLabel(String(localized: "Export diagnostics"))
            }
        }
        .task {
            reload()
            didLoad = true
        }
        .onChange(of: enabled) { _, isOn in
            if isOn {
                ClientDiagnosticsLog.shared.markEnabled()
                ClientDiagnosticsLog.shared.record(
                    kind: "diagnostics.enabled", dedupe: false)
            } else {
                ClientDiagnosticsLog.shared.record(
                    kind: "diagnostics.disabled", dedupe: false, force: true)
            }
            reload()
        }
        .confirmationDialog(
            String(localized: "Clear diagnostics?"),
            isPresented: $confirmsClear,
            titleVisibility: .visible
        ) {
            Button(String(localized: "Clear diagnostics"), role: .destructive) {
                ClientDiagnosticsLog.shared.clear()
                reload()
            }
        }
        .sheet(isPresented: $showsShare) {
            DiagnosticsShareSheet(items: shareItems)
        }
    }

    /// P0 probe: starts the ladder. The level the coordinator settles on (and
    /// every transition below it) is what the diagnostics log records.
    private func toggleKeepAlive() {
        if keepAlive.isOn {
            keepAlive.stop()
        } else {
            keepAlive.start()
        }
        ClientDiagnosticsLog.shared.record(
            kind: "keepalive.probe.button",
            detail: ["level": keepAlive.level.rawValue],
            dedupe: false)
        reload()
    }

    private func dayRow(_ day: DiagnosticsDay) -> some View {
        NavigationLink {
            DiagnosticsDayView(day: day)
        } label: {
            HStack(spacing: SettingsStyle.iconGap) {
                AppSymbol("doc.text", size: 18)
                    .frame(width: SettingsStyle.iconFrame)
                    .foregroundStyle(SettingsStyle.icon(colorScheme))
                Text(day.fileURL.lastPathComponent)
                    .font(SettingsStyle.text(16))
                    .foregroundStyle(SettingsStyle.ink(colorScheme))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                if day.hasEntries {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                Text(DiagnosticsFormat.bytes(day.size))
                    .font(SettingsStyle.text(15))
                    .foregroundStyle(SettingsStyle.secondary(colorScheme))
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(SettingsStyle.secondary(colorScheme).opacity(0.8))
            }
            .padding(.horizontal, SettingsStyle.rowPadding)
            .padding(.vertical, 12)
            .frame(minHeight: SettingsStyle.rowMinHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button(role: .destructive) {
                ClientDiagnosticsLog.shared.delete(day)
                reload()
            } label: {
                Label(String(localized: "Delete"), menuSymbol: "anthropicon.trash")
            }
        }
    }

    private var perfStatusLine: String {
        let defaults = UserDefaults.standard
        let parts = [
            defaults.string(forKey: PerfRunController.lastResultKey) ?? "",
            defaults.string(forKey: PerfRunController.lastRunKey) ?? "",
            defaults.string(forKey: PerfRunController.lastDetailKey) ?? "",
            defaults.string(forKey: PerfRunController.lastTimeKey) ?? "",
        ]
        let line = parts.filter { !$0.isEmpty }.joined(separator: " · ")
        return line.isEmpty ? String(localized: "No uploads yet") : line
    }

    private func reload() {
        days = ClientDiagnosticsLog.shared.days()
        perfFiles = PerfRunPaths.localFiles()
    }
}

/// One daily file opened like an attachment: the raw text fills the page and
/// the navigation bar carries copy and share. No actions live at the bottom.
///
/// A day may hold up to 30 MB, so the file is read off the main thread and
/// rendered by TextKit 2, which lays out only what is on screen. Reading it
/// in `init` and handing the whole string to a SwiftUI `Text` made the push
/// wait for every glyph and land on a white page (device 2026-11-11); the
/// OpenMinis reader this follows does the same lazy-layout trick.
struct DiagnosticsDayView: View {
    let day: DiagnosticsDay
    @State private var text: String?
    @State private var copied = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Group {
            if let text {
                if text.isEmpty {
                    Text(String(localized: "No entries"))
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(SettingsStyle.secondary(colorScheme))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .padding()
                } else {
                    DiagnosticsLogTextView(text: text)
                }
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(SettingsStyle.background(colorScheme).ignoresSafeArea())
        .navigationTitle(day.fileURL.lastPathComponent)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    UIPasteboard.general.string = text
                    copied = true
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                }
                .disabled(text?.isEmpty != false)
                .accessibilityLabel(String(localized: "Copy log"))

                ShareLink(item: day.fileURL) {
                    Image(systemName: "square.and.arrow.up")
                }
                .accessibilityLabel(String(localized: "Share log file"))
            }
        }
        .task {
            let day = self.day
            let loaded = await Task.detached(priority: .userInitiated) {
                ClientDiagnosticsLog.shared.rawText(for: day)
            }.value
            text = loaded
        }
    }
}

/// TextKit 2 backs the log page: it lays out the visible portion only, so a
/// multi-megabyte day opens at once and scrolls without a first-frame stall.
private struct DiagnosticsLogTextView: UIViewRepresentable {
    let text: String

    func makeUIView(context: Context) -> UITextView {
        let textView = UITextView(usingTextLayoutManager: true)
        textView.isEditable = false
        textView.isSelectable = true
        textView.backgroundColor = .clear
        textView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        textView.textColor = .label
        textView.textContainerInset = UIEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        textView.dataDetectorTypes = []
        return textView
    }

    func updateUIView(_ textView: UITextView, context: Context) {
        if textView.text != text {
            textView.text = text
        }
    }
}

private enum DiagnosticsFormat {
    static func bytes(_ size: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }
}

private struct DiagnosticsShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(
            activityItems: items, applicationActivities: nil
        )
    }

    func updateUIViewController(
        _ controller: UIActivityViewController, context: Context
    ) {}
}
