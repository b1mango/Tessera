import AppKit
import Foundation
import Observation

/// Folder hierarchy view vs «Aggregated by App» view combining `.app` bundles
/// with their scattered Library data into unified blocks.
enum SpaceViewMode: String, CaseIterable, Identifiable, Sendable {
    case folders, byApp

    var id: String { rawValue }
    var title: String { L10n.string("space.viewMode.\(rawValue)") }
}

/// Where the «Space» section scans.
enum SpaceLocation: Equatable, Hashable, Sendable {
    case home, startupDisk, code, folder(String), demo

    static var homePath: String { FileManager.default.homeDirectoryForCurrentUser.path }
    static var codePath: String { homePath + "/code" }
    static var codeDirectoryExists: Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: codePath, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    var path: String? {
        switch self {
        case .home: Self.homePath
        case .startupDisk: "/"
        case .code: Self.codePath
        case .folder(let path): path
        case .demo: nil
        }
    }

    var title: String {
        switch self {
        case .home: L10n.string("space.location.home")
        case .startupDisk: L10n.string("space.location.startupDisk")
        case .code: L10n.string("space.location.code")
        case .folder(let path): FileManager.default.displayName(atPath: path)
        case .demo: L10n.string("space.location.demo")
        }
    }

    var storageValue: String {
        switch self {
        case .home: "home"
        case .startupDisk: "startupDisk"
        case .code: "code"
        case .demo: "demo"
        case .folder(let path): "folder:" + path
        }
    }

    init(storageValue: String?) {
        switch storageValue {
        case "startupDisk": self = .startupDisk
        case "code": self = .code
        case "demo": self = .demo
        case let value? where value.hasPrefix("folder:"): self = .folder(String(value.dropFirst(7)))
        default: self = .home
        }
    }
}

/// A node remembered across tree generations: ids may change between scan
/// snapshots, paths do not.
struct SpaceNodeRef: Equatable, Sendable {
    var id: UInt32
    var path: String?

    static let root = SpaceNodeRef(id: CoreTree.rootNode, path: nil)
}

struct SpaceCrumb: Identifiable, Equatable, Sendable {
    var id: UInt32
    var name: String
}

/// Everything the details tab shows for one node.
struct SpaceNodeDetail: Equatable, Sendable {
    var id: UInt32
    var name: String
    var path: String?
    var info: CoreNodeInfo
    var shareOfFocus: Double
    var shareOfParent: Double?
}

/// Snapshot metadata published by `SpaceModel` to downstream consumers (`CleanModel`).
struct SpaceTreeSnapshotState: Sendable {
    var tree: CoreTree?
    var isScanning: Bool
    var isAwaitingAccess: Bool
    var isFromCache: Bool
    var location: SpaceLocation
    var locationGeneration: UInt64
    var userInitiated: Bool
    var viewMode: SpaceViewMode = .folders
    var isIdleInitial = false
    var isPassiveWatchUpdate = false
}

/// Inputs of the space-check tab.
struct SpaceCheck: Equatable, Sendable {
    var scannedBytes: UInt64
    var logicalBytes: UInt64
    var files: UInt32
    var noPermissionDirectories: Int?
    var volume: VolumeSnapshot?
    var apfsSnapshots: [APFSLocalSnapshot]?
    var apfsSnapshotsFailed = false

    /// Used space on the volume that the scan does not cover.
    var unaccountedBytes: UInt64? {
        guard let volume else { return nil }
        return volume.usedBytes > scannedBytes ? volume.usedBytes - scannedBytes : 0
    }
}

/// One hit returned by full-tree search (`ts_tree_search`), bound to the
/// snapshot version that produced it so clicks never act on a stale node ID.
struct SpaceSearchResult: Identifiable, Equatable, Sendable {
    var id: UInt32
    var snapshotVersion: Int
    var name: String
    var path: String?
    var allocSize: UInt64
    var category: CoreCategory
    var isDirectory: Bool
}

/// One node marked for deletion in «Space» (stored by standardized path and
/// POSIX file identity so replacement before execution is detected).
struct SpaceMarkedItem: Identifiable, Equatable, Sendable {
    var id: String { path }
    var path: String
    var name: String
    var allocSize: UInt64
    var category: CoreCategory
    var isDirectory: Bool
    var mayRequireElevation: Bool
    var identity: FileIdentity?
}

/// State of the «Space» review sheet.
enum SpaceTrashPhase: Equatable, Sendable {
    case review
    case confirmingPermanent
    case confirmingStopRunning(permanent: Bool)
    case running(permanent: Bool)
    case finished(report: TrashBatchReport, permanent: Bool)
}

/// State of the «Space» section: scanning, cache, FSEvents refresh, focus,
/// selection, full-tree search, mark-to-delete queue and history.
/// Animation lives in `TreemapNSView`.
@MainActor
@Observable
final class SpaceModel {
    enum Phase: Equatable, Sendable {
        case idle, loadingCache, scanning, ready
        /// Waiting for Full Disk Access; nothing is read, so macOS shows no
        /// per-folder consent prompts. The view shows the one-time guide.
        case awaitingAccess
        /// An external volume being viewed or scanned was ejected/unmounted.
        case volumeDisconnected(String)
        case failed(String)
    }

    enum InspectorTab: String, CaseIterable, Identifiable, Sendable {
        case details, suggestions, check
        var id: String { rawValue }
        var title: String { L10n.string("space.tab.\(rawValue)") }
    }

    static let minSizePt: Float = 4
    static let maxDepthSetting = 9
    static let locationKey = "space.location"
    static let depthKey = "space.depthLimit"
    static let visualStyleKey = "space.visualStyle"

    private(set) var viewMode: SpaceViewMode = .folders
    private(set) var location: SpaceLocation
    private(set) var phase: Phase = .idle
    private(set) var progress: CoreScanProgress?
    private(set) var scanStartedAt: Date?
    private(set) var filesPerSecond: Double = 0
    /// Showing a cached snapshot that FSEvents replay keeps current.
    private(set) var isFromCache = false
    private(set) var cacheDate: Date?
    private(set) var lastRefresh: Date?
    /// Bumped whenever `tree` is replaced.
    private(set) var treeVersion = 0
    @ObservationIgnored private(set) var tree: CoreTree?

    private(set) var focus: UInt32 = CoreTree.rootNode
    private(set) var breadcrumb: [SpaceCrumb] = []
    private(set) var selected: UInt32?
    private(set) var selectedDetail: SpaceNodeDetail?
    private(set) var focusDetail: SpaceNodeDetail?
    private(set) var suggestions: [CoreSuggestion] = []
    private(set) var check: SpaceCheck?
    private(set) var backStack: [SpaceNodeRef] = []
    private(set) var forwardStack: [SpaceNodeRef] = []
    private(set) var resetZoomRequest = 0
    private(set) var externalVolumes: [URL] = []

    /// 0 shows every level; otherwise the number of levels below the focus.
    var depthLimit: Int {
        didSet { defaults.set(depthLimit, forKey: Self.depthKey) }
    }

    /// Smoked frosted glass (`.glass`) or original flat matte (`.classic`).
    var visualStyle: TreemapVisualStyle {
        didSet { defaults.set(visualStyle.rawValue, forKey: Self.visualStyleKey) }
    }

    var searchText = "" {
        didSet {
            if searchText != oldValue { scheduleSearch() }
        }
    }
    private(set) var searchResults: [SpaceSearchResult] = []
    private(set) var isSearching = false

    /// Items queued for deletion (`⌘⌫` or context menu), sorted largest first.
    private(set) var markedItems: [SpaceMarkedItem] = []
    private(set) var markedPaths: Set<String> = []
    /// Frozen snapshot of marked items being reviewed/executed in the sheet.
    private(set) var reviewItems: [SpaceMarkedItem] = []
    private(set) var runningReviewPaths: Set<String> = []
    private(set) var trashPhase: SpaceTrashPhase?

    var inspectorTab: InspectorTab = .details

    /// Last known Full Disk Access state, pushed by `SystemStatusModel`;
    /// `nil` until the first probe finishes.
    private(set) var fullDiskAccess: Bool?

    @ObservationIgnored var trashService: TrashService
    @ObservationIgnored var appSnapshotProvider: (@MainActor () -> (apps: [AppRecord], footprints: [String: AppFootprintSummary]))?
    @ObservationIgnored var onRequestAppsReload: (@MainActor () -> Void)?
    @ObservationIgnored var onTreeUpdated: (@MainActor (SpaceTreeSnapshotState) -> Void)?
    @ObservationIgnored private var volumeSubscription: ExternalVolumeMonitor.Subscription?
    /// Monotonic generation bumped on every location change, mode switch, or volume disconnect.
    @ObservationIgnored private(set) var locationGeneration: UInt64 = 0
    @ObservationIgnored private var currentLocationUserInitiated = false
    /// Device ID (`st_dev`) of the mounted volume for the active scan root, so ejecting an
    /// external disk or replacing it with another volume at the same path is reliably detected.
    @ObservationIgnored private var currentVolumeDeviceID: dev_t?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var focusRef = SpaceNodeRef.root
    @ObservationIgnored private var selectedRef: SpaceNodeRef?
    @ObservationIgnored private var pendingRevealPath: String?
    @ObservationIgnored private var session: CoreScanSession?
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var activeSearchInFlight = false
    @ObservationIgnored private var pendingSearchReschedule = false
    @ObservationIgnored private var watcher: CoreWatchThread?
    @ObservationIgnored private var watcherPaused = false
    @ObservationIgnored private var lastCacheSave: ContinuousClock.Instant?
    @ObservationIgnored private var watcherToken: UUID?
    @ObservationIgnored private var cacheSaveGeneration: UInt64 = 0
    /// Monotonic generation bumped only when `stopWork()` cancels active space
    /// loading/scanning/watching, so non-protected folder scans keep running smoothly
    /// across FDA state transitions while protected revocation drops stale async results.
    @ObservationIgnored private var workGeneration: UInt64 = 0
    /// Monotonic generation bumped on every effective FDA permission transition so
    /// in-flight destructive batches never continue across a revocation/re-grant cycle.
    @ObservationIgnored private var fdaEpoch: UInt64 = 0
    /// Whether the currently loaded/scanning location (including any symlink-resolved
    /// canonical root returned by Rust) lies inside or intersects a protected location.
    @ObservationIgnored private var currentRootRequiresFDA = false
    @ObservationIgnored private var activated = false

    init(defaults: UserDefaults = .standard, trashService: TrashService = TrashService()) {
        self.defaults = defaults
        self.trashService = trashService
        var location = SpaceLocation(storageValue: defaults.string(forKey: Self.locationKey))
        if location == .code, !SpaceLocation.codeDirectoryExists { location = .home }
        self.location = location
        let depth = defaults.object(forKey: Self.depthKey) as? Int ?? 0
        self.depthLimit = min(max(depth, 0), Self.maxDepthSetting)
        self.visualStyle =
            TreemapVisualStyle(rawValue: defaults.string(forKey: Self.visualStyleKey) ?? "") ?? .glass
        self.externalVolumes = ExternalVolumeMonitor.mounted()
        self.volumeSubscription = ExternalVolumeMonitor.Subscription { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleExternalVolumesChanged()
            }
        }
    }

    var isCurrentFocusEmptyDirectory: Bool {
        guard phase == .ready, viewMode == .folders, let detail = focusDetail else { return false }
        return detail.info.isDirectory && !detail.info.hasChildren
    }

    func refreshExternalVolumes() {
        externalVolumes = ExternalVolumeMonitor.mounted()
    }

    private func handleExternalVolumesChanged() {
        let mounted = ExternalVolumeMonitor.mounted()
        externalVolumes = mounted
        guard viewMode == .folders, case .folder(let path) = location else { return }
        guard ProtectedLocations.isSameOrInside(path, "/Volumes") else { return }
        let matchedMount = mounted.contains { ProtectedLocations.isSameOrInside(path, $0.path) }
        var liveStat = stat()
        let sameDevice: Bool
        if matchedMount, stat(path, &liveStat) == 0 {
            sameDevice = currentVolumeDeviceID.map { $0 == liveStat.st_dev } ?? true
        } else {
            sameDevice = false
        }
        if !sameDevice {
            locationGeneration &+= 1
            currentVolumeDeviceID = nil
            stopWork()
            resetNavigation()
            QuickLookService.shared.updateIfVisible(path: nil)
            tree = nil
            treeVersion += 1
            suggestions = []
            check = nil
            progress = nil
            phase = .volumeDisconnected(path)
            notifyTreeUpdated()
        }
    }

    func setWatcherPaused(_ paused: Bool) {
        watcherPaused = paused
        watcher?.setPaused(paused)
    }

    func triggerRefreshAfterExternalMutation() {
        if let watcher {
            watcher.triggerRefresh()
        } else if location != .demo, phase == .ready {
            rescan()
        }
    }

    var snapshotState: SpaceTreeSnapshotState {
        SpaceTreeSnapshotState(
            tree: tree,
            isScanning: isScanning,
            isAwaitingAccess: isAwaitingAccess,
            isFromCache: isFromCache,
            location: location,
            locationGeneration: locationGeneration,
            userInitiated: currentLocationUserInitiated,
            viewMode: viewMode,
            isIdleInitial: phase == .idle && locationGeneration == 0
        )
    }

    private func notifyTreeUpdated(passive: Bool = false) {
        var state = snapshotState
        state.isPassiveWatchUpdate = passive
        onTreeUpdated?(state)
    }

    var hasTree: Bool { treeVersion > 0 && tree != nil }
    var isScanning: Bool { phase == .scanning }
    var canGoBack: Bool { !backStack.isEmpty }
    var canGoForward: Bool { !forwardStack.isEmpty }
    var canGoUp: Bool { focus != CoreTree.rootNode }
    var layoutMaxDepth: UInt16 { UInt16(depthLimit) }
    var showsSearchResults: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && hasTree
    }
    var markedTotalBytes: UInt64 { markedItems.reduce(0) { $0 &+ $1.allocSize } }
    var reviewTotalBytes: UInt64 { reviewItems.reduce(0) { $0 &+ $1.allocSize } }
    var hasMarkedItems: Bool { !markedItems.isEmpty }
    var isPresentingTrashReview: Bool { trashPhase != nil }

    /// Loads the remembered location the first time the section opens.
    func activate() {
        guard !activated else { return }
        activated = true
        load(location, userInitiated: false)
    }

    // MARK: Full Disk Access gate

    /// Whether loading `location` must wait for Full Disk Access. The home
    /// folder and the startup disk contain Desktop, Documents, Downloads and
    /// Mail, so scanning them without it makes macOS prompt folder by folder.
    /// A remembered folder that lies inside OR is an ancestor of a guarded
    /// location (e.g. `~/Library`) is held back when restored automatically;
    /// a folder the user just picked is scanned.
    static func requiresFullDiskAccess(_ location: SpaceLocation, userInitiated: Bool) -> Bool {
        switch location {
        case .home, .startupDisk: true
        case .folder(let path): !userInitiated && ProtectedLocations.intersects(path)
        case .code: !userInitiated && ProtectedLocations.intersects(SpaceLocation.codePath)
        case .demo: false
        }
    }

    var isAwaitingAccess: Bool { phase == .awaitingAccess }

    /// True if `location` OR its resolved canonical scan root (e.g. a symlink such as
    /// `~/code -> ~/Documents` resolved by Rust's scanner) requires Full Disk Access.
    /// Always checks lexical policy and component-wise `canInspect` FIRST before any
    /// `realpath` call so auto-restore without FDA never probes protected directories.
    private static func locationOrCanonicalRequiresFDA(
        _ location: SpaceLocation,
        canonicalRoot: String?,
        home: String,
        allowRealpath: Bool = false
    ) -> Bool {
        if requiresFullDiskAccess(location, userInitiated: false) { return true }
        let scanPaths = LibraryScanPaths(home: home, hasFullDiskAccess: false)
        if let requested = location.path {
            if ProtectedLocations.intersects(requested, home: home) { return true }
            if !scanPaths.canInspect(requested, recursively: true) { return true }
            if allowRealpath,
                let resolved = CoreTree.strictCanonicalPath(requested),
                ProtectedLocations.intersects(resolved, home: home)
            {
                return true
            }
        }
        if let canonicalRoot, ProtectedLocations.intersects(canonicalRoot, home: home) {
            return true
        }
        return false
    }

    /// Receives each Full Disk Access probe. Once access appears while the
    /// guide is showing, the held-back location starts loading at once.
    /// Conversely, if access is revoked while protected data is displayed,
    /// scanning or watching, synchronously scrub the tree, inspector state,
    /// suggestions, Quick Look preview and protected marks, and bump `fdaEpoch`
    /// so in-flight background work can never repopulate stale protected data.
    func updateFullDiskAccess(_ granted: Bool?) {
        let previous = fullDiskAccess
        let wasGranted = previous == true
        let isNowGranted = granted == true
        if fullDiskAccess != granted { fullDiskAccess = granted }
        if wasGranted != isNowGranted { fdaEpoch &+= 1 }

        if granted == true {
            if phase == .awaitingAccess, viewMode == .folders {
                load(location)
            }
        } else if granted == false {
            if viewMode == .folders {
                let locationProtected =
                    currentRootRequiresFDA
                    || Self.locationOrCanonicalRequiresFDA(
                        location, canonicalRoot: tree?.rootPath, home: trashService.home)
                let hadVisibleProtectedState =
                    hasTree || selectedDetail != nil || focusDetail != nil || !suggestions.isEmpty || check != nil
                if locationProtected && (hadVisibleProtectedState || phase != .awaitingAccess) {
                    clearProtectedState()
                    if activated || phase != .idle || hadVisibleProtectedState {
                        phase = .awaitingAccess
                    }
                    notifyTreeUpdated()
                }
            } else if viewMode == .byApp, wasGranted {
                // Synchronously rebuild the aggregated by-app tree using already-scrubbed
                // footprints so protected Library children disappear immediately.
                refreshByApp()
            }
            scrubProtectedMarksIfNeeded()
        }
    }

    private func clearProtectedState() {
        stopWork()
        resetNavigation()
        QuickLookService.shared.updateIfVisible(path: nil)
        tree = nil
        treeVersion += 1
        suggestions = []
        check = nil
        progress = nil
        isFromCache = false
        cacheDate = nil
        lastRefresh = nil
        pendingRevealPath = nil
        currentRootRequiresFDA = false
    }

    private func scrubProtectedMarksIfNeeded() {
        let home = trashService.home
        let remaining = markedItems.filter { !ProtectedLocations.contains($0.path, home: home) }
        if remaining.count != markedItems.count {
            markedItems = remaining
            markedPaths = Set(remaining.map(\.path))
        }
        switch trashPhase {
        case .review, .confirmingPermanent, .confirmingStopRunning:
            let keptReview = reviewItems.filter { !ProtectedLocations.contains($0.path, home: home) }
            if keptReview.count != reviewItems.count {
                reviewItems = keptReview
                runningReviewPaths = runningReviewPaths.filter { !ProtectedLocations.contains($0, home: home) }
                if reviewItems.isEmpty {
                    trashPhase = nil
                    runningReviewPaths = []
                }
            }
        case .running:
            // Remove protected paths from visible running sheet items immediately;
            // `performTrash` also stops dispatching further items via `shouldContinue`
            // and filters protected paths before publishing `.finished`.
            reviewItems.removeAll { ProtectedLocations.contains($0.path, home: home) }
            runningReviewPaths = runningReviewPaths.filter { !ProtectedLocations.contains($0, home: home) }
        case .finished(let report, let permanent):
            let keptItems = report.items.filter { !ProtectedLocations.contains($0.path, home: home) }
            if keptItems.count != report.items.count {
                if keptItems.isEmpty && report.auditLogError == nil {
                    trashPhase = nil
                    reviewItems = []
                    runningReviewPaths = []
                } else {
                    trashPhase = .finished(
                        report: TrashBatchReport(items: keptItems, auditLogError: report.auditLogError),
                        permanent: permanent
                    )
                }
            }
        case nil:
            break
        }
    }

    // MARK: View Mode & By-App Aggregation

    func setViewMode(_ mode: SpaceViewMode) {
        guard viewMode != mode else { return }
        viewMode = mode
        switch mode {
        case .folders:
            // Restore the remembered location as non-user-initiated so FDA
            // gating is never bypassed by switching modes.
            load(location, userInitiated: false)
        case .byApp:
            refreshByApp()
        }
    }

    func refreshByApp() {
        activated = true
        locationGeneration &+= 1
        currentVolumeDeviceID = nil
        stopWork()
        viewMode = .byApp
        resetNavigation()
        QuickLookService.shared.updateIfVisible(path: nil)
        suggestions = []
        check = nil
        progress = nil
        isFromCache = false
        cacheDate = nil
        tree = nil
        treeVersion += 1
        defer { notifyTreeUpdated() }
        guard let snapshot = appSnapshotProvider?(),
            let built = Self.buildByAppTree(apps: snapshot.apps, footprints: snapshot.footprints)
        else {
            phase = .failed(L10n.string("space.byApp.empty"))
            return
        }
        install(built)
        phase = .ready
    }

    /// Builds a genuine Rust `CoreTree` where each top-level block represents
    /// one installed application combining its `.app` bundle and its high-confidence
    /// associated data directories. Shared/low-confidence items are excluded so
    /// shared directories are never double-counted across apps.
    nonisolated static func buildByAppTree(
        apps: [AppRecord],
        footprints: [String: AppFootprintSummary]
    ) -> CoreTree? {
        let nonSystem = apps.filter { !$0.isSystemLocation && $0.totalSizeBytes > 0 }
        guard !nonSystem.isEmpty,
            let builder = CoreTreeBuilder(rootPath: "/Applications", rootName: L10n.string("space.byApp.rootName"))
        else { return nil }

        var claimedPaths = Set<String>()
        var addedApps = 0
        for app in nonSystem.sorted(by: { $0.totalSizeBytes > $1.totalSizeBytes }) {
            let rawSeconds = app.modifiedDate?.timeIntervalSince1970 ?? 0
            let mtime: UInt32 =
                rawSeconds.isFinite && rawSeconds > 0
                ? UInt32(min(rawSeconds, Double(UInt32.max)))
                : 0
            // Aggregated group container is navigation-only (`realPath: nil`) so
            // marking/deletion only ever operates on real leaf items whose size
            // matches what will actually be trashed.
            guard let appNode = builder.addNode(
                parent: CoreTree.rootNode,
                name: app.name,
                allocSize: 0,
                logicalSize: 0,
                fileCount: 0,
                mtime: mtime,
                isDirectory: true,
                category: .application,
                cleanable: false,
                realPath: nil
            ) else { continue }

            let bundleName = app.url.lastPathComponent
            builder.addNode(
                parent: appNode,
                name: bundleName,
                allocSize: app.sizeBytes,
                logicalSize: app.sizeBytes,
                fileCount: 1,
                mtime: mtime,
                isDirectory: false,
                category: .application,
                cleanable: false,
                realPath: app.path
            )

            if let summary = footprints[app.path] {
                for item in summary.items where item.confidence == .high && item.sizeBytes > 0 {
                    let canonical = CoreTree.canonicalPath(item.path).lowercased()
                    guard claimedPaths.insert(canonical).inserted else { continue }
                    let (category, cleanable) = Self.category(for: item.kind)
                    builder.addNode(
                        parent: appNode,
                        name: "\(item.kind.title) · \(item.name)",
                        allocSize: item.sizeBytes,
                        logicalSize: item.sizeBytes,
                        fileCount: 1,
                        mtime: mtime,
                        isDirectory: false,
                        category: category,
                        cleanable: cleanable,
                        realPath: item.path
                    )
                }
            }
            addedApps += 1
        }
        guard addedApps > 0 else { return nil }
        return builder.finish()
    }

    private nonisolated static func category(for kind: LeftoverKind) -> (CoreCategory, Bool) {
        switch kind {
        case .caches, .logs, .httpStorages, .webKit, .cookies, .savedState:
            return (.cache, true)
        default:
            return (.application, false)
        }
    }

    // MARK: Loading

    /// Switches location: cached snapshot first, then FSEvents replay, or a
    /// fresh scan when no usable cache exists. Without Full Disk Access the
    /// guarded locations stop at `.awaitingAccess` and read nothing.
    func load(_ location: SpaceLocation, userInitiated: Bool = true) {
        activated = true
        locationGeneration &+= 1
        currentLocationUserInitiated = userInitiated
        stopWork()
        viewMode = .folders
        self.location = location
        if let rawPath = location.path {
            var st = stat()
            currentVolumeDeviceID = stat(rawPath, &st) == 0 ? st.st_dev : nil
        } else {
            currentVolumeDeviceID = nil
        }
        defaults.set(location.storageValue, forKey: Self.locationKey)
        resetNavigation()
        QuickLookService.shared.updateIfVisible(path: nil)
        tree = nil
        treeVersion += 1
        suggestions = []
        check = nil
        progress = nil
        isFromCache = false
        cacheDate = nil
        notifyTreeUpdated()
        currentRootRequiresFDA = Self.locationOrCanonicalRequiresFDA(
            location,
            canonicalRoot: nil,
            home: trashService.home,
            allowRealpath: fullDiskAccess == true
        )

        if fullDiskAccess != true,
            Self.requiresFullDiskAccess(location, userInitiated: userInitiated)
                || (!userInitiated && currentRootRequiresFDA)
        {
            phase = .awaitingAccess
            notifyTreeUpdated()
            return
        }

        guard let path = location.path else {
            if let demo = CoreTree.demo() {
                install(demo)
                phase = .ready
                finishTree(demo, persist: false, watch: false)
            } else {
                phase = .failed(L10n.string("status.coreUnavailable"))
            }
            return
        }

        phase = .loadingCache
        let cacheURL = ScanCache.url(forRoot: path)
        let workGen = workGeneration
        loadTask = Task {
            let cached = await Task.detached(priority: .userInitiated) { () -> CoreTree? in
                guard let tree = CoreTree.loadCache(from: cacheURL) else { return nil }
                let root = tree.rootPath.map(CoreTree.canonicalPath)
                return root == CoreTree.canonicalPath(path) ? tree : nil
            }.value
            guard !Task.isCancelled, self.workGeneration == workGen, self.location == location else { return }
            if let cached {
                self.isFromCache = true
                self.cacheDate = ScanCache.modificationDate(of: cacheURL)
                self.install(cached)
                self.phase = .ready
                self.finishTree(cached, persist: false)
                self.notifyTreeUpdated()
            } else {
                self.startScan()
            }
        }
    }

    /// Picks a folder with the open panel and scans it.
    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = L10n.string("space.location.choosePrompt")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        load(.folder(url.path))
    }

    /// Discards the snapshot and scans the current location again.
    func rescan() {
        if viewMode == .byApp {
            onRequestAppsReload?()
            refreshByApp()
            return
        }
        guard location != .demo else { return }
        if fullDiskAccess != true, Self.requiresFullDiskAccess(location, userInitiated: true) {
            load(location)
            return
        }
        stopWork()
        startScan()
    }

    func cancelScan() {
        session?.cancel()
    }

    private func startScan() {
        guard let path = location.path else { return }
        guard let session = CoreScanSession(path: path) else {
            phase = .failed(L10n.string("space.error.start"))
            return
        }
        self.session = session
        phase = .scanning
        scanStartedAt = Date()
        filesPerSecond = 0
        let location = self.location
        let workGen = self.workGeneration
        scanTask = Task {
            var lastGeneration: UInt64?
            while !Task.isCancelled, self.workGeneration == workGen {
                guard let peek = session.poll(includeSnapshot: false) else { break }
                self.updateProgress(peek.progress)
                let finished = peek.progress.isFinished
                if peek.progress.generation != lastGeneration || finished {
                    lastGeneration = peek.progress.generation
                    // Each generation is an immutable snapshot: the treemap grows as it scans.
                    if let snapshot = session.poll(includeSnapshot: true), let tree = snapshot.tree,
                        self.workGeneration == workGen, self.location == location
                    {
                        self.isFromCache = false
                        self.install(tree)
                    }
                }
                if finished {
                    guard self.workGeneration == workGen else { break }
                    self.finishScan(session: session, state: peek.progress.state)
                    break
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    private func updateProgress(_ progress: CoreScanProgress) {
        self.progress = progress
        if let start = scanStartedAt {
            let elapsed = Date().timeIntervalSince(start)
            if elapsed > 0.2 { filesPerSecond = Double(progress.files) / elapsed }
        }
    }

    private func finishScan(session: CoreScanSession, state: CoreScanProgress.State) {
        switch state {
        case .complete:
            phase = .ready
            lastRefresh = Date()
            notifyTreeUpdated()
            if let tree { finishTree(tree, persist: true) }
        case .failed:
            phase = .failed(session.errorMessage ?? L10n.string("space.error.generic"))
            notifyTreeUpdated()
        case .cancelled:
            phase = tree == nil ? .idle : .ready
            notifyTreeUpdated()
        case .running:
            break
        }
        self.session = nil
    }

    /// After a complete tree: rules, permission count, cache and FSEvents replay.
    private func finishTree(_ tree: CoreTree, persist: Bool, watch: Bool = true) {
        let rootPath = tree.rootPath
        if persist { lastCacheSave = .now }
        cacheSaveGeneration &+= 1
        let saveGen = cacheSaveGeneration
        let workGen = workGeneration
        let locGen = locationGeneration
        let clearEpoch = ScanCacheClearEpoch.current()
        Task {
            if persist, let rootPath, self.workGeneration == workGen {
                _ = await ScanCacheCoordinator.shared.saveIfLatest(
                    tree: tree, rootPath: rootPath, generation: saveGen, expectedClearEpoch: clearEpoch)
            }
            let result = await Task.detached(priority: .utility) { () -> ([CoreSuggestion], Int) in
                (tree.suggestions(), tree.noPermissionCount())
            }.value
            // Strictly bind derived metadata to the exact tree instance and work generation.
            guard self.workGeneration == workGen, self.tree === tree else { return }
            self.suggestions = result.0
            self.check?.noPermissionDirectories = result.1
            if persist, let rootPath { self.cacheDate = ScanCache.modificationDate(of: ScanCache.url(forRoot: rootPath)) }
        }
        // Snapshot queries are volume-scoped (not tied to one tree instance) so a concurrent
        // FSEvents refresh on the same volume does not discard the APFS snapshot list.
        if let rootPath, !ProtectedLocations.isSameOrInside(rootPath, "/Volumes") {
            Task {
                do {
                    let snapshots = try await APFSSnapshotService.list()
                    guard self.locationGeneration == locGen, self.workGeneration == workGen else { return }
                    self.check?.apfsSnapshots = snapshots
                    self.check?.apfsSnapshotsFailed = false
                } catch {
                    guard self.locationGeneration == locGen, self.workGeneration == workGen else { return }
                    self.check?.apfsSnapshotsFailed = true
                }
            }
        }
        guard watch, rootPath != nil, watcher == nil, location != .demo else { return }
        let token = UUID()
        watcherToken = token
        let watcher = CoreWatchThread(tree: tree) { [weak self] result, explicit in
            Task { @MainActor in
                guard let self, self.workGeneration == workGen, self.watcherToken == token else { return }
                switch result {
                case .updated(let next):
                    guard next.rootPath == self.tree?.rootPath else { return }
                    self.applyWatched(next, workGen: workGen, passive: !explicit)
                case .idle:
                    // Only explicit flushes report idle. History may still be replaying;
                    // don't publish stale post-Trash or cached state as a live snapshot.
                    self.rescan()
                case .error:
                    self.watcher = nil
                    self.watcherToken = nil
                    if explicit || self.isFromCache { self.rescan() }
                }
            }
        }
        self.watcher = watcher
        watcher.setPaused(watcherPaused)
        watcher.start()
    }

    private func applyWatched(_ next: CoreTree, workGen: UInt64, passive: Bool) {
        install(next)
        isFromCache = false
        lastRefresh = Date()
        notifyTreeUpdated(passive: passive)
        let rootPath = next.rootPath
        let now = ContinuousClock.now
        let shouldSave = !passive || (lastCacheSave.map { $0.duration(to: now) >= .seconds(120) } ?? true)
        if shouldSave {
            lastCacheSave = now
            cacheSaveGeneration &+= 1
        }
        let saveGen = cacheSaveGeneration
        let clearEpoch = ScanCacheClearEpoch.current()
        Task {
            if shouldSave, let rootPath, self.workGeneration == workGen {
                _ = await ScanCacheCoordinator.shared.saveIfLatest(
                    tree: next, rootPath: rootPath, generation: saveGen, expectedClearEpoch: clearEpoch)
            }
            let result = await Task.detached(priority: .utility) { () -> ([CoreSuggestion], Int) in
                (next.suggestions(), next.noPermissionCount())
            }.value
            guard self.workGeneration == workGen, self.tree === next else { return }
            self.suggestions = result.0
            self.check?.noPermissionDirectories = result.1
        }
    }

    private func stopWork() {
        workGeneration &+= 1
        lastCacheSave = nil
        loadTask?.cancel()
        loadTask = nil
        scanTask?.cancel()
        scanTask = nil
        searchTask?.cancel()
        searchTask = nil
        pendingSearchReschedule = false
        isSearching = false
        searchResults = []
        session?.cancel()
        session = nil
        watcher?.cancel()
        watcher = nil
        watcherToken = nil
    }

    /// Replaces the snapshot and re-resolves focus and selection by path.
    func install(_ tree: CoreTree) {
        if viewMode == .folders,
            Self.locationOrCanonicalRequiresFDA(location, canonicalRoot: tree.rootPath, home: trashService.home)
        {
            currentRootRequiresFDA = true
        }
        self.tree = tree
        treeVersion += 1
        // Drop previous snapshot's search hits immediately so stale node IDs cannot be clicked.
        if !searchResults.isEmpty { searchResults = [] }
        focus = resolve(focusRef, in: tree) ?? CoreTree.rootNode
        if focus == CoreTree.rootNode { focusRef = SpaceNodeRef(id: CoreTree.rootNode, path: tree.rootPath) }
        selected = selectedRef.flatMap { resolve($0, in: tree) }
        if let pending = pendingRevealPath, let node = tree.node(atPath: pending) {
            pendingRevealPath = nil
            reveal(node: node, recordHistory: false)
            scheduleSearch()
            return
        }
        refreshDerived()
        scheduleSearch()
    }

    private func resolve(_ ref: SpaceNodeRef, in tree: CoreTree) -> UInt32? {
        if let path = ref.path { return tree.node(atPath: path) }
        return tree.nodeInfo(ref.id) != nil ? ref.id : nil
    }

    private func reference(_ id: UInt32) -> SpaceNodeRef {
        SpaceNodeRef(id: id, path: tree?.nodePath(id))
    }

    private func resetNavigation() {
        focus = CoreTree.rootNode
        focusRef = .root
        selected = nil
        selectedRef = nil
        backStack = []
        forwardStack = []
        breadcrumb = []
        selectedDetail = nil
        focusDetail = nil
    }

    private func refreshDerived() {
        guard let tree else {
            breadcrumb = []
            selectedDetail = nil
            focusDetail = nil
            return
        }
        breadcrumb = tree.ancestry(of: focus).map { SpaceCrumb(id: $0, name: displayName(of: $0, in: tree)) }
        focusDetail = detail(for: focus)
        selectedDetail = selected.flatMap(detail(for:))
        if let root = tree.nodeInfo(CoreTree.rootNode) {
            let volume = tree.rootPath.flatMap { SystemStatusService.volume(containing: URL(fileURLWithPath: $0)) }
            check = SpaceCheck(
                scannedBytes: root.allocSize,
                logicalBytes: root.logicalSize,
                files: root.fileCount,
                noPermissionDirectories: check?.noPermissionDirectories,
                volume: volume ?? check?.volume,
                apfsSnapshots: check?.apfsSnapshots,
                apfsSnapshotsFailed: check?.apfsSnapshotsFailed ?? false
            )
        }
    }

    func displayName(of id: UInt32, in tree: CoreTree) -> String {
        if id == CoreTree.rootNode {
            if viewMode == .byApp { return L10n.string("space.byApp.rootName") }
            if location == .demo { return L10n.string("space.location.demo") }
            if let root = tree.rootPath {
                if root == SpaceLocation.homePath { return "~" }
                return root == "/" ? L10n.string("space.location.startupDisk") : (root as NSString).lastPathComponent
            }
        }
        return tree.nodeName(id) ?? "—"
    }

    func detail(for id: UInt32) -> SpaceNodeDetail? {
        guard let tree, let info = tree.nodeInfo(id) else { return nil }
        let focusSize = tree.nodeInfo(focus)?.allocSize ?? 0
        let parentSize = info.parent.flatMap { tree.nodeInfo($0)?.allocSize }
        return SpaceNodeDetail(
            id: id,
            name: displayName(of: id, in: tree),
            path: tree.nodePath(id),
            info: info,
            shareOfFocus: focusSize == 0 ? 0 : Double(info.allocSize) / Double(focusSize),
            shareOfParent: parentSize.map { $0 == 0 ? 0 : Double(info.allocSize) / Double($0) }
        )
    }

    // MARK: Navigation

    /// Focuses a directory; `recordHistory` adds the old focus to «back».
    func setFocus(_ id: UInt32, recordHistory: Bool = true) {
        guard let tree, id != focus, let info = tree.nodeInfo(id), info.isDirectory else { return }
        if recordHistory {
            backStack.append(focusRef)
            forwardStack.removeAll()
        }
        focus = id
        focusRef = reference(id)
        refreshDerived()
    }

    func canDrill(into id: UInt32) -> Bool {
        guard let info = tree?.nodeInfo(id) else { return false }
        return info.isDirectory && info.hasChildren && id != focus
    }

    func drill(into id: UInt32) {
        guard canDrill(into: id) else { return }
        setFocus(id)
    }

    func goUp() {
        guard let tree, let parent = tree.nodeInfo(focus)?.parent else { return }
        let previous = focus
        setFocus(parent)
        select(previous)
    }

    func goBack() {
        guard let tree, let ref = backStack.popLast(), let id = resolve(ref, in: tree) else { return }
        forwardStack.append(focusRef)
        focus = id
        focusRef = ref
        refreshDerived()
    }

    func goForward() {
        guard let tree, let ref = forwardStack.popLast(), let id = resolve(ref, in: tree) else { return }
        backStack.append(focusRef)
        focus = id
        focusRef = ref
        refreshDerived()
    }

    func goToRoot() {
        setFocus(CoreTree.rootNode)
    }

    func select(_ id: UInt32?) {
        guard id != selected else { return }
        selected = id
        selectedRef = id.map(reference)
        selectedDetail = id.flatMap(detail(for:))
        QuickLookService.shared.updateIfVisible(path: selectedDetail?.path)
    }

    func resetZoom() {
        resetZoomRequest &+= 1
    }

    /// Shows `node` inside its parent and selects it.
    func reveal(node: UInt32, recordHistory: Bool = true) {
        guard let tree, let info = tree.nodeInfo(node) else { return }
        let parent = info.parent ?? CoreTree.rootNode
        if parent != focus {
            if recordHistory {
                backStack.append(focusRef)
                forwardStack.removeAll()
            }
            focus = parent
            focusRef = reference(parent)
        }
        selected = node
        selectedRef = reference(node)
        inspectorTab = .details
        refreshDerived()
        QuickLookService.shared.updateIfVisible(path: selectedDetail?.path)
    }

    /// Safely resolves a node captured from an earlier snapshot (e.g. a search
    /// hit or context menu item). If the tree refreshed meanwhile, re-resolves
    /// by path; returns `nil` if the object no longer exists in the new tree.
    func resolveNode(id: UInt32, path: String?, expectedVersion: Int) -> UInt32? {
        guard let tree else { return nil }
        if expectedVersion == treeVersion {
            return tree.nodeInfo(id) != nil ? id : nil
        }
        guard let path else { return nil }
        return tree.node(atPath: path)
    }

    /// Reveals a full-tree search hit safely even if the tree snapshot changed.
    func reveal(searchResult: SpaceSearchResult) {
        guard let resolved = resolveNode(
            id: searchResult.id, path: searchResult.path, expectedVersion: searchResult.snapshotVersion)
        else { return }
        reveal(node: resolved)
    }

    /// Reveals an absolute path, scanning its parent folder when the current
    /// snapshot does not contain it.
    func reveal(path: String) {
        activated = true
        if let tree, let node = tree.node(atPath: path) {
            reveal(node: node)
            return
        }
        pendingRevealPath = path
        let parent = (path as NSString).deletingLastPathComponent
        if location.path.map(CoreTree.canonicalPath) != CoreTree.canonicalPath(parent) {
            load(.folder(parent))
        }
    }

    /// Opens the selected (or focused) node in Finder.
    func revealSelectionInFinder() {
        guard let path = (selectedDetail ?? focusDetail)?.path else { return }
        FinderService.reveal(path)
    }

    /// Toggles Quick Look for `node`, or the current selection when `nil`.
    func quickLook(node: UInt32? = nil) {
        let targetPath = node.flatMap { path(of: $0) } ?? (selectedDetail ?? focusDetail)?.path
        QuickLookService.shared.toggle(path: targetPath)
    }

    func path(of id: UInt32) -> String? {
        tree?.nodePath(id)
    }

    // MARK: Full-tree search

    func clearSearch() {
        searchText = ""
    }

    private func scheduleSearch() {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, tree != nil else {
            searchTask?.cancel()
            searchTask = nil
            pendingSearchReschedule = false
            isSearching = false
            searchResults = []
            return
        }
        isSearching = true
        // Coalesce overlapping requests so at most one detached full-tree walk runs at a time.
        if activeSearchInFlight {
            pendingSearchReschedule = true
            return
        }
        searchTask?.cancel()
        let workGen = workGeneration
        searchTask = Task {
            // Debounce rapid keystrokes and 100ms streaming snapshots before launching a walk.
            try? await Task.sleep(for: .milliseconds(80))
            guard !Task.isCancelled, self.workGeneration == workGen else { return }
            let liveQuery = self.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !liveQuery.isEmpty, let liveTree = self.tree else {
                self.isSearching = false
                self.searchResults = []
                return
            }
            let version = self.treeVersion
            self.activeSearchInFlight = true
            let hits = await Task.detached(priority: .userInitiated) { () -> [SpaceSearchResult] in
                let ids = liveTree.search(root: CoreTree.rootNode, query: liveQuery, limit: 80)
                var results: [SpaceSearchResult] = []
                results.reserveCapacity(ids.count)
                for id in ids {
                    if Task.isCancelled { return [] }
                    guard let info = liveTree.nodeInfo(id) else { continue }
                    results.append(
                        SpaceSearchResult(
                            id: id,
                            snapshotVersion: version,
                            name: liveTree.nodeName(id) ?? "—",
                            path: liveTree.nodePath(id),
                            allocSize: info.allocSize,
                            category: info.category,
                            isDirectory: info.isDirectory
                        ))
                }
                return results
            }.value
            self.activeSearchInFlight = false
            if self.pendingSearchReschedule {
                self.pendingSearchReschedule = false
                self.scheduleSearch()
                return
            }
            guard !Task.isCancelled, self.workGeneration == workGen, self.tree === liveTree, self.treeVersion == version else {
                return
            }
            self.searchResults = hits
            self.isSearching = false
        }
    }

    // MARK: Mark for deletion and Trash review

    enum MarkState: Equatable, Sendable {
        case unmarked, marked, coveredByAncestor
    }

    private static func standardized(_ path: String) -> String {
        URL(fileURLWithPath: path).standardized.path
    }

    func markState(forPath rawPath: String) -> MarkState {
        let path = Self.standardized(rawPath)
        if markedPaths.contains(path) { return .marked }
        if markedPaths.contains(where: { $0 != path && ProtectedLocations.isSameOrInside(path, $0) }) {
            return .coveredByAncestor
        }
        return .unmarked
    }

    func markState(for node: UInt32) -> MarkState {
        guard let rawPath = path(of: node) else { return .unmarked }
        return markState(forPath: rawPath)
    }

    func canMark(node: UInt32) -> Bool {
        guard tree?.isNamesLossy == false, location != .demo, let rawPath = path(of: node) else { return false }
        return trashService.rejection(for: URL(fileURLWithPath: rawPath), resolveLinks: false) == nil
    }

    /// Toggles deletion mark on `node`. Marking a parent replaces any marked
    /// descendants so bytes are never double-counted; a child whose ancestor is
    /// already marked stays covered rather than accidentally unmarking its parent.
    func toggleMark(node: UInt32) {
        guard let tree, !tree.isNamesLossy, let rawPath = tree.nodePath(node), let info = tree.nodeInfo(node) else { return }
        let path = Self.standardized(rawPath)
        if markedPaths.contains(path) {
            removeMark(path: path)
            return
        }
        guard canMark(node: node) else { return }
        if markState(forPath: path) == .coveredByAncestor { return }

        // Remove redundant descendants already covered by this new parent mark.
        markedItems.removeAll { ProtectedLocations.isSameOrInside($0.path, path) }
        let url = URL(fileURLWithPath: path)
        let item = SpaceMarkedItem(
            path: path,
            name: displayName(of: node, in: tree),
            allocSize: info.allocSize,
            category: info.category,
            isDirectory: info.isDirectory,
            mayRequireElevation: TrashService.mayRequireElevation(for: url),
            identity: FileIdentity.capture(atPath: path)
        )
        markedItems.append(item)
        markedItems.sort {
            if $0.allocSize != $1.allocSize { return $0.allocSize > $1.allocSize }
            return $0.path < $1.path
        }
        markedPaths = Set(markedItems.map(\.path))
    }

    /// Toggles mark on the currently selected block (⌘⌫).
    func toggleMarkSelection() {
        guard let selected else { return }
        toggleMark(node: selected)
    }

    func removeMark(path rawPath: String) {
        let path = Self.standardized(rawPath)
        markedItems.removeAll { $0.path == path }
        markedPaths.remove(path)
        if trashPhase == .review {
            reviewItems.removeAll { $0.path == path }
            if reviewItems.isEmpty { trashPhase = nil }
        }
    }

    func clearMarks() {
        markedItems.removeAll()
        markedPaths.removeAll()
        if trashPhase == .review || trashPhase == .confirmingPermanent {
            reviewItems.removeAll()
            trashPhase = nil
        }
    }

    /// Freezes the current marked items into `reviewItems` with their captured
    /// POSIX file identities (items that lacked a verified identity stay
    /// unverified and are rejected fail-closed by `TrashService`).
    func beginTrashReview() {
        guard tree?.isNamesLossy == false, !markedItems.isEmpty, trashPhase == nil else { return }
        reviewItems = markedItems
        trashPhase = .review
    }

    func requestPermanentDeleteConfirmation() {
        guard trashPhase == .review, !reviewItems.isEmpty else { return }
        trashPhase = .confirmingPermanent
    }

    func cancelPermanentDeleteConfirmation() {
        guard trashPhase == .confirmingPermanent else { return }
        trashPhase = .review
    }

    var runningReviewNames: [String] {
        reviewItems.filter { runningReviewPaths.contains($0.path) }.map(\.name)
    }

    func confirmTrash(permanent: Bool = false) {
        guard tree?.isNamesLossy == false else { return }
        switch trashPhase {
        case .review where !permanent, .confirmingPermanent where permanent:
            break
        default:
            return
        }
        let targets = reviewItems.filter { $0.identity != nil }.map {
            TrashTarget(url: URL(fileURLWithPath: $0.path), name: $0.name, bytes: $0.allocSize)
        }
        runningReviewPaths = TrashService.runningPaths(of: targets)
        if !runningReviewPaths.isEmpty {
            trashPhase = .confirmingStopRunning(permanent: permanent)
            return
        }
        Task { await performTrash(permanent: permanent, forceStopRunning: false) }
    }

    func confirmStopRunningAndTrash() {
        guard case .confirmingStopRunning(let permanent) = trashPhase else { return }
        Task { await performTrash(permanent: permanent, forceStopRunning: true) }
    }

    func cancelStopRunningConfirmation() {
        guard case .confirmingStopRunning(let permanent) = trashPhase else { return }
        trashPhase = permanent ? .confirmingPermanent : .review
    }

    func performTrash(permanent: Bool = false, forceStopRunning: Bool = false) async {
        guard tree?.isNamesLossy == false else { return }
        let frozen = reviewItems.isEmpty ? markedItems : reviewItems
        guard !frozen.isEmpty else { return }
        reviewItems = frozen
        trashPhase = .running(permanent: permanent)
        let batchEpoch = fdaEpoch
        let targets = frozen.map {
            TrashTarget(
                url: URL(fileURLWithPath: $0.path), name: $0.name, bytes: $0.allocSize,
                expectedIdentity: $0.identity)
        }
        let continueBatch: @MainActor () -> Bool = { [weak self] in
            guard let self else { return false }
            return self.tree?.isNamesLossy == false && self.fdaEpoch == batchEpoch
        }
        let report =
            permanent
            ? await trashService.permanentlyDeleteItems(
                targets, forceStopRunning: forceStopRunning, shouldContinue: continueBatch)
            : await trashService.trashItems(
                targets,
                requireIdentity: true,
                forceStopRunning: forceStopRunning,
                shouldContinue: continueBatch
            )
        let removed = Set(report.succeeded.map { Self.standardized($0.path) })
        if !removed.isEmpty {
            markedItems.removeAll { removed.contains($0.path) }
            markedPaths = Set(markedItems.map(\.path))
            reviewItems.removeAll { removed.contains($0.path) }
            if self.fdaEpoch == batchEpoch { triggerRefreshAfterExternalMutation() }
        }
        if self.fdaEpoch != batchEpoch {
            // FDA changed during execution: filter protected paths out of the UI sheet
            // (full ground-truth results remain in `operations.jsonl`).
            let home = trashService.home
            let filtered = report.items.filter { !ProtectedLocations.contains($0.path, home: home) }
            if filtered.isEmpty && report.auditLogError == nil {
                trashPhase = nil
                reviewItems = []
                runningReviewPaths = []
            } else {
                trashPhase = .finished(
                    report: TrashBatchReport(items: filtered, auditLogError: report.auditLogError),
                    permanent: permanent
                )
            }
            return
        }
        trashPhase = .finished(report: report, permanent: permanent)
    }

    func dismissTrashFlow() {
        if case .running = trashPhase { return }
        trashPhase = nil
        reviewItems = []
        runningReviewPaths = []
    }
}
