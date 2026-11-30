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
    let space: SpaceModel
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
        self.space = SpaceModel(defaults: defaults)
        self.appearance = AppearanceMode(rawValue: defaults.string(forKey: Self.appearanceKey) ?? "") ?? .system
        let space = self.space
        let apps = self.apps
        system.onFullDiskAccessChange = {
            space.updateFullDiskAccess($0)
            apps.updateFullDiskAccess($0)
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
            case .apps: apps.query.searchText
            case .space: space.searchText
            case .permissions: ""
            }
        }
        set {
            switch section {
            case .apps: apps.query.searchText = newValue
            case .space: space.searchText = newValue
            case .permissions: break
            }
        }
    }

    var searchPlaceholder: String {
        L10n.string(section == .space ? "search.placeholder.space" : "search.placeholder.apps")
    }

    func requestSearchFocus() {
        if section == .permissions { section = .apps }
        searchFocusRequest &+= 1
    }

    /// Jumps from an application row to its footprint in the treemap.
    func showInSpace(path: String) {
        section = .space
        space.reveal(path: path)
    }
}
