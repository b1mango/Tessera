import AppKit
import SwiftUI

/// Helper to open the native macOS Settings window from any view button.
@MainActor
enum SettingsOpener {
    static func open() {
        NSApp.activate(ignoringOtherApps: true)
        if !NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil) {
            _ = NSApp.sendAction(Selector(("showPreferencesWindow:")), to: nil, from: nil)
        }
    }
}

/// Native Settings window (`⌘,`): cleanup thresholds, permanent exclusion
/// whitelist, appearance, scan cache management and audit log access.
struct SettingsView: View {
    let model: AppModel

    private var clean: CleanModel { model.clean }

    var body: some View {
        TabView {
            thresholdsTab
                .tabItem { Label(L10n.string("settings.tab.rules"), systemImage: "slider.horizontal.3") }
            exclusionsTab
                .tabItem { Label(L10n.string("settings.tab.exclusions"), systemImage: "hand.raised") }
            generalTab
                .tabItem { Label(L10n.string("settings.tab.general"), systemImage: "gearshape") }
        }
        .frame(width: 540, height: 390)
        .onAppear {
            Task { await clean.loadExclusionsIfNeeded() }
            clean.refreshScanCacheSize()
        }
    }

    // MARK: Rules & Thresholds

    private var thresholdsTab: some View {
        Form {
            Section(L10n.string("settings.rules.section")) {
                Picker(
                    L10n.string("settings.rules.buildDormant"),
                    selection: Binding(
                        get: { clean.exclusions.preferences.buildDormantDays },
                        set: { value in clean.updatePreferences { $0.buildDormantDays = value } }
                    )
                ) {
                    ForEach([UInt32(0), 7, 14, 30, 60], id: \.self) { days in
                        Text(
                            days == 0
                                ? L10n.string("settings.rules.noDelay")
                                : L10n.format("settings.rules.daysValue", Format.count(days))
                        )
                        .tag(days)
                    }
                }

                Picker(
                    L10n.string("settings.rules.largeFileMin"),
                    selection: Binding(
                        get: { clean.exclusions.preferences.largeFileMinMB },
                        set: { value in clean.updatePreferences { $0.largeFileMinMB = value } }
                    )
                ) {
                    ForEach([UInt32(100), 200, 500, 1024, 2048], id: \.self) { mb in
                        Text(Format.bytes(UInt64(mb) << 20)).tag(mb)
                    }
                }

                Picker(
                    L10n.string("settings.rules.downloadAge"),
                    selection: Binding(
                        get: { clean.exclusions.preferences.downloadInstallerMinDays },
                        set: { value in clean.updatePreferences { $0.downloadInstallerMinDays = value } }
                    )
                ) {
                    ForEach([UInt32(0), 7, 14, 30], id: \.self) { days in
                        Text(
                            days == 0
                                ? L10n.string("settings.rules.noDelay")
                                : L10n.format("settings.rules.daysValue", Format.count(days))
                        )
                        .tag(days)
                    }
                }

                Picker(
                    L10n.string("settings.rules.dupMin"),
                    selection: Binding(
                        get: { clean.exclusions.preferences.duplicateMinMB },
                        set: { value in clean.updatePreferences { $0.duplicateMinMB = value } }
                    )
                ) {
                    ForEach([UInt32(1), 10, 50, 100], id: \.self) { mb in
                        Text(Format.bytes(UInt64(mb) << 20)).tag(mb)
                    }
                }
            }
            Section {
                Text(L10n.string("settings.rules.footnote"))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
    }

    // MARK: Exclusions Whitelist

    private var exclusionsTab: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L10n.string("settings.exclusions.explain"))
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let err = clean.exclusionStoreError {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                    Text(err)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.red)
                    Spacer()
                    Button(L10n.string("action.retry")) {
                        Task { await clean.loadExclusionsIfNeeded(forceReload: true) }
                    }
                    .controlSize(.small)
                }
                .padding(8)
                .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
            }

            if clean.exclusions.excludedPaths.isEmpty {
                ContentUnavailableView(
                    L10n.string("settings.exclusions.emptyTitle"),
                    systemImage: "hand.raised",
                    description: Text(L10n.string("settings.exclusions.emptyBody"))
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(clean.exclusions.excludedPaths, id: \.self) { path in
                        HStack(spacing: 8) {
                            Image(nsImage: NSWorkspace.shared.icon(forFile: path))
                                .resizable()
                                .frame(width: 18, height: 18)
                            Text(path)
                                .font(.system(size: 11.5, design: .monospaced))
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                            Spacer()
                            Button {
                                FinderService.reveal(path)
                            } label: {
                                Image(systemName: "magnifyingglass")
                            }
                            .buttonStyle(.borderless)
                            .help(L10n.string("action.revealInFinder"))
                            Button {
                                clean.removeExclusion(path: path)
                            } label: {
                                Image(systemName: "trash")
                                    .foregroundStyle(.red)
                            }
                            .buttonStyle(.borderless)
                            .help(L10n.string("settings.exclusions.remove"))
                        }
                    }
                }
                .listStyle(.inset)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.1)))
            }

            HStack {
                Spacer()
                Button {
                    addExclusionPanel()
                } label: {
                    Label(L10n.string("settings.exclusions.add"), systemImage: "plus")
                }
            }
        }
        .padding(16)
    }

    // MARK: General, Cache & Audit Log

    private var generalTab: some View {
        Form {
            Section(L10n.string("appearance.title")) {
                Picker(
                    L10n.string("appearance.title"),
                    selection: Binding(get: { model.appearance }, set: { model.appearance = $0 })
                ) {
                    ForEach(AppearanceMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
            }

            Section(L10n.string("settings.storage.section")) {
                LabeledContent(L10n.string("settings.storage.cacheSize")) {
                    HStack(spacing: 10) {
                        Text(Format.bytes(clean.scanCacheBytes))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                        Button(L10n.string("settings.storage.clearCache")) {
                            clean.clearScanCache()
                        }
                        .disabled(clean.scanCacheBytes == 0)
                    }
                }
                if let message = clean.scanCacheStatusMessage {
                    Text(message)
                        .font(.system(size: 11))
                        .foregroundStyle(.green)
                }
                if let error = clean.scanCacheError {
                    Text(error)
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                }
                LabeledContent(L10n.string("settings.storage.auditLog")) {
                    Button(L10n.string("trash.result.openLog")) {
                        FinderService.reveal(clean.trashService.log.fileURL.path)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private func addExclusionPanel() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.prompt = L10n.string("settings.exclusions.addPrompt")
        guard panel.runModal() == .OK else { return }
        clean.addExclusions(paths: panel.urls.map(\.path))
    }
}
