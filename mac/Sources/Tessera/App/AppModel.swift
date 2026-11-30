import AppKit
import CTesseraCore
import Observation

/// Top-level sections in the sidebar.
enum AppSection: String, CaseIterable, Identifiable, Sendable {
    case apps, space, permissions

    var id: String { rawValue }
    var title: String { L10n.string("section.\(rawValue)") }
    var symbol: String {
        switch self {
        case .apps: "square.grid.2x2"
        case .space: "rectangle.split.3x3"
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
    private(set) var startupVolume: VolumeSnapshot?
    private(set) var hasFullDiskAccess: Bool?

    /// Receives every probe result (the «Space» gate listens here).
    @ObservationIgnored var onFullDiskAccessChange: (@MainActor (Bool?) -> Void)?

    func refresh() {
        Task {
            let result = await Task.detached(priority: .utility) {
                (SystemStatusService.volume(), SystemStatusService.hasFullDiskAccess())
            }.value
            self.startupVolume = result.0
            if self.hasFullDiskAccess != result.1 { self.hasFullDiskAccess = result.1 }
            self.onFullDiskAccessChange?(result.1)
        }
    }

    /// Synchronously revokes cached Full Disk Access across all sections (e.g.
    /// right after `tccutil reset SystemPolicyAllFiles`) and schedules a live probe.
    func invalidateFullDiskAccess() {
        hasFullDiskAccess = false
        onFullDiskAccessChange?(false)
        refresh()
    }
}

/// The single source of interface state; each section owns a sub-model.
@MainActor
@Observable
final class AppModel {
    let abiVersion: UInt32
    let deviceName: String?

    var section: AppSection = .apps {
        didSet {
            if section == .space { space.activate() }
            if section == .permissions { permissions.activate() }
        }
    }

    var showsInspector = true

    var appearance: AppearanceMode {
        didSet {
            defaults.set(appearance.rawValue, forKey: Self.appearanceKey)
            appearance.apply()
        }
    }

    /// Bumped by ⌘F; the toolbar search field takes focus when it changes.
    private(set) var searchFocusRequest = 0

    let apps: AppsModel
    let maintenance: AppsMaintenanceModel
    let space: SpaceModel
    let permissions: PermissionsModel
    let system = SystemStatusModel()

    @ObservationIgnored let renderer: Renderer?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var started = false

    static let appearanceKey = "appearance.mode"

    init(defaults: UserDefaults = .standard) {
        let renderer = try? Renderer()
        self.defaults = defaults
        self.renderer = renderer
        self.abiVersion = ts_abi_version()
        self.deviceName = renderer?.device.name
        self.apps = AppsModel(defaults: defaults)
        self.maintenance = AppsMaintenanceModel()
        self.space = SpaceModel(defaults: defaults)
        self.permissions = PermissionsModel()
        self.appearance = AppearanceMode(rawValue: defaults.string(forKey: Self.appearanceKey) ?? "") ?? .system
        let space = self.space
        let apps = self.apps
        let maintenance = self.maintenance
        let permissions = self.permissions
        system.onFullDiskAccessChange = {
            space.updateFullDiskAccess($0)
            apps.updateFullDiskAccess($0)
            maintenance.updateFullDiskAccess($0)
            permissions.updateFullDiskAccess($0)
        }
        let provider: @MainActor () -> (records: [AppRecord], ready: Bool, generation: UInt64) = {
            (records: apps.records, ready: apps.lastScan != nil && !apps.isLoading, generation: apps.inventoryGeneration)
        }
        maintenance.installedAppsProvider = provider
        permissions.installedAppsProvider = provider
        permissions.onFullDiskAccessInvalidated = { [weak system] in
            system?.invalidateFullDiskAccess()
        }
        apps.onRecordsUpdated = {
            let ready = apps.lastScan != nil && !apps.isLoading
            maintenance.onInstalledAppsUpdated(ready: ready, generation: apps.inventoryGeneration)
            permissions.onInstalledAppsUpdated(ready: ready)
        }
        space.appSnapshotProvider = { (apps.records, apps.footprintsByAppPath) }
        space.onRequestAppsReload = { apps.reload() }
        apps.onFootprintsUpdated = {
            if space.viewMode == .byApp {
                space.refreshByApp()
            }
        }
    }

    /// Called once the window appears.
    func start() {
        guard !started else { return }
        started = true
        appearance.apply()
        apps.reload()
        system.refresh()
    }

    /// Search text of the current section.
    var searchText: String {
        get {
            switch section {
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

    /// Jumps from an application row to its footprint in the treemap.
    func showInSpace(path: String) {
        section = .space
        space.reveal(path: path)
    }
}
