import AppKit
import CTesseraCore
import Observation

/// Top-level tabs inside the centered Settings modal.
enum SettingsTab: String, CaseIterable, Identifiable, Sendable {
    case rules, exclusions, general, about

    var id: String { rawValue }
    var title: String { L10n.string("settings.tab.\(rawValue)") }
    var symbol: String {
        switch self {
        case .rules: "slider.horizontal.3"
        case .exclusions: "hand.raised"
        case .general: "gearshape"
        case .about: "info.circle"
        }
    }
}

/// Top-level sections in the sidebar.
enum AppSection: String, CaseIterable, Identifiable, Sendable {
    case clean, space, apps, permissions

    var id: String { rawValue }
    var title: String { L10n.string("section.\(rawValue)") }
    var symbol: String {
        switch self {
        case .clean: "externaldrive.badge.minus"
        case .space: "rectangle.split.3x3"
        case .apps: "square.grid.2x2"
        case .permissions: "lock.shield"
        }
    }
}

/// Follow the system, or force one appearance.
enum AppearanceMode: String, CaseIterable, Identifiable, Sendable {
    case system, dark, light

    var id: String { rawValue }
    var title: String { L10n.string("appearance.\(rawValue)") }

    @MainActor
    func apply() {
        switch self {
        case .system: NSApp?.appearance = nil
        case .dark: NSApp?.appearance = NSAppearance(named: .darkAqua)
        case .light: NSApp?.appearance = NSAppearance(named: .aqua)
        }
    }
}

/// Startup-disk capacity and Full Disk Access, refreshed on activation (the
/// root view refreshes on `NSApplication.didBecomeActiveNotification`, so
/// returning from System Settings re-checks access without a click).
@MainActor
@Observable
final class SystemStatusModel {
    let bundleDrag = BundleDragSelection(bundle: SystemStatusService.applicationBundleURL)
    private(set) var startupVolume: VolumeSnapshot?
    private(set) var hasFullDiskAccess: Bool?

    /// Receives every probe result (the «Space» gate listens here).
    @ObservationIgnored var onFullDiskAccessChange: (@MainActor (Bool?) -> Void)?
    @ObservationIgnored var volumeProvider: @Sendable () -> VolumeSnapshot? = { SystemStatusService.volume() }
    @ObservationIgnored var fdaProbeProvider: @Sendable () -> Bool = { SystemStatusService.hasFullDiskAccess() }
    @ObservationIgnored private var probeGeneration: UInt64 = 0
    @ObservationIgnored private var refreshTask: Task<Void, Never>?

    @discardableResult
    func refresh() -> Task<Void, Never> {
        refreshTask?.cancel()
        probeGeneration &+= 1
        let generation = probeGeneration
        let volumeProvider = self.volumeProvider
        let fdaProbeProvider = self.fdaProbeProvider
        let task = Task {
            let result = await Task.detached(priority: .utility) {
                (volumeProvider(), fdaProbeProvider())
            }.value
            guard !Task.isCancelled, self.probeGeneration == generation else { return }
            self.startupVolume = result.0
            if self.hasFullDiskAccess != result.1 { self.hasFullDiskAccess = result.1 }
            self.onFullDiskAccessChange?(result.1)
        }
        refreshTask = task
        return task
    }

    /// Synchronously invalidates every in-flight probe, revokes cached Full Disk
    /// Access across all sections (e.g. right after `tccutil reset SystemPolicyAllFiles`),
    /// and schedules a fresh live probe at a newer monotonic generation.
    func invalidateFullDiskAccess() {
        refreshTask?.cancel()
        refreshTask = nil
        probeGeneration &+= 1
        hasFullDiskAccess = false
        onFullDiskAccessChange?(false)
        _ = refresh()
    }
}

/// The single source of interface state; each section owns a sub-model.
@MainActor
@Observable
final class AppModel {
    let abiVersion: UInt32
    var deviceName: String? { renderer?.device.name }
    private var isAppActive = false

    var section: AppSection = .clean {
        didSet {
            space.setWatcherPaused(section != .space || !isAppActive)
            if section == .clean { clean.activate() }
            if section == .space { space.activate() }
            if section == .permissions { permissions.activate() }
        }
    }

    var showsInspector = true
    var showsSettings = false
    var settingsTab: SettingsTab = .rules
    private(set) var updateStatus: UpdateCheckStatus = .idle

    @ObservationIgnored var updateCheckService = UpdateCheckService()
    @ObservationIgnored private var updateCheckTask: Task<Void, Never>?

    var appearance: AppearanceMode {
        didSet {
            defaults.set(appearance.rawValue, forKey: Self.appearanceKey)
            appearance.apply()
        }
    }

    /// Bumped by ⌘F; the toolbar search field takes focus when it changes.
    private(set) var searchFocusRequest = 0

    let clean: CleanModel
    let apps: AppsModel
    let maintenance: AppsMaintenanceModel
    let space: SpaceModel
    let permissions: PermissionsModel
    let system = SystemStatusModel()
    let reclaimFlight = SpaceReclaimFlightCoordinator()

    @ObservationIgnored private var cachedRenderer: Renderer?
    @ObservationIgnored private var initializedRenderer = false
    var renderer: Renderer? {
        if !initializedRenderer {
            initializedRenderer = true
            cachedRenderer = try? Renderer()
        }
        return cachedRenderer
    }
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var started = false

    static let appearanceKey = "appearance.mode"

    init(
        defaults: UserDefaults = .standard,
        clean: CleanModel? = nil,
        apps: AppsModel? = nil,
        maintenance: AppsMaintenanceModel? = nil,
        space: SpaceModel? = nil,
        permissions: PermissionsModel? = nil
    ) {
        self.defaults = defaults
        self.abiVersion = ts_abi_version()
        self.clean = clean ?? CleanModel()
        self.apps = apps ?? AppsModel(defaults: defaults)
        self.maintenance = maintenance ?? AppsMaintenanceModel()
        self.space = space ?? SpaceModel(defaults: defaults)
        self.permissions = permissions ?? PermissionsModel()
        self.appearance = AppearanceMode(rawValue: defaults.string(forKey: Self.appearanceKey) ?? "") ?? .system
        self.space.setWatcherPaused(true)
        let clean = self.clean
        let space = self.space
        let apps = self.apps
        let maintenance = self.maintenance
        let permissions = self.permissions
        let system = self.system
        let reclaimFlight = self.reclaimFlight
        reclaimFlight.usedFractionProvider = { [weak system] in
            system?.startupVolume?.usedFraction ?? 0.55
        }
        reclaimFlight.onImpact = { [weak system] in
            _ = system?.refresh()
        }
        apps.onSpaceReclaimed = { [weak reclaimFlight] bytes, permanent in
            reclaimFlight?.trigger(freedBytes: bytes, permanent: permanent)
        }
        clean.onSpaceReclaimed = { [weak reclaimFlight] bytes, permanent in
            reclaimFlight?.trigger(freedBytes: bytes, permanent: permanent)
        }
        system.onFullDiskAccessChange = { [weak apps, weak maintenance, weak permissions, weak space, weak clean] granted in
            apps?.updateFullDiskAccess(granted)
            maintenance?.updateFullDiskAccess(granted)
            permissions?.updateFullDiskAccess(granted)
            space?.updateFullDiskAccess(granted)
            clean?.updateFullDiskAccess(granted)
        }
        let provider: @MainActor () -> (records: [AppRecord], ready: Bool, generation: UInt64) = { [weak apps] in
            guard let apps else { return ([], false, 0) }
            return (apps.records, apps.lastScan != nil && !apps.isLoading, apps.inventoryGeneration)
        }
        maintenance.installedAppsProvider = provider
        permissions.installedAppsProvider = provider
        permissions.onFullDiskAccessInvalidated = { [weak system] in system?.invalidateFullDiskAccess() }
        apps.onRecordsUpdated = { [weak apps, weak maintenance, weak permissions, weak clean] in
            guard let apps else { return }
            let ready = apps.lastScan != nil && !apps.isLoading
            maintenance?.onInstalledAppsUpdated(ready: ready, generation: apps.inventoryGeneration)
            permissions?.onInstalledAppsUpdated(ready: ready)
            if ready { clean?.onSupplementalDataUpdated() }
        }
        maintenance.onOrphansUpdated = { [weak clean] in clean?.onSupplementalDataUpdated() }
        space.appSnapshotProvider = { [weak apps] in (apps?.records ?? [], apps?.footprintsByAppPath ?? [:]) }
        space.onRequestAppsReload = { [weak apps] in apps?.reload() }
        space.onTreeUpdated = { [weak clean] state in clean?.onSpaceTreeUpdated(state) }
        clean.treeProvider = { [weak space] in space?.snapshotState }
        clean.installedAppsProvider = { [weak apps] in apps?.records ?? [] }
        clean.orphansProvider = { [weak maintenance] in maintenance?.orphanReport.items ?? [] }
        clean.onRequestSpaceScan = { [weak space] location in space?.load(location, userInitiated: true) }
        clean.onRequestRescan = { [weak space] in space?.rescan() }
        clean.onTriggerSpaceRefresh = { [weak space] in space?.triggerRefreshAfterExternalMutation() }
        clean.onRefreshSystemStatus = { [weak system] in _ = system?.refresh() }
        clean.onRequestOrphansScan = { [weak maintenance] in maintenance?.scanOrphans() }
        apps.onFootprintsUpdated = { [weak space] in
            if space?.viewMode == .byApp { space?.refreshByApp() }
        }
    }

    func setAppActive(_ active: Bool) {
        isAppActive = active
        space.setWatcherPaused(section != .space || !active)
    }

    /// Called once the window appears. Probes Full Disk Access first (fast single
    /// `openat` check) so `apps.reload()` runs ONCE with the real FDA state instead
    /// of scanning once with `nil`/`false` and immediately restarting on `true`.
    func start() {
        guard !started else { return }
        started = true
        setAppActive(NSApp?.isActive == true)
        appearance.apply()
        let initialProbe = system.refresh()
        Task {
            await initialProbe.value
            if self.apps.lastScan == nil && !self.apps.isLoading {
                self.apps.reload()
            }
            if self.section == .clean {
                self.clean.activate()
            }
        }
    }

    /// Search text of the current section.
    var searchText: String {
        get {
            switch section {
            case .clean: clean.searchText
            case .apps:
                switch maintenance.activeTab {
                case .installed: apps.query.searchText
                case .orphans: maintenance.orphanSearchText
                case .startup: maintenance.startupSearchText
                }
            case .space: space.searchText
            case .permissions: permissions.searchText
            }
        }
        set {
            switch section {
            case .clean: clean.searchText = newValue
            case .apps:
                switch maintenance.activeTab {
                case .installed: apps.query.searchText = newValue
                case .orphans: maintenance.orphanSearchText = newValue
                case .startup: maintenance.startupSearchText = newValue
                }
            case .space: space.searchText = newValue
            case .permissions: permissions.searchText = newValue
            }
        }
    }

    var searchPlaceholder: String {
        switch section {
        case .clean:
            L10n.string("search.placeholder.clean")
        case .apps:
            switch maintenance.activeTab {
            case .installed: L10n.string("search.placeholder.apps")
            case .orphans: L10n.string("search.placeholder.orphans")
            case .startup: L10n.string("search.placeholder.startup")
            }
        case .space:
            L10n.string("search.placeholder.space")
        case .permissions:
            L10n.string("search.placeholder.permissions")
        }
    }

    func requestSearchFocus() {
        searchFocusRequest &+= 1
    }

    func openSettings(_ tab: SettingsTab? = nil) {
        if let tab { settingsTab = tab }
        showsSettings = true
        Task { await clean.loadExclusionsIfNeeded() }
        clean.refreshScanCacheSize()
        _ = system.refresh()
    }

    func closeSettings() {
        showsSettings = false
    }

    /// Runs an on-demand GitHub Releases version check (only when clicked by the user).
    func checkForUpdates(currentVersion: String? = nil) {
        guard updateStatus != .checking else { return }
        let version = currentVersion
            ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
            ?? "0.0.1"
        updateCheckTask?.cancel()
        updateStatus = .checking
        let service = updateCheckService
        updateCheckTask = Task { [weak self] in
            let result = await service.check(currentVersion: version)
            guard !Task.isCancelled, let self else { return }
            self.updateStatus = result
        }
    }

    /// Jumps from an application row to its footprint in the treemap.
    func showInSpace(path: String) {
        section = .space
        space.reveal(path: path)
    }
}
