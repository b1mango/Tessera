import AppKit
import SwiftUI

/// Presents `SettingsModalOverlay` in a borderless frosted-glass child `NSPanel`
/// aligned to the main window's exact frame. Keeping Settings out of `RootView`'s
/// SwiftUI `ZStack` guarantees `NavigationSplitView` never loses its unified
/// toolbar safe-area inset (zero top-bar overlap) while delivering true macOS
/// WindowServer `.behindWindow` frosted-glass blur across the entire window.
struct SettingsWindowPresenter: NSViewRepresentable {
    let model: AppModel
    let isPresented: Bool

    func makeCoordinator() -> SettingsOverlayController {
        SettingsOverlayController(model: model)
    }

    func makeNSView(context: Context) -> SettingsHostAnchorView {
        let view = SettingsHostAnchorView()
        view.onWindowChange = { [weak controller = context.coordinator] window in
            controller?.attach(parentWindow: window)
            controller?.setPresented(isPresented)
        }
        return view
    }

    func updateNSView(_ nsView: SettingsHostAnchorView, context: Context) {
        context.coordinator.attach(parentWindow: nsView.window)
        context.coordinator.setPresented(isPresented)
    }
}

final class SettingsHostAnchorView: NSView {
    var onWindowChange: ((NSWindow?) -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        onWindowChange?(window)
    }
}

private final class SettingsOverlayPanel: NSPanel {
    var onEscape: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }
}

@MainActor
final class SettingsOverlayController {
    private let model: AppModel
    private weak var parentWindow: NSWindow?
    private var panel: SettingsOverlayPanel?
    private var resizeObserver: NSObjectProtocol?
    private var moveObserver: NSObjectProtocol?
    private var closeObserver: NSObjectProtocol?
    private var isCurrentlyPresented = false

    init(model: AppModel) {
        self.model = model
    }

    func attach(parentWindow: NSWindow?) {
        if self.parentWindow !== parentWindow {
            if isCurrentlyPresented {
                hide(animated: false)
            }
            self.parentWindow = parentWindow
        }
    }

    func setPresented(_ presented: Bool) {
        if presented == isCurrentlyPresented { return }
        if presented {
            show()
        } else {
            hide(animated: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        }
    }

    private func show() {
        guard let parent = parentWindow else { return }
        isCurrentlyPresented = true
        ModalKeyboardGate.isSettingsPresented = true
        QuickLookService.shared.close()
        parent.makeFirstResponder(nil)

        let cornerRadius = Self.windowCornerRadius(for: parent)
        let panel = SettingsOverlayPanel(
            contentRect: parent.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary]
        panel.level = NSWindow.Level(rawValue: parent.level.rawValue + 1)
        panel.onEscape = { [weak model] in
            model?.closeSettings()
        }

        let rootView = SettingsModalOverlay(model: model, cornerRadius: cornerRadius)
        let hosting = NSHostingView(rootView: rootView)
        hosting.wantsLayer = true
        hosting.layer?.backgroundColor = NSColor.clear.cgColor
        panel.contentView = hosting

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        panel.alphaValue = reduceMotion ? 1.0 : 0.0
        parent.addChildWindow(panel, ordered: .above)
        panel.makeKeyAndOrderFront(nil)
        self.panel = panel

        if !reduceMotion {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.22
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                panel.animator().alphaValue = 1.0
            }
        }

        let center = NotificationCenter.default
        resizeObserver = center.addObserver(
            forName: NSWindow.didResizeNotification, object: parent, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncFrame() }
        }
        moveObserver = center.addObserver(
            forName: NSWindow.didMoveNotification, object: parent, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncFrame() }
        }
        closeObserver = center.addObserver(
            forName: NSWindow.willCloseNotification, object: parent, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.model.closeSettings()
                self?.hide(animated: false)
            }
        }
    }

    private func syncFrame() {
        guard let parent = parentWindow, let panel else { return }
        panel.setFrame(parent.frame, display: true)
    }

    private func hide(animated: Bool) {
        isCurrentlyPresented = false
        ModalKeyboardGate.isSettingsPresented = false
        removeObservers()
        guard let panel else { return }
        let parent = parentWindow
        self.panel = nil

        let finish: @MainActor () -> Void = {
            parent?.removeChildWindow(panel)
            panel.orderOut(nil)
            parent?.makeKey()
        }

        if animated {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.16
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                panel.animator().alphaValue = 0.0
            }, completionHandler: {
                Task { @MainActor in finish() }
            })
        } else {
            finish()
        }
    }

    private func removeObservers() {
        let center = NotificationCenter.default
        if let obs = resizeObserver { center.removeObserver(obs); resizeObserver = nil }
        if let obs = moveObserver { center.removeObserver(obs); moveObserver = nil }
        if let obs = closeObserver { center.removeObserver(obs); closeObserver = nil }
    }

    private static func windowCornerRadius(for window: NSWindow) -> CGFloat {
        if let radius = window.contentView?.superview?.layer?.cornerRadius, radius > 0 {
            return radius
        }
        return ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26 ? 16 : 10
    }
}

/// Centered, frosted-glass backdrop Settings modal inspired by StreamVerse's calm
/// split-rail sheet: cleanup rules, exclusion whitelist, general & storage,
/// and an About view with app identity, repo, environment, and releases link.
struct SettingsModalOverlay: View {
    let model: AppModel
    var cornerRadius: CGFloat = 14
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            // Real macOS WindowServer frosted-glass backdrop covering the full window;
            // tapping outside the dialog dismisses smoothly.
            ZStack {
                VisualEffectSurface(material: .hudWindow, blendingMode: .behindWindow)
                Color(nsColor: .windowBackgroundColor)
                    .opacity(colorScheme == .dark ? 0.34 : 0.44)
                Color.black
                    .opacity(colorScheme == .dark ? 0.24 : 0.07)
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(
                        Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.08),
                        lineWidth: 0.5
                    )
            )
            .contentShape(Rectangle())
            .onTapGesture {
                dismiss()
            }

            SettingsDialogView(model: model, onClose: dismiss)
        }
        // Hidden Escape key handler so pressing Esc always dismisses smoothly.
        .background(
            Button("") { dismiss() }
                .keyboardShortcut(.cancelAction)
                .opacity(0)
                .allowsHitTesting(false)
        )
    }

    private func dismiss() {
        model.closeSettings()
    }
}

struct SettingsDialogView: View {
    let model: AppModel
    let onClose: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var clean: CleanModel { model.clean }

    private static let repositoryURL = URL(string: "https://github.com/b1mango/Tessera")!
    private static let largeFileOptionsMB: [UInt32] = [100, 200, 500, 1000, 2000]
    private static let duplicateMinOptionsMB: [UInt32] = [1, 10, 50, 100]

    var body: some View {
        HStack(spacing: 0) {
            navRail
            Divider()
            contentArea
        }
        .frame(width: 684, height: 484)
        .background(
            ZStack {
                VisualEffectSurface(material: .popover, blendingMode: .withinWindow)
                Color(nsColor: .windowBackgroundColor).opacity(colorScheme == .dark ? 0.72 : 0.84)
            }
        )
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(
                    Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.10),
                    lineWidth: 0.75
                )
        )
        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.24 : 0.10), radius: 14, y: 6)
    }

    // MARK: Left Navigation Rail

    private var navRail: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L10n.string("settings.navHeader"))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.tertiary)
                .padding(.horizontal, 12)
                .padding(.top, 18)
                .padding(.bottom, 8)

            ForEach(SettingsTab.allCases) { tab in
                let isSelected = model.settingsTab == tab
                Button {
                    if reduceMotion {
                        model.settingsTab = tab
                    } else {
                        withAnimation(TesseraMotion.snappy) {
                            model.settingsTab = tab
                        }
                    }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: tab.symbol)
                            .font(.system(size: 13))
                            .frame(width: 18)
                            .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                        Text(tab.title)
                            .font(.system(size: 13, weight: isSelected ? .medium : .regular))
                            .foregroundStyle(isSelected ? .primary : .secondary)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(isSelected ? Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.07) : Color.clear)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(TactileButtonStyle(pressedScale: 0.98))
            }

            Spacer()
        }
        .padding(.horizontal, 10)
        .frame(width: 176)
        .background(Color.primary.opacity(colorScheme == .dark ? 0.03 : 0.025))
    }

    // MARK: Right Content Area

    private var contentArea: some View {
        VStack(spacing: 0) {
            HStack {
                Text(model.settingsTab.title)
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                Button {
                    onClose()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 26, height: 26)
                        .background(Color.primary.opacity(0.06), in: Circle())
                }
                .buttonStyle(TactileButtonStyle(pressedScale: 0.92))
                .help(L10n.string("action.close"))
            }
            .padding(.horizontal, 20)
            .frame(height: 50)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    switch model.settingsTab {
                    case .rules: rulesContent
                    case .exclusions: exclusionsContent
                    case .general: generalContent
                    case .about: aboutContent
                    }
                }
                .padding(20)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .animation(reduceMotion ? nil : TesseraMotion.quick, value: model.settingsTab)
        }
    }

    // MARK: 1. Cleanup Rules

    private var rulesContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            settingsCard {
                settingRow(L10n.string("settings.rules.buildDormant")) {
                    Picker(
                        "",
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
                    .labelsHidden()
                    .frame(width: 150)
                }

                Divider().padding(.leading, 14)

                settingRow(L10n.string("settings.rules.largeFileMin")) {
                    let currentMB = Self.normalizedLargeFileMB(clean.exclusions.preferences.largeFileMinMB)
                    let options = Self.largeFileOptionsMB.contains(currentMB)
                        ? Self.largeFileOptionsMB
                        : (Self.largeFileOptionsMB + [currentMB]).sorted()
                    Picker(
                        "",
                        selection: Binding(
                            get: { currentMB },
                            set: { value in clean.updatePreferences { $0.largeFileMinMB = value } }
                        )
                    ) {
                        ForEach(options, id: \.self) { mb in
                            Text(Format.bytes(UInt64(mb) * 1_000_000)).tag(mb)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 150)
                }

                Divider().padding(.leading, 14)

                settingRow(L10n.string("settings.rules.downloadAge")) {
                    Picker(
                        "",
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
                    .labelsHidden()
                    .frame(width: 150)
                }

                Divider().padding(.leading, 14)

                settingRow(L10n.string("settings.rules.dupMin")) {
                    let currentMB = max(1, clean.exclusions.preferences.duplicateMinMB)
                    let options = Self.duplicateMinOptionsMB.contains(currentMB)
                        ? Self.duplicateMinOptionsMB
                        : (Self.duplicateMinOptionsMB + [currentMB]).sorted()
                    Picker(
                        "",
                        selection: Binding(
                            get: { currentMB },
                            set: { value in clean.updatePreferences { $0.duplicateMinMB = value } }
                        )
                    ) {
                        ForEach(options, id: \.self) { mb in
                            Text(Format.bytes(UInt64(mb) * 1_000_000)).tag(mb)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 150)
                }
            }

            HStack {
                Spacer()
                Button(L10n.string("settings.rules.resetDefaults")) {
                    clean.updatePreferences { $0 = CleanPreferences() }
                }
                .controlSize(.small)
                .disabled(clean.exclusions.preferences == CleanPreferences())
            }
        }
    }

    // MARK: 2. Exclusions Whitelist

    private var exclusionsContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                if !clean.exclusions.excludedPaths.isEmpty {
                    Text(
                        L10n.format(
                            "settings.exclusions.count",
                            Format.count(clean.exclusions.excludedPaths.count)
                        )
                    )
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Button {
                    addExclusionPanel()
                } label: {
                    Label(L10n.string("settings.exclusions.add"), systemImage: "plus")
                }
                .controlSize(.small)
            }

            if let err = clean.exclusionStoreError {
                HStack(spacing: 8) {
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
                .padding(10)
                .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            }

            if clean.exclusions.excludedPaths.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "hand.raised")
                        .font(.system(size: 24))
                        .foregroundStyle(.tertiary)
                    Text(L10n.string("settings.exclusions.emptyTitle"))
                        .font(.system(size: 13, weight: .medium))
                    Text(L10n.string("settings.exclusions.emptyBody"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 44)
                .padding(.horizontal, 20)
                .background(cardSurface)
                .overlay(cardBorder)
            } else {
                settingsCard {
                    ForEach(Array(clean.exclusions.excludedPaths.enumerated()), id: \.element) { idx, path in
                        HStack(spacing: 10) {
                            Image(nsImage: clean.cachedIcon(forPath: path, isDirectory: true))
                                .resizable()
                                .frame(width: 16, height: 16)
                            Text(path)
                                .font(.system(size: 11.5, design: .monospaced))
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                            Spacer(minLength: 8)
                            Button {
                                FinderService.reveal(path)
                            } label: {
                                Image(systemName: "folder")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(TactileButtonStyle())
                            .help(L10n.string("action.revealInFinder"))

                            Button {
                                clean.removeExclusion(path: path)
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(.red)
                            }
                            .buttonStyle(TactileButtonStyle())
                            .help(L10n.string("settings.exclusions.remove"))
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)

                        if idx < clean.exclusions.excludedPaths.count - 1 {
                            Divider().padding(.leading, 40)
                        }
                    }
                }
            }
        }
    }

    // MARK: 3. General & Storage

    private var generalContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            settingsCard {
                settingRow(L10n.string("appearance.title")) {
                    Picker(
                        "",
                        selection: Binding(get: { model.appearance }, set: { model.appearance = $0 })
                    ) {
                        ForEach(AppearanceMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 210)
                }

                Divider().padding(.leading, 14)

                settingRow(L10n.string("settings.general.fda")) {
                    HStack(spacing: 10) {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(model.system.hasFullDiskAccess == true ? Color.green : Color.orange)
                                .frame(width: 7, height: 7)
                            Text(
                                model.system.hasFullDiskAccess == true
                                    ? L10n.string("fda.granted")
                                    : L10n.string("fda.missing")
                            )
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                        }
                        Button(L10n.string("permissions.action.openPane")) {
                            SystemStatusService.openFullDiskAccessSettings()
                        }
                        .controlSize(.small)
                    }
                }
            }

            settingsCard {
                settingRow(L10n.string("settings.storage.cacheSize")) {
                    HStack(spacing: 10) {
                        Text(Format.bytes(clean.scanCacheBytes))
                            .font(.system(size: 12))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                        Button(L10n.string("settings.storage.clearCache")) {
                            clean.clearScanCache()
                        }
                        .controlSize(.small)
                        .disabled(clean.scanCacheBytes == 0)
                    }
                }

                if let message = clean.scanCacheStatusMessage {
                    Divider().padding(.leading, 14)
                    Text(message)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.green)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                } else if let error = clean.scanCacheError {
                    Divider().padding(.leading, 14)
                    Text(error)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.red)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                }

                Divider().padding(.leading, 14)

                settingRow(L10n.string("settings.storage.auditLog")) {
                    Button(L10n.string("trash.result.openLog")) {
                        FinderService.reveal(clean.trashService.log.fileURL.path)
                    }
                    .controlSize(.small)
                }
            }
        }
    }

    // MARK: 4. About

    private var aboutContent: some View {
        let version = Self.appVersion
        let osVersion = ProcessInfo.processInfo.operatingSystemVersionString
        let arch = Self.cpuArchitecture

        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                if let icon = Self.appIcon {
                    Image(nsImage: icon)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 52, height: 52)
                } else {
                    Image(systemName: "square.grid.2x2.fill")
                        .font(.system(size: 30))
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 52, height: 52)
                }
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(L10n.string("settings.about.appName"))
                            .font(.system(size: 16, weight: .semibold))
                        Text("v\(version)")
                            .font(.system(size: 12))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    Text(L10n.string("settings.about.tagline"))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(16)
            .background(cardSurface)
            .overlay(cardBorder)

            settingsCard {
                settingRow(L10n.string("settings.about.repository")) {
                    Button {
                        NSWorkspace.shared.open(Self.repositoryURL)
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "globe")
                                .font(.system(size: 11.5))
                            Text("github.com/b1mango/Tessera")
                                .font(.system(size: 12))
                        }
                    }
                    .buttonStyle(.link)
                }

                Divider().padding(.leading, 14)

                settingRow(L10n.format("settings.about.currentVersion", version)) {
                    Button {
                        model.checkForUpdates(currentVersion: version)
                    } label: {
                        if model.updateStatus == .checking {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.mini)
                                Text(L10n.string("settings.update.checking"))
                            }
                        } else {
                            Label(L10n.string("settings.about.checkReleases"), systemImage: "arrow.triangle.2.circlepath")
                        }
                    }
                    .controlSize(.small)
                    .disabled(model.updateStatus == .checking)
                }

                if model.updateStatus != .idle && model.updateStatus != .checking {
                    Divider().padding(.leading, 14)
                    updateStatusBanner
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                }

                Divider().padding(.leading, 14)

                settingRow(L10n.string("settings.about.license")) {
                    Text("MIT License")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }

                Divider().padding(.leading, 14)

                settingRow(L10n.string("settings.about.environment")) {
                    Text("\(osVersion) · \(arch) · ABI v\(model.abiVersion)")
                        .font(.system(size: 11.5))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
    }

    @ViewBuilder
    private var updateStatusBanner: some View {
        switch model.updateStatus {
        case .idle, .checking:
            EmptyView()
        case .upToDate(let current):
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(.green)
                Text(L10n.format("settings.update.upToDate", current))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Spacer()
            }
        case .noReleasePublished:
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Text(L10n.string("settings.update.noRelease"))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Spacer()
            }
        case .available(let latest, let releaseURL):
            HStack(spacing: 8) {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.system(size: 12.5))
                    .foregroundStyle(Color.accentColor)
                Text(L10n.format("settings.update.available", latest))
                    .font(.system(size: 12, weight: .medium))
                Spacer()
                Button(L10n.string("settings.update.download")) {
                    NSWorkspace.shared.open(releaseURL)
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
            }
        case .failed(let message):
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(.orange)
                Text(message)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Spacer()
            }
        }
    }

    // MARK: Building Blocks

    private func settingsCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            content()
        }
        .background(cardSurface)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(cardBorder)
    }

    private func settingRow<Control: View>(_ title: String, @ViewBuilder control: () -> Control) -> some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.system(size: 12.5))
                .foregroundStyle(.primary)
            Spacer(minLength: 12)
            control()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var cardSurface: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(Color(nsColor: .controlBackgroundColor).opacity(colorScheme == .dark ? 0.65 : 0.90))
    }

    private var cardBorder: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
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

    private static func normalizedLargeFileMB(_ raw: UInt32) -> UInt32 {
        switch raw {
        case 1024: 1000
        case 2048: 2000
        default: raw
        }
    }

    private static var appVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0.0.1"
    }

    private static var cpuArchitecture: String {
        #if arch(arm64)
        return "Apple Silicon (arm64)"
        #elseif arch(x86_64)
        return "Intel (x86_64)"
        #else
        return "macOS"
        #endif
    }

    private static let appIcon: NSImage? = {
        if let url = Bundle.main.url(forResource: "AppIcon", withExtension: "png"),
            let img = NSImage(contentsOf: url)
        {
            return img
        }
        return NSApp?.applicationIconImage
    }()
}
