import AppKit
import Foundation
import Observation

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

/// Inputs of the space-check tab.
struct SpaceCheck: Equatable, Sendable {
    var scannedBytes: UInt64
    var logicalBytes: UInt64
    var files: UInt32
    var noPermissionDirectories: Int?
    var volume: VolumeSnapshot?

    /// Used space on the volume that the scan does not cover.
    var unaccountedBytes: UInt64? {
        guard let volume else { return nil }
        return volume.usedBytes > scannedBytes ? volume.usedBytes - scannedBytes : 0
    }
}

/// One hit returned by full-tree search (`ts_tree_search`).
struct SpaceSearchResult: Identifiable, Equatable, Sendable {
    var id: UInt32
    var name: String
    var path: String?
    var allocSize: UInt64
    var category: CoreCategory
    var isDirectory: Bool
}

/// One node marked for deletion in «Space» (stored by standardized path so it
/// survives tree snapshot refreshes).
struct SpaceMarkedItem: Identifiable, Equatable, Sendable {
    var id: String { path }
    var path: String
    var name: String
    var allocSize: UInt64
    var category: CoreCategory
    var isDirectory: Bool
    var mayRequireElevation: Bool
}

/// State of the «Space» review sheet.
enum SpaceTrashPhase: Equatable, Sendable {
    case review
    case confirmingPermanent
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

    /// 0 shows every level; otherwise the number of levels below the focus.
    var depthLimit: Int {
        didSet { defaults.set(depthLimit, forKey: Self.depthKey) }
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
    private(set) var trashPhase: SpaceTrashPhase?

    var inspectorTab: InspectorTab = .details

    /// Last known Full Disk Access state, pushed by `SystemStatusModel`;
    /// `nil` until the first probe finishes.
    private(set) var fullDiskAccess: Bool?

    @ObservationIgnored var trashService: TrashService
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var focusRef = SpaceNodeRef.root
    @ObservationIgnored private var selectedRef: SpaceNodeRef?
    @ObservationIgnored private var pendingRevealPath: String?
    @ObservationIgnored private var session: CoreScanSession?
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var watcher: CoreWatchThread?
    @ObservationIgnored private var activated = false

    init(defaults: UserDefaults = .standard, trashService: TrashService = TrashService()) {
        self.defaults = defaults
        self.trashService = trashService
        var location = SpaceLocation(storageValue: defaults.string(forKey: Self.locationKey))
        if location == .code, !SpaceLocation.codeDirectoryExists { location = .home }
        self.location = location
        let depth = defaults.object(forKey: Self.depthKey) as? Int ?? 0
        self.depthLimit = min(max(depth, 0), Self.maxDepthSetting)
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
    /// A remembered folder inside a guarded location is held back only when
    /// restored automatically; a folder the user just picked is scanned.
    static func requiresFullDiskAccess(_ location: SpaceLocation, userInitiated: Bool) -> Bool {
        switch location {
        case .home, .startupDisk: true
        case .folder(let path): !userInitiated && ProtectedLocations.contains(path)
        case .code: !userInitiated && ProtectedLocations.contains(SpaceLocation.codePath)
        case .demo: false
        }
    }

    var isAwaitingAccess: Bool { phase == .awaitingAccess }

    /// Receives each Full Disk Access probe. Once access appears while the
    /// guide is showing, the held-back location starts loading at once.
    func updateFullDiskAccess(_ granted: Bool?) {
        if fullDiskAccess != granted { fullDiskAccess = granted }
        if granted == true, phase == .awaitingAccess {
            load(location)
        }
    }

    // MARK: Loading

    /// Switches location: cached snapshot first, then FSEvents replay, or a
    /// fresh scan when no usable cache exists. Without Full Disk Access the
    /// guarded locations stop at `.awaitingAccess` and read nothing.
    func load(_ location: SpaceLocation, userInitiated: Bool = true) {
        activated = true
        stopWork()
        self.location = location
        defaults.set(location.storageValue, forKey: Self.locationKey)
        resetNavigation()
        tree = nil
        treeVersion += 1
        suggestions = []
        check = nil
        progress = nil
        isFromCache = false
        cacheDate = nil

        if fullDiskAccess != true, Self.requiresFullDiskAccess(location, userInitiated: userInitiated) {
            phase = .awaitingAccess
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
        loadTask = Task {
            let cached = await Task.detached(priority: .userInitiated) { () -> CoreTree? in
                guard let tree = CoreTree.loadCache(from: cacheURL) else { return nil }
                let root = tree.rootPath.map(CoreTree.canonicalPath)
                return root == CoreTree.canonicalPath(path) ? tree : nil
            }.value
            guard !Task.isCancelled, self.location == location else { return }
            if let cached {
                self.isFromCache = true
                self.cacheDate = ScanCache.modificationDate(of: cacheURL)
                self.install(cached)
                self.phase = .ready
                self.finishTree(cached, persist: false)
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
        isFromCache = false
        scanStartedAt = Date()
        filesPerSecond = 0
        let location = self.location
        scanTask = Task {
            var lastGeneration: UInt64?
            while !Task.isCancelled {
                guard let peek = session.poll(includeSnapshot: false) else { break }
                self.updateProgress(peek.progress)
                let finished = peek.progress.isFinished
                if peek.progress.generation != lastGeneration || finished {
                    lastGeneration = peek.progress.generation
                    // Each generation is an immutable snapshot: the treemap grows as it scans.
                    if let snapshot = session.poll(includeSnapshot: true), let tree = snapshot.tree,
                        self.location == location
                    {
                        self.install(tree)
                    }
                }
                if finished {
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
            if let tree { finishTree(tree, persist: true) }
        case .failed:
            phase = .failed(session.errorMessage ?? L10n.string("space.error.generic"))
        case .cancelled:
            phase = tree == nil ? .idle : .ready
        case .running:
            break
        }
        self.session = nil
    }

    /// After a complete tree: rules, permission count, cache and FSEvents replay.
    private func finishTree(_ tree: CoreTree, persist: Bool, watch: Bool = true) {
        let rootPath = tree.rootPath
        Task {
            let result = await Task.detached(priority: .utility) { () -> ([CoreSuggestion], Int) in
                if persist, let rootPath {
                    tree.saveCache(to: ScanCache.url(forRoot: rootPath))
                }
                return (tree.suggestions(), tree.noPermissionCount())
            }.value
            guard self.tree === tree || self.tree?.rootPath == rootPath else { return }
            self.suggestions = result.0
            self.check?.noPermissionDirectories = result.1
            if persist, let rootPath { self.cacheDate = ScanCache.modificationDate(of: ScanCache.url(forRoot: rootPath)) }
        }
        guard watch, rootPath != nil, watcher == nil, location != .demo else { return }
        let watcher = CoreWatchThread(tree: tree) { next in
            Task { @MainActor in self.applyWatched(next) }
        }
        self.watcher = watcher
        watcher.start()
    }

    private func applyWatched(_ next: CoreTree) {
        guard watcher != nil, next.rootPath == tree?.rootPath else { return }
        install(next)
        lastRefresh = Date()
        let rootPath = next.rootPath
        Task {
            let result = await Task.detached(priority: .utility) { () -> ([CoreSuggestion], Int) in
                if let rootPath { next.saveCache(to: ScanCache.url(forRoot: rootPath)) }
                return (next.suggestions(), next.noPermissionCount())
            }.value
            guard self.tree === next else { return }
            self.suggestions = result.0
            self.check?.noPermissionDirectories = result.1
        }
    }

    private func stopWork() {
        loadTask?.cancel()
        loadTask = nil
        scanTask?.cancel()
        scanTask = nil
        searchTask?.cancel()
        searchTask = nil
        isSearching = false
        searchResults = []
        session?.cancel()
        session = nil
        watcher?.cancel()
        watcher = nil
    }

    /// Replaces the snapshot and re-resolves focus and selection by path.
    func install(_ tree: CoreTree) {
        self.tree = tree
        treeVersion += 1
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
                volume: volume ?? check?.volume
            )
        }
    }

    func displayName(of id: UInt32, in tree: CoreTree) -> String {
        if id == CoreTree.rootNode {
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
        searchTask?.cancel()
        searchTask = nil
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, let tree else {
            isSearching = false
            searchResults = []
            return
        }
        isSearching = true
        searchTask = Task {
            let hits = await Task.detached(priority: .userInitiated) { () -> [SpaceSearchResult] in
                let ids = tree.search(root: CoreTree.rootNode, query: query, limit: 80)
                var results: [SpaceSearchResult] = []
                results.reserveCapacity(ids.count)
                for id in ids {
                    if Task.isCancelled { return [] }
                    guard let info = tree.nodeInfo(id) else { continue }
                    results.append(
                        SpaceSearchResult(
                            id: id,
                            name: tree.nodeName(id) ?? "—",
                            path: tree.nodePath(id),
                            allocSize: info.allocSize,
                            category: info.category,
                            isDirectory: info.isDirectory
                        ))
                }
                return results
            }.value
            guard !Task.isCancelled, self.tree === tree else { return }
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
        guard location != .demo, let rawPath = path(of: node) else { return false }
        return trashService.rejection(for: URL(fileURLWithPath: rawPath), resolveLinks: false) == nil
    }

    /// Toggles deletion mark on `node`. Marking a parent replaces any marked
    /// descendants so bytes are never double-counted; a child whose ancestor is
    /// already marked stays covered rather than accidentally unmarking its parent.
    func toggleMark(node: UInt32) {
        guard let tree, let rawPath = tree.nodePath(node), let info = tree.nodeInfo(node) else { return }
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
            mayRequireElevation: TrashService.mayRequireElevation(for: url)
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
        if markedItems.isEmpty, trashPhase == .review || trashPhase == .confirmingPermanent {
            trashPhase = nil
        }
    }

    func clearMarks() {
        markedItems.removeAll()
        markedPaths.removeAll()
        if trashPhase == .review || trashPhase == .confirmingPermanent {
            trashPhase = nil
        }
    }

    func beginTrashReview() {
        guard !markedItems.isEmpty else { return }
        trashPhase = .review
    }

    func requestPermanentDeleteConfirmation() {
        guard trashPhase == .review, !markedItems.isEmpty else { return }
        trashPhase = .confirmingPermanent
    }

    func cancelPermanentDeleteConfirmation() {
        guard trashPhase == .confirmingPermanent else { return }
        trashPhase = .review
    }

    func confirmTrash(permanent: Bool = false) {
        switch trashPhase {
        case .review where !permanent, .confirmingPermanent where permanent:
            break
        default:
            return
        }
        Task { await performTrash(permanent: permanent) }
    }

    func performTrash(permanent: Bool = false) async {
        guard !markedItems.isEmpty else { return }
        trashPhase = .running(permanent: permanent)
        let targets = markedItems.map {
            TrashTarget(url: URL(fileURLWithPath: $0.path), name: $0.name, bytes: $0.allocSize)
        }
        let report =
            permanent
            ? await trashService.permanentlyDeleteItems(targets)
            : await trashService.trashItems(targets)
        let removed = Set(report.succeeded.map { Self.standardized($0.path) })
        if !removed.isEmpty {
            markedItems.removeAll { removed.contains($0.path) }
            markedPaths = Set(markedItems.map(\.path))
            if let watcher {
                watcher.triggerRefresh()
            } else if location != .demo, phase == .ready {
                rescan()
            }
        }
        trashPhase = .finished(report: report, permanent: permanent)
    }

    func dismissTrashFlow() {
        if case .running = trashPhase { return }
        trashPhase = nil
    }
}
