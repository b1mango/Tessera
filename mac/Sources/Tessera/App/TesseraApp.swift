import AppKit
@preconcurrency import QuickLookUI
import SwiftUI

/// Started from `TesseraMain`, which handles headless command-line modes first.
struct TesseraApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    private var model: AppModel { appDelegate.model }

    var body: some Scene {
        Window(L10n.string("app.title"), id: "main") {
            RootView(model: model)
                .frame(minWidth: 980, minHeight: 600)
        }
        .defaultSize(width: 1360, height: 840)
        .windowResizability(.contentMinSize)
        .windowToolbarStyle(.unified)
        .commands { TesseraCommands(model: model) }
    }
}

/// Lets `swift run` behave like a regular foreground app outside a bundle.
final class AppDelegate: NSObject, NSApplicationDelegate {
    // The scene and quit handler must read the same last-known FDA state.
    @MainActor lazy var model = AppModel()
    private var privacySettingsRequestedQuit = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // The event is no longer current in applicationWillTerminate.
        privacySettingsRequestedQuit = FullDiskAccessRelaunch.isPrivacySettingsQuit(
            NSAppleEventManager.shared().currentAppleEvent
        )
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        guard Bundle.main.bundleIdentifier == "com.b1mango.tessera",
            FullDiskAccessRelaunch.shouldReopen(
                settingsQuit: privacySettingsRequestedQuit,
                previousAccess: model.system.hasFullDiskAccess,
                currentAccess: SystemStatusService.hasFullDiskAccess()
            )
        else { return }
        privacySettingsRequestedQuit = false
        FullDiskAccessRelaunch.schedule(bundleURL: SystemStatusService.applicationBundleURL)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Use the transparent master PNG for the running Dock icon so macOS 26/27
        // keeps the borderless 3D silhouette instead of wrapping it in a gray plate.
        if let iconURL = Bundle.main.url(forResource: "AppIcon", withExtension: "png"),
            let icon = NSImage(contentsOf: iconURL)
        {
            NSApp.applicationIconImage = icon
        }
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    // Fallback Quick Look controller at the root of the AppKit responder chain so
    // sections without a custom NSView (e.g. Clean) can open Quick Look on launch.
    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        true
    }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        guard let panel else { return }
        MainActor.assumeIsolated {
            QuickLookService.shared.beginControl(of: panel)
        }
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        guard let panel else { return }
        MainActor.assumeIsolated {
            QuickLookService.shared.endControl(of: panel)
        }
    }
}

/// Menu commands: ⌘F search, ⌘1–3 sections, inspector, appearance, navigation.
struct TesseraCommands: Commands {
    let model: AppModel

    var body: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button(L10n.string("settings.menuTitle")) {
                guard !model.showsSettings else { return }
                withAnimation(TesseraMotion.smooth) {
                    model.openSettings()
                }
            }
            .keyboardShortcut(",", modifiers: .command)
        }
        CommandGroup(after: .textEditing) {
            Button(L10n.string("command.find")) { model.requestSearchFocus() }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(model.showsSettings)
        }
        CommandGroup(before: .toolbar) {
            ForEach(Array(AppSection.allCases.enumerated()), id: \.element) { index, section in
                Button(section.title) { model.section = section }
                    .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: .command)
                    .disabled(model.showsSettings)
            }
            Divider()
            Button(L10n.string("command.toggleInspector")) { model.showsInspector.toggle() }
                .keyboardShortcut("i", modifiers: [.command, .option])
                .disabled(model.showsSettings)
            Menu(L10n.string("appearance.title")) {
                ForEach(AppearanceMode.allCases) { mode in
                    Button(mode.title) { model.appearance = mode }
                }
            }
            .disabled(model.showsSettings)
            Divider()
        }
        CommandMenu(L10n.string("command.go")) {
            Button(L10n.string("action.back")) { model.space.goBack() }
                .keyboardShortcut("[", modifiers: .command)
                .disabled(model.showsSettings)
            Button(L10n.string("action.forward")) { model.space.goForward() }
                .keyboardShortcut("]", modifiers: .command)
                .disabled(model.showsSettings)
            Button(L10n.string("action.goUp")) { model.space.goUp() }
                .keyboardShortcut(.upArrow, modifiers: .command)
                .disabled(model.showsSettings)
            Divider()
            Button(L10n.string("action.resetZoom")) { model.space.resetZoom() }
                .keyboardShortcut("0", modifiers: .command)
                .disabled(model.showsSettings)
            Button(L10n.string("action.rescan")) { model.space.rescan() }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(model.showsSettings)
        }
    }
}

/// Native window: sidebar (220pt), section content, collapsible inspector (300pt).
struct RootView: View {
    let model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var backdropBlur: CGFloat {
        (!reduceMotion && model.showsSettings) ? 6 : 0
    }

    var body: some View {
        NavigationSplitView {
            SidebarView(model: model)
                .blur(radius: backdropBlur)
                .animation(reduceMotion ? nil : TesseraMotion.emphasized, value: model.showsSettings)
                .navigationSplitViewColumnWidth(min: 200, ideal: 220, max: 280)
        } detail: {
            VStack(spacing: 0) {
                Divider()
                detail
                    .animation(reduceMotion ? nil : TesseraMotion.quick, value: model.section)
            }
            .blur(radius: backdropBlur)
            .animation(reduceMotion ? nil : TesseraMotion.emphasized, value: model.showsSettings)
            .navigationTitle(model.section.title)
            .navigationSubtitle(subtitle)
        }
        .inspector(isPresented: Binding(get: { model.showsInspector }, set: { model.showsInspector = $0 })) {
            VStack(spacing: 0) {
                Divider()
                inspector
            }
            .blur(radius: backdropBlur)
            .animation(reduceMotion ? nil : TesseraMotion.emphasized, value: model.showsSettings)
            .inspectorColumnWidth(min: 260, ideal: 300, max: 420)
        }
        .toolbar { toolbar }
        .background(
            ZStack {
                WindowChromeConfigurator(
                    showsInspector: model.showsInspector,
                    section: model.section
                )
                SettingsWindowPresenter(
                    model: model,
                    isPresented: model.showsSettings
                )
            }
        )
        .onAppear { model.start() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.setAppActive(true)
            model.system.refresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            model.setAppActive(false)
        }
    }

    @ViewBuilder private var detail: some View {
        switch model.section {
        case .clean: CleanView(model: model)
        case .apps: AppsView(model: model)
        case .space: SpaceView(model: model)
        case .permissions: PermissionsView(model: model)
        }
    }

    @ViewBuilder private var inspector: some View {
        switch model.section {
        case .clean: CleanInspectorView(model: model)
        case .apps: AppInspectorView(model: model)
        case .space: SpaceInspectorView(model: model)
        case .permissions: PermissionsInspectorView(model: model)
        }
    }

    private var subtitle: String {
        switch model.section {
        case .clean:
            if model.clean.phase == .awaitingAccess {
                return L10n.string("clean.subtitle.awaitingAccess")
            }
            if model.clean.isAnalyzing {
                return L10n.string("clean.subtitle.analyzing")
            }
            if let root = model.clean.lastAnalyzedRoot {
                let home = SpaceLocation.homePath
                if root == home { return "~" }
                if root.hasPrefix(home + "/") { return "~" + root.dropFirst(home.count) }
                return root
            }
            return ""
        case .apps:
            switch model.maintenance.activeTab {
            case .installed:
                let summary = model.apps.summary
                return model.apps.isLoading && summary.count == 0
                    ? L10n.string("apps.loading")
                    : L10n.format("apps.subtitle", Format.count(summary.count), Format.bytes(summary.totalBytes))
            case .orphans:
                if model.maintenance.isScanningOrphans && !model.maintenance.hasScannedOrphans {
                    return L10n.string("orphans.scanning")
                }
                return L10n.format(
                    "orphans.subtitle",
                    Format.count(model.maintenance.orphanReport.items.count),
                    Format.bytes(model.maintenance.orphanReport.totalBytes)
                )
            case .startup:
                if model.maintenance.isScanningStartup && !model.maintenance.hasScannedStartup {
                    return L10n.string("startup.scanning")
                }
                return L10n.format(
                    "startup.subtitle",
                    Format.count(model.maintenance.startupItems.count),
                    Format.count(model.maintenance.brokenStartupCount)
                )
            }
        case .space:
            return model.space.viewMode == .byApp
                ? L10n.string("space.byApp.subtitle")
                : model.space.location.title
        case .permissions:
            if model.system.hasFullDiskAccess != true {
                return L10n.string("permissions.subtitle")
            }
            if model.permissions.isScanning && !model.permissions.hasScanned {
                return L10n.string("permissions.scanning")
            }
            let dormantCount = model.permissions.revocableDormantEntries.count
            if dormantCount > 0 {
                return L10n.format(
                    "permissions.subtitle.activeDormant",
                    Format.count(model.permissions.activeAppCount),
                    Format.count(dormantCount)
                )
            }
            return L10n.format("permissions.subtitle.activeOnly", Format.count(model.permissions.activeAppCount))
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Menu {
                Picker(
                    L10n.string("appearance.title"),
                    selection: Binding(get: { model.appearance }, set: { model.appearance = $0 })
                ) {
                    ForEach(AppearanceMode.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.inline)
            } label: {
                Label(L10n.string("appearance.title"), systemImage: "circle.lefthalf.filled")
            }
            .help(L10n.string("appearance.title"))
            .disabled(model.showsSettings)
        }
        ToolbarItem(placement: .primaryAction) {
            SearchField(
                text: Binding(get: { model.searchText }, set: { model.searchText = $0 }),
                placeholder: model.searchPlaceholder,
                focusRequest: model.searchFocusRequest
            )
            .frame(width: 240)
            .disabled(model.showsSettings || (model.section == .permissions && model.system.hasFullDiskAccess != true))
        }
        ToolbarItem(placement: .primaryAction) {
            Button {
                model.showsInspector.toggle()
            } label: {
                Label(L10n.string("command.toggleInspector"), systemImage: "sidebar.right")
            }
            .help(L10n.string("command.toggleInspector"))
            .disabled(model.showsSettings)
        }
    }
}

/// Sidebar navigation with the startup-disk capacity bar and FDA state.
struct SidebarView: View {
    let model: AppModel

    var body: some View {
        List(selection: Binding<AppSection?>(get: { model.section }, set: { if let s = $0 { model.section = s } })) {
            Section(L10n.string("sidebar.group")) {
                ForEach(AppSection.allCases) { section in
                    Label(section.title, systemImage: section.symbol)
                        .tag(section)
                }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            SidebarFooter(model: model)
        }
    }
}

private struct SidebarFooter: View {
    let model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var system: SystemStatusModel { model.system }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let volume = system.startupVolume {
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Image(systemName: "internaldrive")
                            .foregroundStyle(.secondary)
                        Text(volume.name)
                            .font(.system(size: 11, weight: .medium))
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Text(Format.percent(volume.usedFraction))
                            .font(.system(size: 11))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    CapacityBar(
                        fraction: volume.usedFraction,
                        impact: model.reclaimFlight.isBarShimmering ? model.reclaimFlight.activeImpact : nil
                    )
                    .background(CapacityBarAnchorView(coordinator: model.reclaimFlight))

                    if model.reclaimFlight.showsImpactBadge,
                        let impact = model.reclaimFlight.activeImpact
                    {
                        let key = impact.permanent
                            ? "sidebar.capacity.reclaimedPermanent"
                            : "sidebar.capacity.reclaimedTrash"
                        HStack(spacing: 4) {
                            Image(systemName: "sparkle")
                                .font(.system(size: 9, weight: .semibold))
                            Text(L10n.format(key, Format.bytes(impact.freedBytes)))
                                .font(.system(size: 10.5, weight: .medium))
                                .monospacedDigit()
                                .lineLimit(1)
                        }
                        .foregroundStyle(Color.accentColor)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                    } else {
                        Text(L10n.format("sidebar.capacity", Format.bytes(volume.usedBytes), Format.bytes(volume.availableBytes)))
                            .font(.system(size: 10.5))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .contentTransition(reduceMotion ? .identity : .numericText(value: Double(volume.availableBytes)))
                            .animation(reduceMotion ? nil : TesseraMotion.emphasized, value: volume.availableBytes)
                            .transition(.opacity)
                    }
                }
                .animation(reduceMotion ? nil : TesseraMotion.emphasized, value: model.reclaimFlight.showsImpactBadge)
            }
            HStack(spacing: 6) {
                Circle()
                    .fill(fdaColor)
                    .frame(width: 7, height: 7)
                Text(fdaText)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                if system.hasFullDiskAccess == false {
                    Button(L10n.string("fda.open")) { SystemStatusService.openFullDiskAccessSettings() }
                        .buttonStyle(.link)
                        .font(.system(size: 11))
                }
                Button {
                    if reduceMotion {
                        model.openSettings()
                    } else {
                        withAnimation(TesseraMotion.smooth) {
                            model.openSettings()
                        }
                    }
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(TactileButtonStyle(pressedScale: 0.90))
                .help(L10n.string("settings.title"))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private var fdaColor: Color {
        switch system.hasFullDiskAccess {
        case true?: .green
        case false?: .orange
        case nil: .secondary
        }
    }

    private var fdaText: String {
        switch system.hasFullDiskAccess {
        case true?: L10n.string("fda.granted")
        case false?: L10n.string("fda.missing")
        case nil: L10n.string("fda.checking")
        }
    }
}

/// Thin used/total bar; accent until 90 %, then orange.
/// Responds to `SpaceReclaimFlightCoordinator` impacts with a brief right-to-left
/// luminous shimmer wave and subtle damped height breath (0% idle CPU when quiet).
struct CapacityBar: View {
    let fraction: Double
    var impact: CapacityBarImpact? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let clamped = min(max(fraction, 0), 1)
        let baseTint: Color = fraction > 0.9 ? .orange : .accentColor

        if let impact, !reduceMotion {
            TimelineView(.animation(minimumInterval: 1.0 / 120.0)) { context in
                let elapsed = max(0, context.date.timeIntervalSince(impact.deliveredAt))
                barContent(clamped: clamped, baseTint: baseTint, impactElapsed: elapsed < 0.54 ? elapsed : nil)
            }
            .frame(height: 7)
        } else {
            barContent(clamped: clamped, baseTint: baseTint, impactElapsed: nil)
                .frame(height: 7)
        }
    }

    private func barContent(clamped: Double, baseTint: Color, impactElapsed: TimeInterval?) -> some View {
        // Subtle 1.1pt vertical breath over 0.24s as the fine dust pours in.
        let breath: CGFloat = {
            guard let t = impactElapsed, t < 0.24 else { return 0 }
            let phase = sin((t / 0.24) * .pi)
            return CGFloat(phase) * 1.1
        }()
        let barHeight = 5.0 + breath

        return GeometryReader { proxy in
            let fillWidth = max(3, proxy.size.width * clamped)
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.10))
                    .frame(height: barHeight)

                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(baseTint)
                        .frame(width: fillWidth, height: barHeight)
                        .animation(reduceMotion ? nil : TesseraMotion.emphasized, value: clamped)

                    if let t = impactElapsed, t < 0.50 {
                        let sweepP = t / 0.50
                        let eased = CubicArcSampler.easeOutSilk(sweepP)
                        let waveWidth = max(30, fillWidth * 0.44)
                        // Clean ice-silver light wave gliding right-to-left across the bar.
                        let xPos = fillWidth - CGFloat(eased) * (fillWidth + waveWidth)
                        let alpha = sin(sweepP * .pi) * 0.85

                        Capsule()
                            .fill(
                                LinearGradient(
                                    colors: [
                                        Color.white.opacity(0),
                                        Color(red: 0.49, green: 0.85, blue: 0.99).opacity(alpha * 0.55),
                                        Color.white.opacity(alpha),
                                        Color(red: 0.58, green: 0.77, blue: 0.99).opacity(alpha * 0.45),
                                        Color.white.opacity(0),
                                    ],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                )
                            )
                            .frame(width: waveWidth, height: barHeight)
                            .offset(x: xPos)
                            .frame(width: fillWidth, height: barHeight, alignment: .leading)
                            .clipShape(Capsule())
                    }
                }
            }
            .frame(maxHeight: .infinity, alignment: .center)
        }
    }
}

/// `NSSearchField` with live updates; takes focus when `focusRequest` changes (⌘F).
struct SearchField: NSViewRepresentable {
    let text: Binding<String>
    let placeholder: String
    let focusRequest: Int

    func makeCoordinator() -> SearchFieldCoordinator {
        SearchFieldCoordinator(text: text)
    }

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.delegate = context.coordinator
        field.sendsSearchStringImmediately = true
        field.sendsWholeSearchString = false
        field.controlSize = .regular
        field.focusRingType = .default
        context.coordinator.lastFocusRequest = focusRequest
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.text = text
        if field.stringValue != text.wrappedValue { field.stringValue = text.wrappedValue }
        if field.placeholderString != placeholder { field.placeholderString = placeholder }
        if context.coordinator.lastFocusRequest != focusRequest {
            context.coordinator.lastFocusRequest = focusRequest
            field.window?.makeFirstResponder(field)
        }
    }
}

@MainActor
final class SearchFieldCoordinator: NSObject, NSSearchFieldDelegate {
    var text: Binding<String>
    var lastFocusRequest = 0

    init(text: Binding<String>) {
        self.text = text
    }

    func controlTextDidChange(_ notification: Notification) {
        guard let field = notification.object as? NSSearchField else { return }
        text.wrappedValue = field.stringValue
    }
}

/// Aligns macOS 14-SDK split-view titlebar chrome on macOS 26/27 (hiding the
/// overhanging detail `NSTitlebarBackgroundView` via `titlebarAppearsTransparent`
/// so the sidebar/detail divider meets our flush SwiftUI `Divider()` with zero
/// horizontal offset) and ensures double-clicking empty titlebar space reliably
/// triggers macOS's configured window zoom/minimize action.
private struct WindowChromeConfigurator: NSViewRepresentable {
    let showsInspector: Bool
    let section: AppSection

    func makeNSView(context: Context) -> WindowChromeObserverView {
        WindowChromeObserverView()
    }

    func updateNSView(_ nsView: WindowChromeObserverView, context: Context) {
        nsView.scheduleConfigure()
    }
}

private final class WindowChromeObserverView: NSView {
    private nonisolated(unsafe) var doubleClickMonitor: Any?

    deinit {
        if let monitor = doubleClickMonitor {
            NSEvent.removeMonitor(monitor)
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            removeDoubleClickMonitor()
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            installDoubleClickMonitorIfNeeded()
            scheduleConfigure()
        } else {
            removeDoubleClickMonitor()
        }
    }

    func scheduleConfigure() {
        apply()
        DispatchQueue.main.async { [weak self] in
            self?.apply()
        }
    }

    private func apply() {
        guard let window else { return }
        if !window.titlebarAppearsTransparent {
            window.titlebarAppearsTransparent = true
        }
        if window.titlebarSeparatorStyle != .none {
            window.titlebarSeparatorStyle = .none
        }
        if let root = window.contentView {
            Self.disableSplitTitlebarSeparators(in: root)
        }
    }

    private func installDoubleClickMonitorIfNeeded() {
        guard doubleClickMonitor == nil else { return }
        doubleClickMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseUp) { [weak self] event in
            guard let self, self.handleTitlebarDoubleClickIfApplicable(event) else {
                return event
            }
            return nil
        }
    }

    private func removeDoubleClickMonitor() {
        if let monitor = doubleClickMonitor {
            NSEvent.removeMonitor(monitor)
            doubleClickMonitor = nil
        }
    }

    private func handleTitlebarDoubleClickIfApplicable(_ event: NSEvent) -> Bool {
        guard let window = self.window,
            event.window === window,
            event.clickCount == 2,
            !ModalKeyboardGate.isSettingsPresented,
            window.attachedSheet == nil
        else { return false }

        let location = event.locationInWindow
        let frameSize = window.frame.size
        guard location.x >= 0, location.x <= frameSize.width,
            location.y >= window.contentLayoutRect.maxY, location.y <= frameSize.height
        else { return false }

        // Never intercept double-clicks on buttons, search fields, editable text,
        // traffic-light widgets, or split-view resize dividers.
        if let hitView = window.contentView?.superview?.hitTest(location),
            Self.isInteractiveTitlebarHit(hitView)
        {
            return false
        }

        let action = UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") ?? "Maximize"
        switch action {
        case "None":
            return false
        case "Minimize":
            window.performMiniaturize(nil)
            return true
        default:
            window.performZoom(nil)
            return true
        }
    }

    private static func isInteractiveTitlebarHit(_ view: NSView) -> Bool {
        var current: NSView? = view
        while let v = current {
            let className = String(describing: type(of: v))
            if className.contains("TitlebarView") || className.contains("ThemeFrame") {
                return false
            }
            if v is NSTextView {
                return true
            }
            if let field = v as? NSTextField {
                if field.isEditable || field.isSelectable {
                    return true
                }
            } else if v is NSControl {
                return true
            }
            if className.contains("ThemeWidget")
                || className.contains("WidgetView")
                || className.contains("SplitDivider")
                || className.contains("ToolbarItemViewer")
                || className.contains("ToolbarPlatter")
            {
                return true
            }
            current = v.superview
        }
        return false
    }

    private static func disableSplitTitlebarSeparators(in view: NSView) {
        if let splitView = view as? NSSplitView,
            let controller = splitView.delegate as? NSSplitViewController
        {
            for item in controller.splitViewItems where item.titlebarSeparatorStyle != .none {
                item.titlebarSeparatorStyle = .none
            }
        }
        for subview in view.subviews {
            disableSplitTitlebarSeparators(in: subview)
        }
    }
}
