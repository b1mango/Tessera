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
    /// Optional status feedback after launching a bundled uninstaller.
    private(set) var bundledUninstallerResult: CommandActionResult?
    /// Additional command results from the most recent uninstall execution.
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

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let service = AppInventoryService()
    @ObservationIgnored private let inventoryRoots: [URL]?
    @ObservationIgnored let trashService: TrashService
    @ObservationIgnored let leftoverService: AppLeftoverService
    @ObservationIgnored let uninstallService: AppUninstallService
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var footprintTask: Task<Void, Never>?
    @ObservationIgnored private var planTask: Task<Void, Never>?
    @ObservationIgnored private var icons: [String: NSImage] = [:]
    @ObservationIgnored private var trashCandidateIdentities: [String: FileIdentity] = [:]
    @ObservationIgnored private var leftoverIdentities: [String: FileIdentity] = [:]
    @ObservationIgnored private var leftoverOwners: [String: Set<String>] = [:]
    @ObservationIgnored private var bundledUninstallerIdentities: [String: (appURL: URL, identity: FileIdentity)] = [:]

    static let includeSystemKey = "apps.includeSystem"

    init(
        defaults: UserDefaults = .standard,
        inventoryRoots: [URL]? = nil,
        trashService: TrashService = TrashService(),
        leftoverService: AppLeftoverService = AppLeftoverService(),
        uninstallService: AppUninstallService? = nil,
        fullDiskAccess: Bool? = nil
    ) {
        self.defaults = defaults
        self.inventoryRoots = inventoryRoots
        self.trashService = trashService
        self.leftoverService = leftoverService
        self.uninstallService = uninstallService ?? AppUninstallService(trashService: trashService)
        self.fullDiskAccess = fullDiskAccess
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
    /// When FDA newly becomes granted, re-runs background footprint enrichment
    /// so previously skipped Containers/Group Containers become visible.
    func updateFullDiskAccess(_ granted: Bool?) {
        let wasGranted = fullDiskAccess == true
        if fullDiskAccess != granted { fullDiskAccess = granted }
        if !wasGranted, granted == true, !records.isEmpty, !isLoading {
            enrichFootprints(for: records)
        }
    }

    /// Rescans the application folders in the background, then enriches each
    /// third-party app with its real associated data footprint (respecting FDA).
    func reload() {
        loadTask?.cancel()
        footprintTask?.cancel()
        isLoading = true
        isEnrichingFootprint = false
        loadProgress = (0, 0)
        let options = AppInventoryService.Options(
            includeSystem: includeSystemApps,
            roots: inventoryRoots,
            hasFullDiskAccess: fullDiskAccess ?? false
        )
        let service = self.service
        let progress: @Sendable (Int, Int) -> Void = { done, total in
            Task { @MainActor in self.loadProgress = (done, total) }
        }
        loadTask = Task {
            let records = await Task.detached(priority: .userInitiated) {
                await service.scan(options: options, progress: progress)
            }.value
            guard !Task.isCancelled else { return }
            self.install(records)
            self.lastScan = Date()
            self.isLoading = false
            self.enrichFootprints(for: records)
        }
    }

    /// Computes associated data sizes in the background so the initial table
    /// stays fast while converging to real disk footprint.
    private func enrichFootprints(for snapshot: [AppRecord]) {
        footprintTask?.cancel()
        let targets = snapshot.filter { !$0.isSystemLocation }
        guard !targets.isEmpty else {
            isEnrichingFootprint = false
            onFootprintsUpdated?()
            return
        }
        isEnrichingFootprint = true
        let scanner = effectiveLeftoverService
        let allApps = snapshot
        footprintTask = Task {
            let updates = await Task.detached(priority: .utility) { () -> [String: AppFootprintSummary] in
                await withTaskGroup(of: (String, AppFootprintSummary)?.self) { group in
                    var iterator = targets.makeIterator()
                    var results: [String: AppFootprintSummary] = [:]
                    results.reserveCapacity(targets.count)
                    for _ in 0..<4 {
                        guard let app = iterator.next() else { break }
                        group.addTask {
                            guard !Task.isCancelled else { return nil }
                            return (app.path, scanner.scanFootprint(for: app, allApps: allApps))
                        }
                    }
                    for await pair in group {
                        if Task.isCancelled { break }
                        if let (path, summary) = pair {
                            results[path] = summary
                        }
                        if let next = iterator.next() {
                            group.addTask {
                                guard !Task.isCancelled else { return nil }
                                return (next.path, scanner.scanFootprint(for: next, allApps: allApps))
                            }
                        }
                    }
                    return results
                }
            }.value
            guard !Task.isCancelled else { return }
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
    func install(_ records: [AppRecord]) {
        self.records = records
        summary = AppInventorySummary(records)
        let present = Set(records.map(\.path))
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

    /// Main-actor icon cache; `NSWorkspace` icons are cheap and lazily drawn.
    func icon(for record: AppRecord) -> NSImage {
        if let icon = icons[record.path] { return icon }
        let icon = NSWorkspace.shared.icon(forFile: record.path)
        icons[record.path] = icon
        return icon
    }

    private func refilter() {
        visibleRecords = query.apply(records)
        visibleSummary = AppInventorySummary(visibleRecords)
        listVersion &+= 1
    }

    // MARK: Checked rows

    /// Apple system apps, protected paths and Tessera itself cannot be ticked.
    func canCheck(_ record: AppRecord) -> Bool {
        !record.isSystemLocation && !record.path.hasPrefix("/System/")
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
        for record in candidates {
            if let id = FileIdentity.capture(atPath: record.path) {
                identities[record.path] = id
            }
        }
        trashCandidateIdentities = identities
        leftoverIdentities = [:]
        leftoverOwners = [:]
        bundledUninstallerIdentities = [:]
        uninstallPlans = []
        planLeftovers = []
        selectedLeftoverPaths = []
        brewCaskSelectedAppPaths = []
        forgetPkgReceipts = true
        bundledUninstallerResult = nil
        lastCaskResults = []
        lastPkgForgetResults = []
        runningCandidatePaths = TrashService.runningPaths(of: candidates.map { TrashTarget($0) })
        isScanningPlans = true
        trashPhase = .review

        let scanner = effectiveLeftoverService
        let allApps = records
        planTask = Task {
            let plans = await Task.detached(priority: .userInitiated) {
                candidates.map { app in
                    scanner.buildUninstallPlan(for: app, allApps: allApps, includeReceiptFiles: true)
                }
            }.value
            guard !Task.isCancelled, self.trashPhase == .review else { return }
            self.applyUninstallPlans(plans)
        }
    }

    /// Populates plans and freezes POSIX file identities for every discovered
    /// leftover item and bundled uninstaller (default-selecting ONLY `.high`).
    func applyUninstallPlans(_ plans: [AppUninstallPlan]) {
        uninstallPlans = plans
        var byPath: [String: AppLeftoverItem] = [:]
        var owners: [String: Set<String>] = [:]
        var uninstallerIDs: [String: (appURL: URL, identity: FileIdentity)] = [:]

        for plan in plans {
            if let uninstallerPath = plan.bundledUninstallerPath,
                let id = FileIdentity.capture(atPath: uninstallerPath)
            {
                uninstallerIDs[uninstallerPath] = (plan.app.url, id)
            }
            for item in plan.leftovers {
                owners[item.path, default: []].insert(plan.app.path)
                if let existing = byPath[item.path] {
                    // Shared/lower confidence safety: never promote a shared low item.
                    let existingShared =
                        existing.reasonKey == "leftover.reason.sharedTeam"
                        || existing.reasonKey == "leftover.reason.sharedInstall"
                    let incomingShared =
                        item.reasonKey == "leftover.reason.sharedTeam"
                        || item.reasonKey == "leftover.reason.sharedInstall"
                    if existingShared { continue }
                    if incomingShared || item.confidence < existing.confidence {
                        byPath[item.path] = item
                    }
                } else {
                    byPath[item.path] = item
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

    func isBrewCaskSelected(for app: AppRecord) -> Bool {
        brewCaskSelectedAppPaths.contains(app.path)
    }

    func setBrewCaskSelected(for app: AppRecord, _ selected: Bool) {
        guard trashPhase == .review, app.caskToken != nil, trashCandidateIdentities[app.path] != nil else { return }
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
            guard let path = plan.bundledUninstallerPath else { return nil }
            return (plan.app, path)
        }
    }

    var detectedHomebrewCasks: [(app: AppRecord, token: String)] {
        uninstallPlans.compactMap { plan in
            guard let token = plan.caskToken else { return nil }
            return (plan.app, token)
        }
    }

    var detectedPkgReceiptIDs: [String] {
        Array(Set(uninstallPlans.flatMap(\.pkgReceiptIDs))).sorted()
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
        trashCandidateIdentities[record.path] == nil
    }

    func isLeftoverUnverified(_ item: AppLeftoverItem) -> Bool {
        leftoverIdentities[item.path] == nil
    }

    /// Every executable candidate (whether Finder Trash or Homebrew Cask) MUST
    /// have a verified frozen identity.
    var hasVerifiedTrashCandidates: Bool {
        trashCandidates.contains { trashCandidateIdentities[$0.path] != nil }
    }

    var runningCandidateNames: [String] {
        trashCandidates.filter { runningCandidatePaths.contains($0.path) }.map(\.name)
    }

    func launchBundledUninstaller(at path: String, forApp record: AppRecord? = nil) {
        guard trashPhase != .running else { return }
        let frozen = bundledUninstallerIdentities[path]
        let appURL = frozen?.appURL ?? record?.url
        let appIdentity = appURL.flatMap { trashCandidateIdentities[$0.path] ?? FileIdentity.capture(atPath: $0.path) }
        let uninstallerIdentity = frozen?.identity ?? FileIdentity.capture(atPath: path)
        bundledUninstallerResult = uninstallService.launchBundledUninstaller(
            at: path,
            expectedIdentity: uninstallerIdentity,
            forApp: appURL,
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
        Task { await performTrash(forceStopRunning: false) }
    }

    func confirmStopRunningAndTrash() {
        guard trashPhase == .confirmingStopRunning else { return }
        Task { await performTrash(forceStopRunning: true) }
    }

    func cancelStopRunningConfirmation() {
        guard trashPhase == .confirmingStopRunning else { return }
        trashPhase = .review
    }

    /// Immutable execution snapshot captured BEFORE any `await` so in-flight UI
    /// state cannot mutate the active batch.
    private struct ExecutionSnapshot {
        let brewApps: [(app: AppRecord, token: String, prefix: String?, identity: FileIdentity?)]
        let trashAppTargets: [TrashTarget]
        let selectedLeftovers: [(item: AppLeftoverItem, identity: FileIdentity?, owners: Set<String>)]
        let forgetPkgReceipts: Bool
        let receiptsByAppPath: [String: [String]]
    }

    func performTrash(forceStopRunning: Bool = false) async {
        guard trashPhase == .review || trashPhase == .confirmingStopRunning, !trashCandidates.isEmpty else { return }
        // Wait for any in-flight plan scan to finish before freezing the
        // immutable execution snapshot so plans are never silently truncated.
        if isScanningPlans, let pending = planTask {
            await pending.value
            guard trashPhase == .review || trashPhase == .confirmingStopRunning else { return }
        }
        trashPhase = .running

        // Capture immutable execution snapshot before any asynchronous mutation.
        let brewPaths = Set(
            trashCandidates
                .filter { brewCaskSelectedAppPaths.contains($0.path) && $0.caskToken != nil }
                .map(\.path)
        )
        let snapshot = ExecutionSnapshot(
            brewApps: trashCandidates.compactMap { app in
                guard brewPaths.contains(app.path), let token = app.caskToken else { return nil }
                return (app, token, app.caskPrefix, trashCandidateIdentities[app.path])
            },
            trashAppTargets: trashCandidates
                .filter { !brewPaths.contains($0.path) }
                .map { record in
                    TrashTarget(record, expectedIdentity: trashCandidateIdentities[record.path])
                },
            selectedLeftovers: selectedLeftovers.map { item in
                (item, leftoverIdentities[item.path], leftoverOwners[item.path] ?? [])
            },
            forgetPkgReceipts: forgetPkgReceipts,
            receiptsByAppPath: Dictionary(
                uniqueKeysWithValues: uninstallPlans.map { ($0.app.path, $0.pkgReceiptIDs) }
            )
        )

        var caskResults: [CommandActionResult] = []
        var brewRemovedPaths = Set<String>()
        var auditLogError: String?

        // PHASE 1A: Homebrew Cask `.app` uninstalls (`brew uninstall --cask`, no `--zap`).
        for entry in snapshot.brewApps {
            let target = TrashTarget(entry.app, expectedIdentity: entry.identity)
            if TrashService.isRunning(target) {
                let stopped = await trashService.stopRunningProcesses(for: target, forceStop: forceStopRunning)
                if !stopped {
                    caskResults.append(
                        CommandActionResult(
                            title: L10n.format("uninstall.action.cask", entry.token),
                            command: "brew uninstall --cask \(entry.token)",
                            succeeded: false,
                            error: L10n.string("trash.error.stillRunning")
                        )
                    )
                    continue
                }
            }
            let caskReport = await uninstallService.uninstallHomebrewCask(
                token: entry.token,
                brewPrefix: entry.prefix,
                expectedAppURL: entry.app.url,
                expectedIdentity: entry.identity
            )
            if let results = caskReport.caskResults {
                caskResults.append(contentsOf: results)
                if results.allSatisfy(\.succeeded), !results.isEmpty {
                    brewRemovedPaths.insert(entry.app.path)
                }
            }
            if auditLogError == nil { auditLogError = caskReport.auditLogError }
        }

        // PHASE 1B: Finder Trash `.app` bundles first (before touching ANY leftover).
        let appReport =
            snapshot.trashAppTargets.isEmpty
            ? TrashBatchReport()
            : await trashService.trashItems(
                snapshot.trashAppTargets, requireIdentity: true, forceStopRunning: forceStopRunning)
        if auditLogError == nil { auditLogError = appReport.auditLogError }

        let trashedAppPaths = Set(appReport.succeeded.map(\.path))
        let removedAppPaths = trashedAppPaths.union(brewRemovedPaths)

        // PHASE 2: Remove selected leftovers ONLY when every owning candidate app
        // was actually removed in Phase 1. If an app failed to uninstall, keep all
        // of its data intact and report why the leftover was skipped.
        var eligibleLeftoverTargets: [TrashTarget] = []
        var skippedLeftoverResults: [TrashItemResult] = []
        var seenPaths = Set(snapshot.trashAppTargets.map { $0.url.standardizedFileURL.path })

        for entry in snapshot.selectedLeftovers {
            let standardized = entry.item.url.standardizedFileURL.path
            guard seenPaths.insert(standardized).inserted else { continue }
            let ownersRemoved = !entry.owners.isEmpty && entry.owners.isSubset(of: removedAppPaths)
            if ownersRemoved {
                eligibleLeftoverTargets.append(
                    TrashTarget(
                        url: entry.item.url,
                        name: entry.item.name,
                        bytes: entry.item.sizeBytes,
                        expectedIdentity: entry.identity
                    )
                )
            } else {
                skippedLeftoverResults.append(
                    TrashItemResult(
                        path: entry.item.path,
                        name: entry.item.name,
                        bytes: entry.item.sizeBytes,
                        error: L10n.string("uninstall.error.appNotRemoved")
                    )
                )
            }
        }

        let leftoverReport =
            eligibleLeftoverTargets.isEmpty
            ? TrashBatchReport()
            : await trashService.trashItems(
                eligibleLeftoverTargets, requireIdentity: true, forceStopRunning: false)
        if auditLogError == nil { auditLogError = leftoverReport.auditLogError }

        var combinedReport = TrashBatchReport(
            items: appReport.items + leftoverReport.items + skippedLeftoverResults,
            auditLogError: auditLogError
        )

        // PHASE 3: Forget exclusive `.pkg` receipts ONLY for apps removed in Phase 1.
        var pkgForgetResults: [CommandActionResult] = []
        if snapshot.forgetPkgReceipts {
            let receiptsToForget = Array(
                Set(
                    removedAppPaths.flatMap { snapshot.receiptsByAppPath[$0] ?? [] }
                )
            ).sorted()
            if !receiptsToForget.isEmpty {
                let forgetReport = await uninstallService.forgetPackages(receiptsToForget)
                if let results = forgetReport.pkgForgetResults { pkgForgetResults = results }
                if combinedReport.auditLogError == nil { combinedReport.auditLogError = forgetReport.auditLogError }
            }
        }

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
        trashPhase = .finished(combinedReport)
    }

    /// Closes the sheet (not while items are moving).
    func dismissTrashFlow() {
        guard trashPhase != .running else { return }
        planTask?.cancel()
        trashPhase = nil
        isScanningPlans = false
        trashCandidates = []
        trashCandidateIdentities = [:]
        leftoverIdentities = [:]
        leftoverOwners = [:]
        bundledUninstallerIdentities = [:]
        uninstallPlans = []
        planLeftovers = []
        selectedLeftoverPaths = []
        brewCaskSelectedAppPaths = []
        runningCandidatePaths = []
        bundledUninstallerResult = nil
        lastCaskResults = []
        lastPkgForgetResults = []
    }
}
