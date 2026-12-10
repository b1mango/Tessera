import AppKit
import Foundation
import Observation

/// Review → (optional stop-running alert) → run → result of a batch uninstall.
enum AppTrashPhase: Equatable, Sendable {
    case review
    case confirmingStopRunning
    case running
    case finished(TrashBatchReport)
}

/// State of the «Apps» section: the inventory, FDA-respecting background
/// real-footprint enrichment, query, columns, selection and M5 complete uninstall.
@MainActor
@Observable
final class AppsModel {
    private(set) var records: [AppRecord] = []
    /// Records after search, filter and sort; the table's data source.
    private(set) var visibleRecords: [AppRecord] = []
    /// Bumped whenever `visibleRecords` changes so the table reloads once.
    private(set) var listVersion = 0
    /// Monotonic generation bumped on every inventory reload start and completion.
    private(set) var inventoryGeneration: UInt64 = 0
    private(set) var isLoading = false
    private(set) var isEnrichingFootprint = false
    private(set) var loadProgress: (done: Int, total: Int) = (0, 0)
    private(set) var lastScan: Date?
    private(set) var summary = AppInventorySummary()
    private(set) var visibleSummary = AppInventorySummary()

    /// Paths ticked in the checkbox column (independent of row selection).
    private(set) var checkedPaths: Set<String> = []

    /// Cached per-app associated data footprints, keyed by `AppRecord.path`.
    private(set) var footprintsByAppPath: [String: AppFootprintSummary] = [:]

    /// Last known Full Disk Access state, pushed by `SystemStatusModel`.
    private(set) var fullDiskAccess: Bool?

    /// Uninstall review flow; `nil` when the review sheet is closed.
    private(set) var trashPhase: AppTrashPhase?
    /// Applications listed in the review sheet, frozen when it opens.
    private(set) var trashCandidates: [AppRecord] = []
    /// Candidates running when the review opened; they are asked to quit first.
    private(set) var runningCandidatePaths: Set<String> = []
    /// True while scanning leftovers & `.pkg` receipts for `trashCandidates`.
    private(set) var isScanningPlans = false
    /// Per-app uninstall plans (leftovers, receipts, cask token, bundled uninstaller).
    private(set) var uninstallPlans: [AppUninstallPlan] = []
    /// Flattened deduplicated leftover items across all `uninstallPlans`.
    private(set) var planLeftovers: [AppLeftoverItem] = []
    /// Leftover paths currently checked for removal (defaults to `.high` only).
    private(set) var selectedLeftoverPaths: Set<String> = []
    /// App paths opted into `brew uninstall --cask` instead of Finder Trash.
    private(set) var brewCaskSelectedAppPaths: Set<String> = []
    /// Whether to run `pkgutil --forget` for trashed `.pkg` receipts.
    var forgetPkgReceipts = true
    /// Whether to run `tccutil reset All <bundleID>` BEFORE trashing eligible apps
    /// (enabled by default so uninstalled apps don't leave unremovable TCC rows behind;
    /// skipped automatically if another copy of the app remains installed).
    var resetTCCBeforeUninstall = true
    /// Optional status feedback after launching a bundled uninstaller.
    private(set) var bundledUninstallerResult: CommandActionResult?
    /// Disclosure flags for the simplified uninstall sheet (stored on `@Observable`
    /// instead of `@State` for CLT toolchain compatibility).
    var leftoverDetailsExpanded = false
    var maybeRelatedExpanded = false
    var advancedOptionsExpanded = true
    var resultDetailsExpanded = false

    /// Additional command results from the most recent uninstall execution.
    private(set) var lastTCCResetResults: [CommandActionResult] = []
    private(set) var lastCaskResults: [CommandActionResult] = []
    private(set) var lastPkgForgetResults: [CommandActionResult] = []

    var query = AppQuery() {
        didSet { if query != oldValue { refilter() } }
    }

    var selectedID: String?

    var columns: AppColumnSettings {
        didSet { columns.save(to: defaults) }
    }

    var includeSystemApps: Bool {
        didSet {
            guard includeSystemApps != oldValue else { return }
            defaults.set(includeSystemApps, forKey: Self.includeSystemKey)
            reload()
        }
    }

    @ObservationIgnored var onFootprintsUpdated: (@MainActor () -> Void)?
    @ObservationIgnored var onRecordsUpdated: (@MainActor () -> Void)?
    @ObservationIgnored var onSpaceReclaimed: (@MainActor (UInt64, Bool) -> Void)?

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let service = AppInventoryService()
    @ObservationIgnored private let inventoryRoots: [URL]?
    @ObservationIgnored let trashService: TrashService
    @ObservationIgnored let leftoverService: AppLeftoverService
    @ObservationIgnored let uninstallService: AppUninstallService
    @ObservationIgnored let tccResetService: TCCResetService
    @ObservationIgnored let registeredApplicationURLsProvider: @Sendable (String) -> [URL]
    @ObservationIgnored let mountedVolumeRootsProvider: @Sendable () -> Set<String>?
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var footprintTask: Task<Void, Never>?
    @ObservationIgnored private var planTask: Task<Void, Never>?
    /// Monotonic generation bumped on every FDA state transition so in-flight
    /// background scans/plans from an earlier permission epoch are discarded.
    @ObservationIgnored private var fdaEpoch: UInt64 = 0
    @ObservationIgnored private var icons: [String: NSImage] = [:]
    @ObservationIgnored private var trashCandidateIdentities: [String: FileIdentity] = [:]
    @ObservationIgnored private var trashCandidateCanonicalPaths: [String: String] = [:]
    @ObservationIgnored private var leftoverIdentities: [String: FileIdentity] = [:]
    @ObservationIgnored private var leftoverOwners: [String: Set<String>] = [:]
    @ObservationIgnored private var bundledUninstallerIdentities: [String: (appURL: URL, identity: FileIdentity)] = [:]
    /// Maps each command result ID (`tccutil`, `brew`, `pkgutil`) to its owning candidate `.app` paths
    /// so FDA revocation scrubs protected command output from visible sheets while keeping audit logs intact.
    @ObservationIgnored private var commandResultOwnerPaths: [String: Set<String>] = [:]

    static let includeSystemKey = "apps.includeSystem"

    // MARK: Temporary Test-App Virtual Uninstall Fixture
    // Active ONLY when running `方寸-测试.app` (never in release builds or unit tests
    // unless opted in), so uninstall UI & flight animations can be tested repeatedly
    // without deleting any real application or touching the filesystem.
    nonisolated static let virtualTestAppPath = "/__tessera_virtual_demo__/方寸动效测试.app"
    nonisolated static let virtualTestCachePath = "/__tessera_virtual_demo__/Library/Caches/com.b1mango.tessera.uninstall-demo"
    nonisolated static let virtualTestPrefsPath = "/__tessera_virtual_demo__/Library/Preferences/com.b1mango.tessera.uninstall-demo.plist"

    nonisolated static var isTestAppBundle: Bool {
        Bundle.main.bundleURL.lastPathComponent.contains("测试")
    }

    nonisolated static func isVirtualTestPath(_ path: String) -> Bool {
        path == virtualTestAppPath
            || path == virtualTestCachePath
            || path == virtualTestPrefsPath
    }

    nonisolated static func makeVirtualTestRecord() -> AppRecord {
        AppRecord(
            path: virtualTestAppPath,
            name: "方寸 · 动效测试项（临时）",
            sizeBytes: 1_280_000_000,
            version: "1.0 (Test)",
            bundleID: "com.b1mango.tessera.uninstall-demo",
            minOS: "14.0",
            publisher: "方寸测试（安全模拟，不删真实文件）",
            certificate: "Tessera Virtual Demo",
            signingKind: .developerID,
            teamID: "TESSERADEMO",
            installDate: Date(),
            modifiedDate: Date(),
            lastUsedDate: Date(),
            installSource: .manual,
            architecture: .appleSilicon,
            isSystemLocation: false,
            associatedBytes: 252_000_000,
            associatedCount: 2
        )
    }

    nonisolated static func makeVirtualTestPlan(for app: AppRecord) -> AppUninstallPlan {
        let leftovers = [
            AppLeftoverItem(
                path: virtualTestCachePath,
                name: "com.b1mango.tessera.uninstall-demo",
                sizeBytes: 240_000_000,
                confidence: .high,
                kind: .caches,
                reasonKey: "leftover.reason.bundleID",
                reasonDetail: app.bundleID,
                requiresAdmin: false
            ),
            AppLeftoverItem(
                path: virtualTestPrefsPath,
                name: "com.b1mango.tessera.uninstall-demo.plist",
                sizeBytes: 12_000_000,
                confidence: .high,
                kind: .preferences,
                reasonKey: "leftover.reason.bundleID",
                reasonDetail: app.bundleID,
                requiresAdmin: false
            ),
        ]
        return AppUninstallPlan(
            app: app,
            leftovers: leftovers,
            pkgReceiptIDs: [],
            caskToken: nil,
            caskPrefix: nil,
            bundledUninstallerPath: nil,
            matchedZapRule: false
        )
    }

    @ObservationIgnored private let includeVirtualTestApp: Bool

    init(
        defaults: UserDefaults = .standard,
        inventoryRoots: [URL]? = nil,
        trashService: TrashService = TrashService(),
        leftoverService: AppLeftoverService = AppLeftoverService(),
        uninstallService: AppUninstallService? = nil,
        tccResetService: TCCResetService? = nil,
        registeredApplicationURLsProvider: @escaping @Sendable (String) -> [URL] = AppOrphanService.registeredApplicationURLs,
        mountedVolumeRootsProvider: @escaping @Sendable () -> Set<String>? = TCCAuditService.currentMountedVolumeRoots,
        fullDiskAccess: Bool? = nil,
        includeVirtualTestApp: Bool = AppsModel.isTestAppBundle
    ) {
        self.defaults = defaults
        self.inventoryRoots = inventoryRoots
        self.trashService = trashService
        self.leftoverService = leftoverService
        let resolvedUninstall = uninstallService ?? AppUninstallService(trashService: trashService)
        self.uninstallService = resolvedUninstall
        self.tccResetService = tccResetService ?? TCCResetService(log: trashService.log, runner: resolvedUninstall.runner)
        self.registeredApplicationURLsProvider = registeredApplicationURLsProvider
        self.mountedVolumeRootsProvider = mountedVolumeRootsProvider
        self.fullDiskAccess = fullDiskAccess
        self.includeVirtualTestApp = includeVirtualTestApp
        self.columns = AppColumnSettings.load(from: defaults)
        self.includeSystemApps = defaults.bool(forKey: Self.includeSystemKey)
    }

    var selectedRecord: AppRecord? {
        guard let selectedID else { return nil }
        return records.first { $0.id == selectedID }
    }

    private var effectiveLeftoverService: AppLeftoverService {
        var scanner = leftoverService
        // When FDA has been probed (or defaults to false while unknown), never
        // bypass FDA gating during background scans or review planning.
        scanner.hasFullDiskAccess = (fullDiskAccess == true) && leftoverService.hasFullDiskAccess
        return scanner
    }

    /// Receives Full Disk Access probe updates from `SystemStatusModel`.
    /// Only bumps `fdaEpoch` and restarts work on real effective-permission
    /// transitions (`false/nil -> true` or `true -> false`), never on `nil -> false`
    /// or repeated `false -> false`, so startup scans never stall and user review
    /// selections are never wiped.
    func updateFullDiskAccess(_ granted: Bool?) {
        let previous = fullDiskAccess
        guard previous != granted else { return }
        let wasGranted = previous == true
        let isNowGranted = granted == true
        fullDiskAccess = granted
        guard wasGranted != isNowGranted else { return }

        fdaEpoch &+= 1
        let wasLoading = isLoading
        if isNowGranted {
            if wasLoading {
                reload()
            } else if !records.isEmpty {
                enrichFootprints(for: records)
            }
        } else {
            loadTask?.cancel()
            loadTask = nil
            isLoading = false
            footprintTask?.cancel()
            footprintTask = nil
            isEnrichingFootprint = false
            if !footprintsByAppPath.isEmpty {
                footprintsByAppPath = [:]
                let cleared = records.map { rec -> AppRecord in
                    var copy = rec
                    copy.associatedBytes = 0
                    copy.associatedCount = 0
                    return copy
                }
                install(cleared)
                // Synchronously notify «Space» by-app view so protected Library children disappear immediately.
                onFootprintsUpdated?()
            }
            if wasLoading {
                reload()
            } else if !records.isEmpty {
                enrichFootprints(for: records)
            }
            if trashPhase == .review || trashPhase == .confirmingStopRunning {
                trashPhase = .review
                rebuildPlansForCurrentCandidates()
            } else if trashPhase == .running {
                scrubVisibleTrashStateForRevokedFDA()
            } else if case .finished(let report) = trashPhase {
                scrubFinishedTrashStateForRevokedFDA(report: report)
            }
        }
    }

    private func scrubVisibleTrashStateForRevokedFDA() {
        let restrictedPaths = LibraryScanPaths(home: trashService.home, hasFullDiskAccess: false)
        trashCandidates.removeAll { !restrictedPaths.canInspect($0.path, recursively: false) }
        let visibleAppPaths = Set(trashCandidates.map(\.path))
        uninstallPlans.removeAll { !visibleAppPaths.contains($0.app.path) }
        brewCaskSelectedAppPaths = brewCaskSelectedAppPaths.filter { visibleAppPaths.contains($0) }
        runningCandidatePaths = runningCandidatePaths.filter { visibleAppPaths.contains($0) }
        planLeftovers.removeAll { item in
            let owners = leftoverOwners[item.path] ?? []
            let allOwnersVisible = !owners.isEmpty && owners.isSubset(of: visibleAppPaths)
            return !allOwnersVisible || !restrictedPaths.canInspect(item.path, recursively: true)
        }
        let visibleLeftoverPaths = Set(planLeftovers.map(\.path))
        selectedLeftoverPaths = selectedLeftoverPaths.filter { visibleLeftoverPaths.contains($0) }
    }

    private func commandResultVisibleWithoutFDA(
        _ result: CommandActionResult,
        restrictedPaths: LibraryScanPaths
    ) -> Bool {
        guard let owners = commandResultOwnerPaths[result.id], !owners.isEmpty else { return false }
        return owners.allSatisfy { restrictedPaths.canInspect($0, recursively: false) }
    }

    private func scrubFinishedTrashStateForRevokedFDA(report: TrashBatchReport) {
        let restrictedPaths = LibraryScanPaths(home: trashService.home, hasFullDiskAccess: false)
        scrubVisibleTrashStateForRevokedFDA()
        let visibleAppPaths = Set(trashCandidates.map(\.path))
        lastTCCResetResults.removeAll { !commandResultVisibleWithoutFDA($0, restrictedPaths: restrictedPaths) }
        lastCaskResults.removeAll { !commandResultVisibleWithoutFDA($0, restrictedPaths: restrictedPaths) }
        lastPkgForgetResults.removeAll { !commandResultVisibleWithoutFDA($0, restrictedPaths: restrictedPaths) }
        let keptItems = report.items.filter { item in
            guard restrictedPaths.canInspect(item.path, recursively: true) else { return false }
            if let owners = leftoverOwners[item.path] {
                return !owners.isEmpty && owners.isSubset(of: visibleAppPaths)
            }
            return true
        }
        if keptItems.isEmpty && lastTCCResetResults.isEmpty && lastCaskResults.isEmpty
            && lastPkgForgetResults.isEmpty && report.auditLogError == nil
        {
            trashPhase = nil
            dismissTrashFlow()
        } else {
            trashPhase = .finished(TrashBatchReport(items: keptItems, auditLogError: report.auditLogError))
        }
    }

    private func recordSkippedCommandAudit(
        _ result: inout CommandActionResult,
        action: String,
        target: String,
        status: String,
        auditLogError: inout String?
    ) {
        do {
            try trashService.log.append(
                OperationLogEntry(
                    timestamp: TrashService.timestamp(),
                    operationID: result.id,
                    phase: "result",
                    action: action,
                    path: target,
                    bytes: 0,
                    result: status,
                    error: result.error
                ))
        } catch {
            let detail = error.localizedDescription
            result.auditLogError = detail
            if auditLogError == nil { auditLogError = detail }
        }
    }

    /// Rescans the application folders in the background, then enriches each
    /// third-party app with its real associated data footprint (respecting FDA).
    func reload() {
        loadTask?.cancel()
        footprintTask?.cancel()
        inventoryGeneration &+= 1
        isLoading = true
        isEnrichingFootprint = false
        loadProgress = (0, 0)
        onRecordsUpdated?()
        let epoch = fdaEpoch
        let options = AppInventoryService.Options(
            includeSystem: includeSystemApps,
            roots: inventoryRoots,
            hasFullDiskAccess: fullDiskAccess ?? false
        )
        let service = self.service
        let gen = inventoryGeneration
        let progress: @Sendable (Int, Int) -> Void = { done, total in
            Task { @MainActor in
                guard self.inventoryGeneration == gen, self.fdaEpoch == epoch else { return }
                self.loadProgress = (done, total)
            }
        }
        // Structured child task (NOT Task.detached) so cancelling `loadTask`
        // immediately propagates cancellation into `service.scan`.
        loadTask = Task {
            let records = await withTaskGroup(of: [AppRecord]?.self) { group in
                group.addTask(priority: .userInitiated) {
                    guard !Task.isCancelled else { return nil }
                    return await service.scan(options: options, progress: progress)
                }
                for await result in group {
                    return result
                }
                return nil
            }
            guard !Task.isCancelled, self.fdaEpoch == epoch, let records else { return }
            self.install(records)
            self.lastScan = Date()
            self.isLoading = false
            self.inventoryGeneration &+= 1
            self.onRecordsUpdated?()
            self.enrichFootprints(for: records)
        }
    }

    /// Computes associated data sizes in the background so the initial table
    /// stays fast while converging to real disk footprint.
    private func enrichFootprints(for snapshot: [AppRecord]) {
        footprintTask?.cancel()
        let targets = snapshot.filter { !$0.isSystemLocation && !Self.isVirtualTestPath($0.path) }
        guard !targets.isEmpty else {
            isEnrichingFootprint = false
            onFootprintsUpdated?()
            return
        }
        isEnrichingFootprint = true
        let epoch = fdaEpoch
        let scanner = effectiveLeftoverService
        let allApps = snapshot
        footprintTask = Task {
            // Use structured child concurrency (NOT Task.detached) so cancelling
            // `footprintTask` propagates immediately to every worker task!
            let updates = await withTaskGroup(of: (String, AppFootprintSummary)?.self) { group in
                var iterator = targets.makeIterator()
                var results: [String: AppFootprintSummary] = [:]
                results.reserveCapacity(targets.count)
                for _ in 0..<2 {
                    guard let app = iterator.next() else { break }
                    group.addTask(priority: .utility) {
                        guard !Task.isCancelled else { return nil }
                        return (app.path, scanner.scanFootprint(for: app, allApps: allApps))
                    }
                }
                for await pair in group {
                    if Task.isCancelled {
                        group.cancelAll()
                        break
                    }
                    if let (path, summary) = pair {
                        results[path] = summary
                    }
                    if let next = iterator.next() {
                        group.addTask(priority: .utility) {
                            guard !Task.isCancelled else { return nil }
                            return (next.path, scanner.scanFootprint(for: next, allApps: allApps))
                        }
                    }
                }
                return results
            }
            guard !Task.isCancelled, self.fdaEpoch == epoch else { return }
            self.applyFootprints(updates)
            self.isEnrichingFootprint = false
            self.onFootprintsUpdated?()
        }
    }

    func applyFootprints(_ updates: [String: AppFootprintSummary]) {
        footprintsByAppPath.merge(updates) { _, new in new }
        var updated = records
        var changed = false
        for index in updated.indices {
            if let summary = updates[updated[index].path] {
                updated[index].associatedBytes = summary.associatedBytes
                updated[index].associatedCount = summary.associatedCount
                changed = true
            }
        }
        if changed {
            install(updated)
        }
    }

    /// Replaces the inventory; checks of vanished apps are dropped.
    func install(_ incomingRecords: [AppRecord]) {
        var records = incomingRecords
        if includeVirtualTestApp && !records.contains(where: { $0.path == Self.virtualTestAppPath }) {
            records.insert(Self.makeVirtualTestRecord(), at: 0)
        }
        let previous = Dictionary(self.records.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        let unchanged = Set(records.compactMap { record -> String? in
            guard let old = previous[record.path], old.version == record.version,
                old.modifiedDate == record.modifiedDate else { return nil }
            return record.path
        })
        icons = icons.filter { unchanged.contains($0.key) }
        self.records = records
        summary = AppInventorySummary(records)
        let present = Set(records.map(\.path))
        footprintsByAppPath = footprintsByAppPath.filter { present.contains($0.key) }
        let kept = checkedPaths.intersection(present)
        if kept != checkedPaths { checkedPaths = kept }
        refilter()
    }

    func setSort(_ column: AppColumn, ascending: Bool) {
        query.sortColumn = column
        query.ascending = ascending
    }

    func setColumn(_ column: AppColumn, visible: Bool) {
        columns.setVisible(column, visible)
    }

    func resetColumns() {
        columns = AppColumnSettings()
    }

    /// Cache one eager Retina bitmap per app so the original icon representations can be released.
    func icon(for record: AppRecord) -> NSImage {
        if let icon = icons[record.path] { return icon }
        let source: NSImage
        if Self.isVirtualTestPath(record.path) {
            source = NSApp?.applicationIconImage
                ?? NSImage(systemSymbolName: "sparkles", accessibilityDescription: nil)
                ?? NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath)
        } else {
            source = NSWorkspace.shared.icon(forFile: record.path)
        }
        let size = NSSize(width: 48, height: 48)
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 96, pixelsHigh: 96,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { return source }
        rep.size = size
        guard let context = NSGraphicsContext(bitmapImageRep: rep) else { return source }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.imageInterpolation = .high
        source.draw(in: NSRect(origin: .zero, size: size), from: .zero, operation: .copy, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        let icon = NSImage(size: size)
        icon.addRepresentation(rep)
        icons[record.path] = icon
        return icon
    }

    private func refilter() {
        var filtered = query.apply(records)
        if includeVirtualTestApp,
            let demoIdx = filtered.firstIndex(where: { $0.path == Self.virtualTestAppPath }),
            demoIdx > 0
        {
            let demo = filtered.remove(at: demoIdx)
            filtered.insert(demo, at: 0)
        }
        visibleRecords = filtered
        visibleSummary = AppInventorySummary(visibleRecords)
        listVersion &+= 1
    }

    // MARK: Checked rows

    /// Apple system apps, protected paths and Tessera itself cannot be ticked.
    func canCheck(_ record: AppRecord) -> Bool {
        if Self.isVirtualTestPath(record.path) { return true }
        return !record.isSystemLocation && !record.path.hasPrefix("/System/")
            && trashService.rejection(for: record.url, resolveLinks: false) == nil
    }

    func isChecked(_ record: AppRecord) -> Bool { checkedPaths.contains(record.path) }

    func setChecked(_ record: AppRecord, _ checked: Bool) {
        if checked {
            guard canCheck(record) else { return }
            checkedPaths.insert(record.path)
        } else {
            checkedPaths.remove(record.path)
        }
    }

    func toggleChecked(_ record: AppRecord) {
        setChecked(record, !isChecked(record))
    }

    /// Ticks every deletable row that the current search and filter show.
    func checkAllVisible() {
        checkedPaths.formUnion(visibleRecords.filter(canCheck).map(\.path))
    }

    func uncheckAll() {
        if !checkedPaths.isEmpty { checkedPaths = [] }
    }

    /// Visible deletable rows, for the «select all» button state.
    var checkableVisibleCount: Int { visibleRecords.lazy.filter(canCheck).count }

    /// Checked applications, largest real footprint first.
    var checkedApps: [AppRecord] {
        records.filter { checkedPaths.contains($0.path) }.sorted { $0.totalSizeBytes > $1.totalSizeBytes }
    }

    var checkedTotalBytes: UInt64 {
        records.reduce(0) { checkedPaths.contains($1.path) ? $0 &+ $1.totalSizeBytes : $0 }
    }

    // MARK: Uninstall review & execution

    /// Opens the uninstall review sheet for all checked applications.
    func beginTrashReview() {
        openUninstallReview(for: checkedApps)
    }

    /// Opens the uninstall review sheet for one specific application (e.g. from
    /// inspector button or table context menu).
    func beginUninstall(for record: AppRecord) {
        guard canCheck(record) else { return }
        openUninstallReview(for: [record])
    }

    private func openUninstallReview(for candidates: [AppRecord]) {
        guard !candidates.isEmpty, trashPhase == nil else { return }
        planTask?.cancel()
        trashCandidates = candidates
        var identities: [String: FileIdentity] = [:]
        var canonicalPaths: [String: String] = [:]
        for record in candidates {
            if let id = FileIdentity.capture(atPath: record.path) {
                identities[record.path] = id
                // Use strict `realpath` resolution so failed canonicalization NEVER disguises
                // an unverified path as a matching lexical string.
                if !id.isSymlink, let canonical = CoreTree.strictCanonicalPath(record.path) {
                    canonicalPaths[record.path] = canonical
                }
            }
        }
        trashCandidateIdentities = identities
        trashCandidateCanonicalPaths = canonicalPaths
        leftoverIdentities = [:]
        leftoverOwners = [:]
        bundledUninstallerIdentities = [:]
        uninstallPlans = []
        planLeftovers = []
        selectedLeftoverPaths = []
        brewCaskSelectedAppPaths = []
        forgetPkgReceipts = true
        resetTCCBeforeUninstall = true
        bundledUninstallerResult = nil
        leftoverDetailsExpanded = false
        maybeRelatedExpanded = false
        advancedOptionsExpanded = true
        resultDetailsExpanded = false
        lastTCCResetResults = []
        lastCaskResults = []
        lastPkgForgetResults = []
        runningCandidatePaths = TrashService.runningPaths(
            of: candidates.filter { !Self.isVirtualTestPath($0.path) }.map { TrashTarget($0) }
        )
        trashPhase = .review
        rebuildPlansForCurrentCandidates()
    }

    private func rebuildPlansForCurrentCandidates() {
        planTask?.cancel()
        leftoverIdentities = [:]
        leftoverOwners = [:]
        bundledUninstallerIdentities = [:]
        uninstallPlans = []
        planLeftovers = []
        selectedLeftoverPaths = []
        brewCaskSelectedAppPaths = []
        bundledUninstallerResult = nil
        isScanningPlans = true

        let candidates = trashCandidates
        if candidates.allSatisfy({ Self.isVirtualTestPath($0.path) }) {
            applyUninstallPlans(candidates.map { Self.makeVirtualTestPlan(for: $0) })
            return
        }
        let symlinkPaths = Set(
            candidates.filter { trashCandidateIdentities[$0.path]?.isSymlink == true }.map(\.path)
        )
        let epoch = fdaEpoch
        let scanner = effectiveLeftoverService
        let allApps = records
        planTask = Task {
            // Structured child task propagates cancellation on FDA revocation.
            let plans = await withTaskGroup(of: (Int, AppUninstallPlan)?.self) { group in
                for (index, app) in candidates.enumerated() {
                    group.addTask(priority: .userInitiated) {
                        guard !Task.isCancelled else { return nil }
                        if AppsModel.isVirtualTestPath(app.path) {
                            return (index, AppsModel.makeVirtualTestPlan(for: app))
                        }
                        if symlinkPaths.contains(app.path) {
                            return (
                                index,
                                AppUninstallPlan(
                                    app: app,
                                    leftovers: [],
                                    pkgReceiptIDs: [],
                                    caskToken: nil,
                                    caskPrefix: nil,
                                    bundledUninstallerPath: nil,
                                    matchedZapRule: false
                                )
                            )
                        }
                        return (index, scanner.buildUninstallPlan(for: app, allApps: allApps, includeReceiptFiles: true))
                    }
                }
                var collected: [(Int, AppUninstallPlan)] = []
                for await pair in group {
                    if Task.isCancelled {
                        group.cancelAll()
                        break
                    }
                    if let pair { collected.append(pair) }
                }
                return collected.sorted { $0.0 < $1.0 }.map(\.1)
            }
            guard !Task.isCancelled, self.fdaEpoch == epoch, self.trashPhase == .review else { return }
            self.applyUninstallPlans(plans)
        }
    }

    /// Populates plans and freezes POSIX file identities for every discovered
    /// leftover item and bundled uninstaller (default-selecting ONLY `.high`).
    /// Propagates descendant ownership up to ancestor directories across plans.
    func applyUninstallPlans(_ plans: [AppUninstallPlan]) {
        uninstallPlans = plans
        var byPath: [String: AppLeftoverItem] = [:]
        var owners: [String: Set<String>] = [:]
        var uninstallerIDs: [String: (appURL: URL, identity: FileIdentity)] = [:]

        for plan in plans {
            // Never attach leftovers/uninstallers/receipts to symlink app entries.
            guard trashCandidateIdentities[plan.app.path]?.isSymlink != true else { continue }
            if let uninstallerPath = plan.bundledUninstallerPath,
                let id = FileIdentity.capture(atPath: uninstallerPath),
                !id.isSymlink
            {
                uninstallerIDs[uninstallerPath] = (plan.app.url, id)
            }
            for item in plan.leftovers {
                owners[item.path, default: []].insert(plan.app.path)
                if let existing = byPath[item.path] {
                    // Shared/lower confidence safety: never promote a shared/user-data low item.
                    let protectedReasons: Set<String> = [
                        "leftover.reason.sharedTeam",
                        "leftover.reason.sharedInstall",
                        "leftover.reason.containsUserData",
                    ]
                    let existingShared = protectedReasons.contains(existing.reasonKey)
                    let incomingShared = protectedReasons.contains(item.reasonKey)
                    if existingShared { continue }
                    if incomingShared || item.confidence < existing.confidence {
                        byPath[item.path] = item
                    }
                } else {
                    byPath[item.path] = item
                }
            }
        }
        // Merge parent/child ownership across all plans: if directory P contains
        // leftover C from another app, P's owners MUST include C's owners too so
        // removing P requires ALL owning apps to succeed.
        let allPaths = Array(byPath.keys)
        for parentPath in allPaths {
            for childPath in allPaths where childPath != parentPath {
                if ProtectedLocations.isSameOrInside(childPath, parentPath),
                    let childOwners = owners[childPath]
                {
                    owners[parentPath, default: []].formUnion(childOwners)
                }
            }
        }
        let sorted = byPath.values.sorted { lhs, rhs in
            if lhs.confidence != rhs.confidence { return lhs.confidence < rhs.confidence }
            if lhs.sizeBytes != rhs.sizeBytes { return lhs.sizeBytes > rhs.sizeBytes }
            return lhs.path < rhs.path
        }
        planLeftovers = sorted
        leftoverOwners = owners
        bundledUninstallerIdentities = uninstallerIDs
        var identities: [String: FileIdentity] = [:]
        var defaultChecked = Set<String>()
        for item in sorted {
            if let id = FileIdentity.capture(atPath: item.path) {
                identities[item.path] = id
            }
            if item.defaultSelected {
                defaultChecked.insert(item.path)
            }
        }
        leftoverIdentities = identities
        selectedLeftoverPaths = defaultChecked
        isScanningPlans = false
    }

    func leftovers(for confidence: LeftoverConfidence) -> [AppLeftoverItem] {
        planLeftovers.filter { $0.confidence == confidence }
    }

    func isLeftoverSelected(_ item: AppLeftoverItem) -> Bool {
        selectedLeftoverPaths.contains(item.path)
    }

    func setLeftoverSelected(_ item: AppLeftoverItem, _ selected: Bool) {
        guard trashPhase == .review else { return }
        if selected {
            selectedLeftoverPaths.insert(item.path)
        } else {
            selectedLeftoverPaths.remove(item.path)
        }
    }

    var highLeftovers: [AppLeftoverItem] {
        planLeftovers.filter { $0.confidence == .high }
    }

    var maybeRelatedLeftovers: [AppLeftoverItem] {
        planLeftovers.filter { $0.confidence != .high }
    }

    var allHighLeftoversSelected: Bool {
        let verified = highLeftovers.filter { !isLeftoverUnverified($0) }
        return !verified.isEmpty && verified.allSatisfy { selectedLeftoverPaths.contains($0.path) }
    }

    func setAllHighLeftoversSelected(_ selected: Bool) {
        guard trashPhase == .review else { return }
        for item in highLeftovers where !isLeftoverUnverified(item) {
            if selected {
                selectedLeftoverPaths.insert(item.path)
            } else {
                selectedLeftoverPaths.remove(item.path)
            }
        }
    }

    func isBrewCaskSelected(for app: AppRecord) -> Bool {
        brewCaskSelectedAppPaths.contains(app.path)
    }

    func setBrewCaskSelected(for app: AppRecord, _ selected: Bool) {
        guard trashPhase == .review,
            app.caskToken != nil,
            app.caskPrefix != nil,
            let id = trashCandidateIdentities[app.path],
            !id.isSymlink
        else { return }
        if selected {
            brewCaskSelectedAppPaths.insert(app.path)
        } else {
            brewCaskSelectedAppPaths.remove(app.path)
        }
    }

    var matchedAnyZapRule: Bool {
        uninstallPlans.contains(where: \.matchedZapRule)
    }

    var detectedBundledUninstallers: [(app: AppRecord, path: String)] {
        uninstallPlans.compactMap { plan in
            guard let path = plan.bundledUninstallerPath,
                bundledUninstallerIdentities[path] != nil,
                let appID = trashCandidateIdentities[plan.app.path],
                !appID.isSymlink
            else { return nil }
            return (plan.app, path)
        }
    }

    var detectedHomebrewCasks: [(app: AppRecord, token: String)] {
        uninstallPlans.compactMap { plan in
            guard let token = plan.caskToken,
                plan.caskPrefix != nil,
                let appID = trashCandidateIdentities[plan.app.path],
                !appID.isSymlink
            else { return nil }
            return (plan.app, token)
        }
    }

    var detectedPkgReceiptIDs: [String] {
        Array(Set(uninstallPlans.flatMap(\.pkgReceiptIDs))).sorted()
    }

    private struct VerifiedBatchCopy: Hashable {
        var canonicalPath: String
        var dev: dev_t
        var ino: ino_t
    }

    /// True if LaunchServices knows of ANY live or unverifiable copy of `bundleID`
    /// that does NOT match BOTH the review-time frozen canonical path AND `(dev, ino)`
    /// of a verified non-symlink copy being removed in this batch.
    private func hasExternalOrUnverifiableCopy(
        of bundleID: String,
        verifiedBatchCopies: [VerifiedBatchCopy]
    ) -> Bool {
        let home = LibraryScanPaths.standardized(trashService.home)
        let scanPaths = LibraryScanPaths(home: home, hasFullDiskAccess: fullDiskAccess == true)
        let mountedRoots = mountedVolumeRootsProvider()
        for url in registeredApplicationURLsProvider(bundleID) {
            guard url.isFileURL else { continue }
            let stdPath = LibraryScanPaths.standardized(url.path)
            // Enforce lexical/FDA policy BEFORE Trash exemption or volume probes.
            guard scanPaths.canInspect(stdPath) else { return true }
            if TCCAuditService.isOnUnmountedVolume(stdPath, mountedRoots: mountedRoots) { return true }
            if TCCAuditService.isConfirmedSystemTrash(
                stdPath, home: home, mountedRoots: mountedRoots, scanPaths: scanPaths)
            {
                continue
            }
            guard let canonical = CoreTree.strictCanonicalPath(stdPath) else {
                // Any failure to strictly resolve a registered copy (ENOENT, ENOTDIR, dangling link,
                // or unreadable path) fails closed and skips resetting the entire bundle ID.
                return true
            }
            guard scanPaths.canInspect(canonical) else { return true }
            if TCCAuditService.isConfirmedSystemTrash(
                canonical, home: home, mountedRoots: mountedRoots, scanPaths: scanPaths)
            {
                continue
            }
            switch FileIdentity.probe(atPath: canonical) {
            case .absent:
                // Only treat as gone when the original path is also absent (not a dangling symlink or unreadable path).
                if case .absent = FileIdentity.probe(atPath: stdPath) {
                    continue
                }
                return true
            case .inaccessible:
                return true
            case .present(let id):
                // Unresolved symlinks are unverifiable — fail closed and skip reset.
                if id.isSymlink { return true }
                let matchesVerifiedBatchTarget = verifiedBatchCopies.contains { copy in
                    copy.dev == id.device
                        && copy.ino == id.inode
                        && canonical == copy.canonicalPath
                }
                if !matchesVerifiedBatchTarget {
                    return true
                }
            }
        }
        return false
    }

    /// Freezes ALL non-symlink candidates for `lowerBundleID`. Returns `nil` (disabling
    /// TCC reset for the entire bundle ID) if ANY candidate sharing `lowerBundleID`
    /// lacks a verified review-time identity or canonical path.
    private func frozenBatchCopies(
        forBundleID lowerBundleID: String
    ) -> [(path: String, canonicalPath: String, identity: FileIdentity)]? {
        var result: [(path: String, canonicalPath: String, identity: FileIdentity)] = []
        for app in trashCandidates where app.bundleID.lowercased() == lowerBundleID {
            guard let id = trashCandidateIdentities[app.path] else {
                // Unknown/unverified identity for ANY copy of this bundle ID disables reset.
                return nil
            }
            // Confirmed leaf symlinks are excluded without invalidating real copies of the ID.
            if id.isSymlink { continue }
            guard let canonical = trashCandidateCanonicalPaths[app.path] else {
                // Real copy whose review-time `realpath` failed cannot be safely verified.
                return nil
            }
            result.append((app.path, canonical, id))
        }
        return result.isEmpty ? nil : result
    }

    /// Real, non-symlink, non-Apple, non-Tessera apps in the review batch whose
    /// bundle ID is NOT also used by another remaining installed or registered app copy.
    var resettableTCCAppCandidates: [AppRecord] {
        let candidatePaths = Set(trashCandidates.map(\.path))
        let remainingBundleIDs = Set(
            records.filter { !candidatePaths.contains($0.path) }.map { $0.bundleID.lowercased() }
        )
        var seenBundleIDs = Set<String>()
        return trashCandidates.filter { app in
            guard let id = trashCandidateIdentities[app.path], !id.isSymlink else { return false }
            let lower = app.bundleID.lowercased()
            guard let frozen = frozenBatchCopies(forBundleID: lower) else { return false }
            let verifiedCopies = frozen.map {
                VerifiedBatchCopy(canonicalPath: $0.canonicalPath, dev: $0.identity.device, ino: $0.identity.inode)
            }
            guard TCCAuditService.validBundleID(app.bundleID),
                !TCCAuditService.isAppleClient(app.bundleID, appIsApple: app.isApple),
                !TCCAuditService.isTesseraClient(app.bundleID),
                !remainingBundleIDs.contains(lower),
                !hasExternalOrUnverifiableCopy(of: app.bundleID, verifiedBatchCopies: verifiedCopies),
                seenBundleIDs.insert(lower).inserted
            else { return false }
            return true
        }
    }

    var selectedLeftovers: [AppLeftoverItem] {
        planLeftovers.filter { selectedLeftoverPaths.contains($0.path) }
    }

    var selectedLeftoversBytes: UInt64 {
        selectedLeftovers.reduce(0) { $0 &+ $1.sizeBytes }
    }

    var trashCandidatesBytes: UInt64 {
        trashCandidates.reduce(0) { $0 &+ $1.sizeBytes } &+ selectedLeftoversBytes
    }

    func isCandidateUnverified(_ record: AppRecord) -> Bool {
        if Self.isVirtualTestPath(record.path) { return false }
        return trashCandidateIdentities[record.path] == nil
    }

    func isLeftoverUnverified(_ item: AppLeftoverItem) -> Bool {
        if Self.isVirtualTestPath(item.path) { return false }
        return leftoverIdentities[item.path] == nil
    }

    /// Every executable candidate (whether Finder Trash or Homebrew Cask) MUST
    /// have a verified frozen identity.
    var hasVerifiedTrashCandidates: Bool {
        trashCandidates.contains { Self.isVirtualTestPath($0.path) || trashCandidateIdentities[$0.path] != nil }
    }

    var runningCandidateNames: [String] {
        trashCandidates.filter { runningCandidatePaths.contains($0.path) }.map(\.name)
    }

    /// Launches a bundled uninstaller ONLY using the identities frozen when the
    /// review opened (never re-sampling on click).
    func launchBundledUninstaller(at path: String, forApp record: AppRecord? = nil) {
        guard trashPhase != .running else { return }
        guard let frozen = bundledUninstallerIdentities[path] else {
            bundledUninstallerResult = CommandActionResult(
                title: L10n.string("uninstall.action.bundled"),
                command: "open \(path)",
                succeeded: false,
                error: TrashRejection.unverifiedIdentity.message
            )
            return
        }
        let appIdentity = trashCandidateIdentities[frozen.appURL.path]
        bundledUninstallerResult = uninstallService.launchBundledUninstaller(
            at: path,
            expectedIdentity: frozen.identity,
            forApp: frozen.appURL,
            expectedAppIdentity: appIdentity
        )
    }

    /// Confirms the review: if any verified candidate is currently running, pops
    /// a confirmation alert asking whether to stop it and proceed.
    func confirmTrash() {
        guard trashPhase == .review, !isScanningPlans else { return }
        let verified = trashCandidates.filter { trashCandidateIdentities[$0.path] != nil }
        runningCandidatePaths = TrashService.runningPaths(of: verified.map { TrashTarget($0) })
        if !runningCandidatePaths.isEmpty {
            trashPhase = .confirmingStopRunning
            return
        }
        let expectedEpoch = fdaEpoch
        Task { await performTrash(forceStopRunning: false, expectedEpoch: expectedEpoch) }
    }

    func confirmStopRunningAndTrash() {
        guard trashPhase == .confirmingStopRunning else { return }
        let expectedEpoch = fdaEpoch
        Task { await performTrash(forceStopRunning: true, expectedEpoch: expectedEpoch) }
    }

    func cancelStopRunningConfirmation() {
        guard trashPhase == .confirmingStopRunning else { return }
        trashPhase = .review
    }

    private struct TCCResetBatchTarget {
        let bundleID: String
        let copies: [(path: String, canonicalPath: String, identity: FileIdentity)]
    }

    /// Immutable execution snapshot captured BEFORE any `await` so in-flight UI
    /// state cannot mutate the active batch.
    private struct ExecutionSnapshot {
        let batchEpoch: UInt64
        let resetTCCBatches: [TCCResetBatchTarget]
        let brewApps: [(app: AppRecord, token: String, prefix: String, identity: FileIdentity?)]
        let trashAppTargets: [TrashTarget]
        let symlinkAppPaths: Set<String>
        let allPlanLeftovers: [(item: AppLeftoverItem, identity: FileIdentity?, owners: Set<String>, selected: Bool)]
        let forgetPkgReceipts: Bool
        let receiptsByAppPath: [String: [String]]
    }

    func performTrash(forceStopRunning: Bool = false, expectedEpoch: UInt64? = nil) async {
        let batchEpoch = expectedEpoch ?? fdaEpoch
        guard self.fdaEpoch == batchEpoch,
            trashPhase == .review || trashPhase == .confirmingStopRunning,
            !trashCandidates.isEmpty
        else { return }
        // Wait for any in-flight plan scan to finish before freezing the
        // immutable execution snapshot so plans are never silently truncated.
        if isScanningPlans, let pending = planTask {
            await pending.value
            guard self.fdaEpoch == batchEpoch,
                trashPhase == .review || trashPhase == .confirmingStopRunning
            else { return }
        }
        trashPhase = .running

        // Temporary test-app virtual fixture: simulate the complete progress ->
        // result -> flying light beam flow without ever touching the filesystem.
        if trashCandidates.allSatisfy({ Self.isVirtualTestPath($0.path) }) {
            let demoApps = trashCandidates
            let demoLeftovers = planLeftovers.filter {
                Self.isVirtualTestPath($0.path) && selectedLeftoverPaths.contains($0.path)
            }
            try? await Task.sleep(nanoseconds: 520_000_000)
            guard self.fdaEpoch == batchEpoch, self.trashPhase == .running else { return }
            let items: [TrashItemResult] =
                demoApps.map { TrashItemResult(path: $0.path, name: $0.name, bytes: $0.sizeBytes, error: nil) }
                + demoLeftovers.map { TrashItemResult(path: $0.path, name: $0.name, bytes: $0.sizeBytes, error: nil) }
            let demoReport = TrashBatchReport(items: items, auditLogError: nil)
            checkedPaths.subtract(demoApps.map(\.path))
            trashPhase = .finished(demoReport)
            if demoReport.freedBytes > 0 {
                onSpaceReclaimed?(demoReport.freedBytes, false)
            }
            return
        }

        let symlinkPaths = Set(
            trashCandidates.filter { trashCandidateIdentities[$0.path]?.isSymlink == true }.map(\.path)
        )
        // Capture immutable execution snapshot before any asynchronous mutation.
        // Freeze EVERY non-symlink batch copy's original path, review-time canonical
        // path, and identity; any missing identity in the group disables reset.
        let tccResetBatches: [TCCResetBatchTarget] =
            resetTCCBeforeUninstall
            ? resettableTCCAppCandidates.compactMap { representative in
                let lower = representative.bundleID.lowercased()
                guard let copies = frozenBatchCopies(forBundleID: lower) else { return nil }
                return TCCResetBatchTarget(bundleID: representative.bundleID, copies: copies)
            }
            : []
        let brewPaths = Set(
            trashCandidates
                .filter {
                    brewCaskSelectedAppPaths.contains($0.path)
                        && $0.caskToken != nil
                        && $0.caskPrefix != nil
                        && !symlinkPaths.contains($0.path)
                }
                .map(\.path)
        )
        let snapshot = ExecutionSnapshot(
            batchEpoch: batchEpoch,
            resetTCCBatches: tccResetBatches,
            brewApps: trashCandidates.compactMap { app in
                guard !Self.isVirtualTestPath(app.path), brewPaths.contains(app.path), let token = app.caskToken, let prefix = app.caskPrefix else {
                    return nil
                }
                return (app, token, prefix, trashCandidateIdentities[app.path])
            },
            trashAppTargets: trashCandidates
                .filter { !Self.isVirtualTestPath($0.path) && !brewPaths.contains($0.path) }
                .map { record in
                    TrashTarget(record, expectedIdentity: trashCandidateIdentities[record.path])
                },
            symlinkAppPaths: symlinkPaths,
            allPlanLeftovers: planLeftovers.filter { !Self.isVirtualTestPath($0.path) }.map { item in
                (
                    item,
                    leftoverIdentities[item.path],
                    leftoverOwners[item.path] ?? [],
                    selectedLeftoverPaths.contains(item.path)
                )
            },
            forgetPkgReceipts: forgetPkgReceipts,
            receiptsByAppPath: Dictionary(
                uniqueKeysWithValues: uninstallPlans.map { ($0.app.path, $0.pkgReceiptIDs) }
            )
        )

        var tccResetResults: [CommandActionResult] = []
        var caskResults: [CommandActionResult] = []
        var brewRemovedPaths = Set<String>()
        var auditLogError: String?
        var ownerPathsByCommandID: [String: Set<String>] = [:]
        let batchStillValid: @MainActor () -> Bool = { [weak self] in
            guard let self else { return false }
            return self.fdaEpoch == snapshot.batchEpoch
        }

        // PHASE 0: Pre-uninstall TCC permission reset (`tccutil reset All <bundleID>`).
        // MUST execute BEFORE `.app` removal so LaunchServices still resolves the bundle ID
        // (macOS rejects `tccutil reset` with `-10814` once the bundle is in Trash).
        // Re-verify epoch AND EVERY frozen batch copy's strict canonical path & identity
        // AND confirm no external or unverifiable registered copy exists before invoking `tccutil`.
        for batch in snapshot.resetTCCBatches {
            guard batchStillValid() else { break }
            let batchOwners = Set(batch.copies.map(\.path))
            var verifiedCopies: [VerifiedBatchCopy] = []
            var allCopiesIntact = !batch.copies.isEmpty
            for copy in batch.copies {
                if case .present(let currentID) = FileIdentity.probe(atPath: copy.path),
                    currentID == copy.identity,
                    !currentID.isSymlink,
                    let currentCanonical = CoreTree.strictCanonicalPath(copy.path),
                    currentCanonical == copy.canonicalPath
                {
                    verifiedCopies.append(
                        VerifiedBatchCopy(
                            canonicalPath: copy.canonicalPath,
                            dev: currentID.device,
                            ino: currentID.inode
                        )
                    )
                } else {
                    allCopiesIntact = false
                    break
                }
            }
            guard allCopiesIntact else {
                var fail = CommandActionResult(
                    title: L10n.format("tcc.reset.action", "All \(batch.bundleID)"),
                    command: "/usr/bin/tccutil reset All \(batch.bundleID)",
                    succeeded: false,
                    error: TrashRejection.identityChanged.message
                )
                recordSkippedCommandAudit(
                    &fail, action: "tcc_reset_uninstall", target: "All \(batch.bundleID)",
                    status: "rejected", auditLogError: &auditLogError)
                ownerPathsByCommandID[fail.id] = batchOwners
                tccResetResults.append(fail)
                continue
            }
            if hasExternalOrUnverifiableCopy(of: batch.bundleID, verifiedBatchCopies: verifiedCopies) {
                var fail = CommandActionResult(
                    title: L10n.format("tcc.reset.action", "All \(batch.bundleID)"),
                    command: "/usr/bin/tccutil reset All \(batch.bundleID)",
                    succeeded: false,
                    error: L10n.string("tcc.error.externalCopyExists")
                )
                recordSkippedCommandAudit(
                    &fail, action: "tcc_reset_uninstall", target: "All \(batch.bundleID)",
                    status: "skipped", auditLogError: &auditLogError)
                ownerPathsByCommandID[fail.id] = batchOwners
                tccResetResults.append(fail)
                continue
            }
            guard batchStillValid() else { break }
            let results = await tccResetService.resetAppBeforeUninstall(bundleID: batch.bundleID, services: ["All"])
            for r in results { ownerPathsByCommandID[r.id] = batchOwners }
            tccResetResults.append(contentsOf: results)
            if auditLogError == nil {
                auditLogError = results.compactMap(\.auditLogError).first
            }
        }

        // PHASE 1A: Homebrew Cask `.app` uninstalls (`brew uninstall --cask`, no `--zap`).
        // Verify epoch and frozen identity BEFORE stopping running processes, then re-verify after awaits.
        for entry in snapshot.brewApps {
            guard batchStillValid() else { break }
            let caskOwners: Set<String> = [entry.app.path]
            guard let expectedID = entry.identity, !expectedID.isSymlink else {
                let fail = await uninstallService.uninstallHomebrewCask(
                    token: entry.token, brewPrefix: entry.prefix,
                    expectedAppURL: entry.app.url, expectedIdentity: nil)
                if let results = fail.caskResults {
                    for r in results { ownerPathsByCommandID[r.id] = caskOwners }
                    caskResults.append(contentsOf: results)
                }
                if auditLogError == nil { auditLogError = fail.auditLogError }
                continue
            }
            guard let currentID = FileIdentity.capture(atPath: entry.app.path), currentID == expectedID else {
                let fail = await uninstallService.uninstallHomebrewCask(
                    token: entry.token, brewPrefix: entry.prefix,
                    expectedAppURL: entry.app.url, expectedIdentity: expectedID)
                if let results = fail.caskResults {
                    for r in results { ownerPathsByCommandID[r.id] = caskOwners }
                    caskResults.append(contentsOf: results)
                }
                if auditLogError == nil { auditLogError = fail.auditLogError }
                continue
            }
            let target = TrashTarget(entry.app, expectedIdentity: expectedID)
            if TrashService.isRunning(target) {
                let stopped = await trashService.stopRunningProcesses(
                    for: target, forceStop: forceStopRunning, shouldContinue: batchStillValid)
                guard batchStillValid() else { break }
                if !stopped {
                    var fail = CommandActionResult(
                        title: L10n.format("uninstall.action.cask", entry.token),
                        command: "brew uninstall --cask \(entry.token)",
                        succeeded: false,
                        error: L10n.string("trash.error.stillRunning")
                    )
                    recordSkippedCommandAudit(
                        &fail, action: "brew_uninstall", target: entry.token,
                        status: "failed", auditLogError: &auditLogError)
                    ownerPathsByCommandID[fail.id] = caskOwners
                    caskResults.append(fail)
                    continue
                }
            }
            guard batchStillValid() else { break }
            let caskReport = await uninstallService.uninstallHomebrewCask(
                token: entry.token,
                brewPrefix: entry.prefix,
                expectedAppURL: entry.app.url,
                expectedIdentity: expectedID
            )
            if let results = caskReport.caskResults {
                for r in results { ownerPathsByCommandID[r.id] = caskOwners }
                caskResults.append(contentsOf: results)
                if results.allSatisfy(\.succeeded), !results.isEmpty {
                    brewRemovedPaths.insert(entry.app.path)
                }
            }
            if auditLogError == nil { auditLogError = caskReport.auditLogError }
        }

        // PHASE 1B: Finder Trash `.app` bundles first (before touching ANY leftover).
        let appReport =
            (snapshot.trashAppTargets.isEmpty || !batchStillValid())
            ? TrashBatchReport()
            : await trashService.trashItems(
                snapshot.trashAppTargets,
                requireIdentity: true,
                forceStopRunning: forceStopRunning,
                shouldContinue: batchStillValid
            )
        if auditLogError == nil { auditLogError = appReport.auditLogError }

        let trashedAppPaths = Set(appReport.succeeded.map(\.path))
        let removedAppPaths = trashedAppPaths.union(brewRemovedPaths)
        // Symlink `.app` removals NEVER authorize Phase 2 leftover cleanup or Phase 3 receipt forget!
        let removedRealAppPaths = removedAppPaths.subtracting(snapshot.symlinkAppPaths)

        // PHASE 2: Remove selected leftovers ONLY when:
        // (a) every owning real app was confirmed removed in Phase 1, AND
        // (b) no descendant leftover inside a directory target is being retained
        //     (either unchecked by user or owned by an app that failed Phase 1).
        let retainedPaths: Set<String> = Set(
            snapshot.allPlanLeftovers.compactMap { entry in
                let ownersRemoved = !entry.owners.isEmpty && entry.owners.isSubset(of: removedRealAppPaths)
                return (!entry.selected || !ownersRemoved) ? entry.item.path : nil
            }
        )

        var eligibleLeftoverTargets: [TrashTarget] = []
        var skippedLeftoverResults: [TrashItemResult] = []
        var seenPaths = Set(snapshot.trashAppTargets.map { $0.url.standardizedFileURL.path })
        let batchEpochValid = (self.fdaEpoch == snapshot.batchEpoch)
        let liveScanPaths = LibraryScanPaths(
            home: trashService.home,
            hasFullDiskAccess: batchEpochValid && (fullDiskAccess == true)
        )

        for entry in snapshot.allPlanLeftovers where entry.selected {
            let standardized = entry.item.url.standardizedFileURL.path
            guard seenPaths.insert(standardized).inserted else { continue }
            // Never dispatch protected leftovers once FDA epoch has changed or FDA is absent.
            if !liveScanPaths.canInspect(entry.item.path, recursively: true) {
                if batchEpochValid {
                    skippedLeftoverResults.append(
                        TrashItemResult(
                            path: entry.item.path,
                            name: entry.item.name,
                            bytes: entry.item.sizeBytes,
                            error: L10n.string("trash.error.fdaRevoked")
                        )
                    )
                }
                continue
            }
            let ownersRemoved = !entry.owners.isEmpty && entry.owners.isSubset(of: removedRealAppPaths)
            if !ownersRemoved {
                skippedLeftoverResults.append(
                    TrashItemResult(
                        path: entry.item.path,
                        name: entry.item.name,
                        bytes: entry.item.sizeBytes,
                        error: L10n.string("uninstall.error.appNotRemoved")
                    )
                )
                continue
            }
            let containsRetainedChild =
                (entry.identity?.isDirectory == true)
                && retainedPaths.contains { childPath in
                    childPath != entry.item.path && ProtectedLocations.isSameOrInside(childPath, entry.item.path)
                }
            if containsRetainedChild {
                skippedLeftoverResults.append(
                    TrashItemResult(
                        path: entry.item.path,
                        name: entry.item.name,
                        bytes: entry.item.sizeBytes,
                        error: L10n.string("uninstall.error.containsRetainedItem")
                    )
                )
                continue
            }
            eligibleLeftoverTargets.append(
                TrashTarget(
                    url: entry.item.url,
                    name: entry.item.name,
                    bytes: entry.item.sizeBytes,
                    expectedIdentity: entry.identity
                )
            )
        }

        let leftoverReport =
            (eligibleLeftoverTargets.isEmpty || !batchStillValid())
            ? TrashBatchReport()
            : await trashService.trashItems(
                eligibleLeftoverTargets,
                requireIdentity: true,
                forceStopRunning: false,
                shouldContinue: batchStillValid
            )
        if auditLogError == nil { auditLogError = leftoverReport.auditLogError }

        var combinedReport = TrashBatchReport(
            items: appReport.items + leftoverReport.items + skippedLeftoverResults,
            auditLogError: auditLogError
        )

        // PHASE 3: Forget exclusive `.pkg` receipts ONLY for real apps removed in Phase 1
        // and only while the original execution epoch is still valid (checked before each
        // receipt and before any elevated admin retry).
        var pkgForgetResults: [CommandActionResult] = []
        if snapshot.forgetPkgReceipts && batchStillValid() {
            var ownersByReceiptID: [String: Set<String>] = [:]
            for appPath in removedRealAppPaths {
                for receiptID in snapshot.receiptsByAppPath[appPath] ?? [] {
                    ownersByReceiptID[receiptID, default: []].insert(appPath)
                }
            }
            let receiptsToForget = ownersByReceiptID.keys.sorted()
            if !receiptsToForget.isEmpty && batchStillValid() {
                let forgetReport = await uninstallService.forgetPackages(
                    receiptsToForget, shouldContinue: batchStillValid)
                if let results = forgetReport.pkgForgetResults {
                    for (idx, r) in results.enumerated() where idx < receiptsToForget.count {
                        ownerPathsByCommandID[r.id] = ownersByReceiptID[receiptsToForget[idx]] ?? []
                    }
                    pkgForgetResults = results
                }
                if combinedReport.auditLogError == nil { combinedReport.auditLogError = forgetReport.auditLogError }
            }
        }

        commandResultOwnerPaths = ownerPathsByCommandID
        lastTCCResetResults = tccResetResults
        lastCaskResults = caskResults
        lastPkgForgetResults = pkgForgetResults

        checkedPaths.subtract(removedAppPaths)
        removedAppPaths.forEach {
            icons[$0] = nil
            footprintsByAppPath[$0] = nil
        }
        if !removedAppPaths.isEmpty {
            if let selectedID, removedAppPaths.contains(selectedID) { self.selectedID = nil }
            install(records.filter { !removedAppPaths.contains($0.path) })
            reload()
        }
        if !batchStillValid() {
            // FDA changed during execution: filter protected candidates, leftovers and
            // command results from the UI sheet (full ground-truth results remain in `operations.jsonl`).
            scrubFinishedTrashStateForRevokedFDA(report: combinedReport)
            return
        }
        trashPhase = .finished(combinedReport)
        if combinedReport.freedBytes > 0 {
            onSpaceReclaimed?(combinedReport.freedBytes, false)
        }
    }

    /// Closes the sheet (not while items are moving).
    func dismissTrashFlow() {
        guard trashPhase != .running else { return }
        planTask?.cancel()
        trashPhase = nil
        isScanningPlans = false
        trashCandidates = []
        trashCandidateIdentities = [:]
        trashCandidateCanonicalPaths = [:]
        leftoverIdentities = [:]
        leftoverOwners = [:]
        bundledUninstallerIdentities = [:]
        commandResultOwnerPaths = [:]
        uninstallPlans = []
        planLeftovers = []
        selectedLeftoverPaths = []
        brewCaskSelectedAppPaths = []
        runningCandidatePaths = []
        bundledUninstallerResult = nil
        leftoverDetailsExpanded = false
        maybeRelatedExpanded = false
        advancedOptionsExpanded = true
        resultDetailsExpanded = false
        lastTCCResetResults = []
        lastCaskResults = []
        lastPkgForgetResults = []
    }
}
