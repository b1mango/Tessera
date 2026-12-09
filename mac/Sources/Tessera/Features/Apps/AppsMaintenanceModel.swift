import AppKit
import Foundation
import Observation

/// Sub-tabs inside the «Apps» section.
enum AppsTab: String, CaseIterable, Identifiable, Sendable {
    case installed, orphans, startup

    var id: String { rawValue }
    var title: String { L10n.string("apps.tab.\(rawValue)") }
}

/// Sort order for orphan leftover items.
enum OrphanSort: String, CaseIterable, Identifiable, Sendable {
    case largest, name, kind

    var id: String { rawValue }
    var title: String { L10n.string("orphans.sort.\(rawValue)") }
}

/// Category filter for startup and background items.
enum StartupCategoryFilter: String, CaseIterable, Identifiable, Sendable {
    case all, launchAgents, launchDaemons, privilegedHelpers, loginAndExtensions

    var id: String { rawValue }
    var title: String { L10n.string("startup.filter.\(rawValue)") }

    func matches(_ category: StartupItemCategory) -> Bool {
        switch self {
        case .all: true
        case .launchAgents: category == .userLaunchAgent || category == .systemLaunchAgent
        case .launchDaemons: category == .systemLaunchDaemon
        case .privilegedHelpers: category == .privilegedHelper
        case .loginAndExtensions: category == .loginItem || category == .systemExtension
        }
    }
}

enum MaintenanceTrashKind: Equatable, Sendable {
    case orphans
    case startupItems
}

enum MaintenanceTrashPhase: Equatable, Sendable {
    case review
    case running
    case finished(TrashBatchReport)
}

/// One frozen item queued for the M6 Finder Trash review sheet.
struct MaintenanceTrashCandidate: Identifiable, Equatable, Sendable {
    let id: String
    let path: String
    let name: String
    let subtitle: String
    let badge: String
    let sizeBytes: UInt64
    let requiresAdmin: Bool
    let expectedIdentity: FileIdentity?
    let rejectionMessage: String?

    var isVerified: Bool { expectedIdentity != nil && rejectionMessage == nil }
}

/// Snapshot of installed apps + readiness + monotonic generation from `AppsModel`.
struct InstalledAppsSnapshot: Sendable {
    var records: [AppRecord]
    var ready: Bool
    var generation: UInt64
}

/// State and strictly-audited Finder Trash flow for M6:
/// «Orphan Leftovers» (`AppOrphanService`) and «Startup Items» (`StartupItemsService`).
@MainActor
@Observable
final class AppsMaintenanceModel {
    var activeTab: AppsTab = .installed

    @ObservationIgnored var onOrphansUpdated: (@MainActor () -> Void)?

    // MARK: Orphans

    private(set) var orphanReport = OrphanScanReport()
    private(set) var hasScannedOrphans = false
    private(set) var isScanningOrphans = false
    private(set) var orphanScanGeneration: UInt64 = 0
    private(set) var orphanScanVersion: UInt64 = 0
    var orphanSearchText = ""
    var orphanSort: OrphanSort = .largest
    var selectedOrphanID: String?
    /// Orphan paths ticked by the user (ALWAYS empty by default; only `canTrash == true`).
    private(set) var checkedOrphanPaths: Set<String> = []

    // MARK: Startup items

    private(set) var startupItems: [StartupItem] = []
    private(set) var hasScannedStartup = false
    private(set) var isScanningStartup = false
    private(set) var startupScanGeneration: UInt64 = 0
    private(set) var startupScanVersion: UInt64 = 0
    var startupSearchText = ""
    var startupCategoryFilter: StartupCategoryFilter = .all
    var startupBrokenOnly = false
    var selectedStartupID: String?
    /// Checked `StartupItem.id`s (ONLY items with `canTrash == true`).
    private(set) var checkedStartupIDs: Set<String> = []

    // MARK: Inventory readiness & review state

    private(set) var isInventoryReloading = false
    private(set) var latestInventoryGeneration: UInt64 = 0
    private(set) var trashPhase: MaintenanceTrashPhase?
    private(set) var trashKind: MaintenanceTrashKind?
    private(set) var trashCandidates: [MaintenanceTrashCandidate] = []
    private(set) var reviewInventoryGeneration: UInt64 = 0
    private(set) var reviewScanVersion: UInt64 = 0

    // MARK: FDA & dependencies

    private(set) var fullDiskAccess: Bool?

    @ObservationIgnored let trashService: TrashService
    @ObservationIgnored let orphanService: AppOrphanService
    @ObservationIgnored let startupService: StartupItemsService
    @ObservationIgnored var installedAppsProvider: (@MainActor () -> (records: [AppRecord], ready: Bool, generation: UInt64))?

    @ObservationIgnored private var fdaEpoch: UInt64 = 0
    @ObservationIgnored private var activeTrashBatchID: UInt64 = 0
    @ObservationIgnored private var orphanTask: Task<Void, Never>?
    @ObservationIgnored private var startupTask: Task<Void, Never>?
    @ObservationIgnored private var pendingOrphanScanWhenReady = false
    @ObservationIgnored private var pendingStartupScanWhenReady = false
    @ObservationIgnored private var reviewOrphansByPath: [String: OrphanItem] = [:]
    @ObservationIgnored private var reviewStartupByID: [String: StartupItem] = [:]

    init(
        trashService: TrashService = TrashService(),
        orphanService: AppOrphanService = AppOrphanService(),
        startupService: StartupItemsService = StartupItemsService(),
        fullDiskAccess: Bool? = nil
    ) {
        self.trashService = trashService
        self.orphanService = orphanService
        self.startupService = startupService
        self.fullDiskAccess = fullDiskAccess
    }

    private var effectiveOrphanService: AppOrphanService {
        var scanner = orphanService
        scanner.hasFullDiskAccess = (fullDiskAccess == true) && orphanService.hasFullDiskAccess
        return scanner
    }

    private var effectiveStartupService: StartupItemsService {
        var scanner = startupService
        scanner.hasFullDiskAccess = (fullDiskAccess == true) && startupService.hasFullDiskAccess
        return scanner
    }

    private func currentInventorySnapshot() -> InstalledAppsSnapshot {
        if let raw = installedAppsProvider?() {
            return InstalledAppsSnapshot(records: raw.records, ready: raw.ready, generation: raw.generation)
        }
        return InstalledAppsSnapshot(records: [], ready: true, generation: latestInventoryGeneration)
    }

    // MARK: Tab activation & lifecycle

    func activateTab(_ tab: AppsTab) {
        activeTab = tab
        switch tab {
        case .installed:
            break
        case .orphans:
            if !hasScannedOrphans && !isScanningOrphans {
                scanOrphans()
            }
        case .startup:
            if !hasScannedStartup && !isScanningStartup {
                scanStartupItems()
            }
        }
    }

    /// Called by `AppModel` whenever `AppsModel` starts or finishes a reload.
    func onInstalledAppsUpdated(ready: Bool, generation: UInt64 = 0) {
        isInventoryReloading = !ready
        latestInventoryGeneration = generation
        guard ready else { return }
        if pendingOrphanScanWhenReady || hasScannedOrphans || activeTab == .orphans {
            scanOrphans()
        }
        if pendingStartupScanWhenReady || hasScannedStartup || activeTab == .startup {
            scanStartupItems()
        }
    }

    /// Mirrors M5 `AppsModel.updateFullDiskAccess` semantics and strictly bounds
    /// every scan and trash batch by `fdaEpoch`:
    /// - Ignores `nil -> false` and repeated `false -> false` so startup scans
    ///   never stall and user checkboxes are never wiped.
    /// - On `true -> false`, cancels in-flight scans immediately, clears all
    ///   protected scan & UI state (including `.review` and `.finished` sheets,
    ///   and clears `.running` candidates while preventing stale backfill when
    ///   an already-dispatched Finder call returns).
    func updateFullDiskAccess(_ granted: Bool?) {
        let previous = fullDiskAccess
        guard previous != granted else { return }
        let wasGranted = previous == true
        let isNowGranted = granted == true
        fullDiskAccess = granted
        guard wasGranted != isNowGranted else { return }

        fdaEpoch &+= 1
        let shouldRescanOrphans = hasScannedOrphans || isScanningOrphans || activeTab == .orphans
        let shouldRescanStartup = hasScannedStartup || isScanningStartup || activeTab == .startup

        if isNowGranted {
            if shouldRescanOrphans { scanOrphans() }
            if shouldRescanStartup { scanStartupItems() }
        } else {
            orphanTask?.cancel()
            orphanTask = nil
            startupTask?.cancel()
            startupTask = nil
            isScanningOrphans = false
            isScanningStartup = false
            orphanReport = OrphanScanReport()
            checkedOrphanPaths = []
            selectedOrphanID = nil
            startupItems = []
            checkedStartupIDs = []
            selectedStartupID = nil
            // Scrub protected paths from UI regardless of review/running/finished phase.
            // Already-dispatched Finder calls still record their real audit entry on disk,
            // and `batchID` + `batchEpoch` prevent them from clobbering any newer batch.
            activeTrashBatchID &+= 1
            trashCandidates = []
            reviewOrphansByPath = [:]
            reviewStartupByID = [:]
            if trashPhase != nil {
                trashPhase = nil
                trashKind = nil
            }
            if shouldRescanOrphans { scanOrphans() }
            if shouldRescanStartup { scanStartupItems() }
        }
    }

    // MARK: Scanning

    func scanOrphans() {
        let snapshot = currentInventorySnapshot()
        isInventoryReloading = !snapshot.ready
        latestInventoryGeneration = snapshot.generation
        guard snapshot.ready else {
            pendingOrphanScanWhenReady = true
            isScanningOrphans = true
            return
        }
        pendingOrphanScanWhenReady = false
        orphanTask?.cancel()
        isScanningOrphans = true
        let epoch = fdaEpoch
        let scanner = effectiveOrphanService
        let installedApps = snapshot.records
        let generation = snapshot.generation
        orphanTask = Task {
            let report = await withTaskGroup(of: OrphanScanReport?.self) { group in
                group.addTask(priority: .userInitiated) {
                    guard !Task.isCancelled else { return nil }
                    return scanner.scan(installedApps: installedApps)
                }
                for await result in group {
                    return result
                }
                return nil
            }
            guard !Task.isCancelled, self.fdaEpoch == epoch, let report else { return }
            self.orphanReport = report
            self.orphanScanGeneration = generation
            self.orphanScanVersion &+= 1
            self.hasScannedOrphans = true
            self.isScanningOrphans = false
            let trashable = Set(report.items.filter { self.canCheckOrphan($0) }.map(\.path))
            let kept = self.checkedOrphanPaths.intersection(trashable)
            if kept != self.checkedOrphanPaths { self.checkedOrphanPaths = kept }
            let present = Set(report.items.map(\.path))
            if let selected = self.selectedOrphanID, !present.contains(selected) {
                self.selectedOrphanID = nil
            }
            if self.trashPhase == .review && self.trashKind == .orphans {
                self.revalidateOpenOrphanReview(against: report.items, generation: generation)
            }
            self.onOrphansUpdated?()
        }
    }

    func scanStartupItems() {
        let snapshot = currentInventorySnapshot()
        isInventoryReloading = !snapshot.ready
        latestInventoryGeneration = snapshot.generation
        guard snapshot.ready else {
            pendingStartupScanWhenReady = true
            isScanningStartup = true
            return
        }
        pendingStartupScanWhenReady = false
        startupTask?.cancel()
        isScanningStartup = true
        let epoch = fdaEpoch
        let scanner = effectiveStartupService
        let installedApps = snapshot.records
        let generation = snapshot.generation
        startupTask = Task {
            let items = await withTaskGroup(of: [StartupItem]?.self) { group in
                group.addTask(priority: .userInitiated) {
                    guard !Task.isCancelled else { return nil }
                    return scanner.scan(installedApps: installedApps)
                }
                for await result in group {
                    return result
                }
                return nil
            }
            guard !Task.isCancelled, self.fdaEpoch == epoch, let items else { return }
            self.startupItems = items
            self.startupScanGeneration = generation
            self.startupScanVersion &+= 1
            self.hasScannedStartup = true
            self.isScanningStartup = false
            let trashable = Set(items.filter { self.canCheckStartup($0) }.map(\.id))
            let kept = self.checkedStartupIDs.intersection(trashable)
            if kept != self.checkedStartupIDs { self.checkedStartupIDs = kept }
            let present = Set(items.map(\.id))
            if let selected = self.selectedStartupID, !present.contains(selected) {
                self.selectedStartupID = nil
            }
            if self.trashPhase == .review && self.trashKind == .startupItems {
                self.revalidateOpenStartupReview(against: items, generation: generation)
            }
        }
    }

    private func revalidateOpenOrphanReview(against freshItems: [OrphanItem], generation: UInt64) {
        let byPath = Dictionary(uniqueKeysWithValues: freshItems.map { ($0.path, $0) })
        reviewInventoryGeneration = generation
        reviewScanVersion = orphanScanVersion
        trashCandidates = trashCandidates.map { candidate in
            guard let fresh = byPath[candidate.path],
                fresh.canTrash,
                let freshID = fresh.fileIdentity,
                !freshID.isSymlink,
                freshID == candidate.expectedIdentity
            else {
                reviewOrphansByPath[candidate.path] = nil
                return MaintenanceTrashCandidate(
                    id: candidate.id,
                    path: candidate.path,
                    name: candidate.name,
                    subtitle: candidate.subtitle,
                    badge: candidate.badge,
                    sizeBytes: candidate.sizeBytes,
                    requiresAdmin: candidate.requiresAdmin,
                    expectedIdentity: nil,
                    rejectionMessage: L10n.string("orphans.error.nowLive")
                )
            }
            reviewOrphansByPath[candidate.path] = fresh
            return candidate
        }
    }

    private func revalidateOpenStartupReview(against freshItems: [StartupItem], generation: UInt64) {
        let byID = Dictionary(uniqueKeysWithValues: freshItems.map { ($0.id, $0) })
        reviewInventoryGeneration = generation
        reviewScanVersion = startupScanVersion
        trashCandidates = trashCandidates.map { candidate in
            guard let fresh = byID[candidate.id],
                fresh.canTrash,
                let freshID = fresh.fileIdentity,
                !freshID.isSymlink,
                !freshID.isDirectory,
                freshID == candidate.expectedIdentity
            else {
                reviewStartupByID[candidate.id] = nil
                return MaintenanceTrashCandidate(
                    id: candidate.id,
                    path: candidate.path,
                    name: candidate.name,
                    subtitle: candidate.subtitle,
                    badge: candidate.badge,
                    sizeBytes: candidate.sizeBytes,
                    requiresAdmin: candidate.requiresAdmin,
                    expectedIdentity: nil,
                    rejectionMessage: L10n.string("startup.error.noLongerEligible")
                )
            }
            reviewStartupByID[candidate.id] = fresh
            return candidate
        }
    }

    // MARK: Orphan filtering, selection & checkboxes

    var visibleOrphans: [OrphanItem] {
        let query = orphanSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered = query.isEmpty
            ? orphanReport.items
            : orphanReport.items.filter { item in
                item.name.localizedCaseInsensitiveContains(query)
                    || item.identifier.localizedCaseInsensitiveContains(query)
                    || item.path.localizedCaseInsensitiveContains(query)
                    || item.kind.title.localizedCaseInsensitiveContains(query)
            }
        switch orphanSort {
        case .largest:
            return filtered.sorted { $0.sizeBytes == $1.sizeBytes ? $0.path < $1.path : $0.sizeBytes > $1.sizeBytes }
        case .name:
            return filtered.sorted {
                let cmp = $0.name.localizedCaseInsensitiveCompare($1.name)
                return cmp == .orderedSame ? $0.path < $1.path : cmp == .orderedAscending
            }
        case .kind:
            return filtered.sorted {
                if $0.kind.title != $1.kind.title { return $0.kind.title < $1.kind.title }
                return $0.sizeBytes == $1.sizeBytes ? $0.path < $1.path : $0.sizeBytes > $1.sizeBytes
            }
        }
    }

    var trashableVisibleOrphanCount: Int {
        visibleOrphans.lazy.filter(canCheckOrphan).count
    }

    var selectedOrphan: OrphanItem? {
        guard let selectedOrphanID else { return nil }
        return orphanReport.items.first { $0.id == selectedOrphanID }
    }

    func canCheckOrphan(_ item: OrphanItem) -> Bool {
        item.canTrash && item.fileIdentity != nil
            && trashService.rejection(for: item.url, resolveLinks: false) == nil
    }

    func isOrphanChecked(_ item: OrphanItem) -> Bool {
        checkedOrphanPaths.contains(item.path)
    }

    func setOrphanChecked(_ item: OrphanItem, _ checked: Bool) {
        if checked {
            guard canCheckOrphan(item) else { return }
            checkedOrphanPaths.insert(item.path)
        } else {
            checkedOrphanPaths.remove(item.path)
        }
    }

    func toggleOrphanChecked(_ item: OrphanItem) {
        setOrphanChecked(item, !isOrphanChecked(item))
    }

    func checkAllVisibleOrphans() {
        checkedOrphanPaths.formUnion(visibleOrphans.filter(canCheckOrphan).map(\.path))
    }

    func uncheckAllOrphans() {
        if !checkedOrphanPaths.isEmpty { checkedOrphanPaths = [] }
    }

    var checkedOrphans: [OrphanItem] {
        orphanReport.items.filter { checkedOrphanPaths.contains($0.path) && $0.canTrash }
            .sorted { $0.sizeBytes > $1.sizeBytes }
    }

    var checkedOrphansBytes: UInt64 {
        checkedOrphans.reduce(0) { $0 &+ $1.sizeBytes }
    }

    // MARK: Startup filtering, selection & checkboxes

    var visibleStartupItems: [StartupItem] {
        let query = startupSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return startupItems.filter { item in
            guard startupCategoryFilter.matches(item.category) else { return false }
            if startupBrokenOnly && item.health != .broken { return false }
            guard !query.isEmpty else { return true }
            return item.name.localizedCaseInsensitiveContains(query)
                || item.label.localizedCaseInsensitiveContains(query)
                || item.path.localizedCaseInsensitiveContains(query)
                || (item.executablePath?.localizedCaseInsensitiveContains(query) == true)
                || (item.owningAppName?.localizedCaseInsensitiveContains(query) == true)
                || item.category.title.localizedCaseInsensitiveContains(query)
        }
    }

    var brokenStartupCount: Int {
        startupItems.lazy.filter { $0.health == .broken }.count
    }

    var trashableVisibleBrokenStartupCount: Int {
        visibleStartupItems.lazy.filter { $0.health == .broken && self.canCheckStartup($0) }.count
    }

    var selectedStartupItem: StartupItem? {
        guard let selectedStartupID else { return nil }
        return startupItems.first { $0.id == selectedStartupID }
    }

    func canCheckStartup(_ item: StartupItem) -> Bool {
        item.canTrash && item.fileIdentity != nil
            && trashService.rejection(for: URL(fileURLWithPath: item.path), resolveLinks: false) == nil
    }

    func isStartupChecked(_ item: StartupItem) -> Bool {
        checkedStartupIDs.contains(item.id)
    }

    func setStartupChecked(_ item: StartupItem, _ checked: Bool) {
        if checked {
            guard canCheckStartup(item) else { return }
            checkedStartupIDs.insert(item.id)
        } else {
            checkedStartupIDs.remove(item.id)
        }
    }

    func toggleStartupChecked(_ item: StartupItem) {
        setStartupChecked(item, !isStartupChecked(item))
    }

    func checkAllVisibleBrokenStartup() {
        checkedStartupIDs.formUnion(
            visibleStartupItems.filter { $0.health == .broken && canCheckStartup($0) }.map(\.id)
        )
    }

    func uncheckAllStartup() {
        if !checkedStartupIDs.isEmpty { checkedStartupIDs = [] }
    }

    var checkedStartupItems: [StartupItem] {
        startupItems.filter { checkedStartupIDs.contains($0.id) && $0.canTrash }
    }

    var checkedStartupBytes: UInt64 {
        checkedStartupItems.reduce(0) { $0 &+ $1.sizeBytes }
    }

    /// FDA-safe check for whether a startup item (or its owning app) can be
    /// revealed in Finder without probing protected folders when FDA is off.
    func revealablePath(for item: StartupItem) -> String? {
        let paths = LibraryScanPaths(
            home: LibraryScanPaths.standardized(startupService.home),
            hasFullDiskAccess: (fullDiskAccess == true) && startupService.hasFullDiskAccess
        )
        if !item.path.contains("#"),
            paths.canInspect(item.path),
            FileManager.default.fileExists(atPath: item.path)
        {
            return item.path
        }
        if let owner = item.owningAppPath,
            paths.canInspect(owner),
            FileManager.default.fileExists(atPath: owner)
        {
            return owner
        }
        return nil
    }

    // MARK: Trash review & execution (Finder Trash only, scan-bound POSIX identities)

    func beginOrphanTrashReview(for items: [OrphanItem]? = nil) {
        guard trashPhase == nil else { return }
        let source = (items ?? checkedOrphans).filter(\.canTrash)
        guard !source.isEmpty else { return }
        var seen = Set<String>()
        var frozen: [MaintenanceTrashCandidate] = []
        var itemsByPath: [String: OrphanItem] = [:]
        for item in source {
            let standardized = item.url.standardizedFileURL.path
            guard seen.insert(standardized).inserted else { continue }
            let rejection = trashService.rejection(for: item.url, resolveLinks: true)
            let captured = FileIdentity.capture(atPath: item.path)
            let identity: FileIdentity?
            let rejectionMessage: String?
            if let rejection {
                identity = nil
                rejectionMessage = rejection.message
            } else if let scanID = item.fileIdentity,
                let captured,
                !captured.isSymlink,
                captured == scanID
            {
                identity = captured
                rejectionMessage = nil
                itemsByPath[item.path] = item
            } else if item.fileIdentity != nil, captured != nil {
                identity = nil
                rejectionMessage = TrashRejection.identityChanged.message
            } else {
                identity = nil
                rejectionMessage = TrashRejection.unverifiedIdentity.message
            }
            frozen.append(
                MaintenanceTrashCandidate(
                    id: item.id,
                    path: item.path,
                    name: item.name,
                    subtitle: item.reasonText,
                    badge: item.kind.title,
                    sizeBytes: item.sizeBytes,
                    requiresAdmin: item.requiresAdmin || TrashService.mayRequireElevation(for: item.url),
                    expectedIdentity: identity,
                    rejectionMessage: rejectionMessage
                )
            )
        }
        guard !frozen.isEmpty else { return }
        trashKind = .orphans
        trashCandidates = frozen
        reviewOrphansByPath = itemsByPath
        reviewStartupByID = [:]
        reviewInventoryGeneration = orphanScanGeneration
        reviewScanVersion = orphanScanVersion
        trashPhase = .review
    }

    func beginStartupTrashReview(for items: [StartupItem]? = nil) {
        guard trashPhase == nil else { return }
        let source = (items ?? checkedStartupItems).filter(\.canTrash)
        guard !source.isEmpty else { return }
        var seen = Set<String>()
        var frozen: [MaintenanceTrashCandidate] = []
        var itemsByID: [String: StartupItem] = [:]
        for item in source {
            let url = URL(fileURLWithPath: item.path)
            let standardized = url.standardizedFileURL.path
            guard seen.insert(standardized).inserted else { continue }
            let rejection = trashService.rejection(for: url, resolveLinks: true)
            let captured = FileIdentity.capture(atPath: item.path)
            let identity: FileIdentity?
            let rejectionMessage: String?
            if let rejection {
                identity = nil
                rejectionMessage = rejection.message
            } else if let scanID = item.fileIdentity,
                let captured,
                !captured.isSymlink,
                !captured.isDirectory,
                captured == scanID
            {
                // LaunchAgents, LaunchDaemons and PrivilegedHelperTools must match their
                // scan-time regular-file identity so a pre-review swap cannot inherit `canTrash`.
                identity = captured
                rejectionMessage = nil
                itemsByID[item.id] = item
            } else if item.fileIdentity != nil, captured != nil {
                identity = nil
                rejectionMessage = TrashRejection.identityChanged.message
            } else {
                identity = nil
                rejectionMessage = TrashRejection.unverifiedIdentity.message
            }
            frozen.append(
                MaintenanceTrashCandidate(
                    id: item.id,
                    path: item.path,
                    name: item.name,
                    subtitle: item.reasonText,
                    badge: item.category.title,
                    sizeBytes: item.sizeBytes,
                    requiresAdmin: item.requiresAdmin || TrashService.mayRequireElevation(for: url),
                    expectedIdentity: identity,
                    rejectionMessage: rejectionMessage
                )
            )
        }
        guard !frozen.isEmpty else { return }
        trashKind = .startupItems
        trashCandidates = frozen
        reviewStartupByID = itemsByID
        reviewOrphansByPath = [:]
        reviewInventoryGeneration = startupScanGeneration
        reviewScanVersion = startupScanVersion
        trashPhase = .review
    }

    var hasVerifiedTrashCandidates: Bool {
        trashCandidates.contains(where: \.isVerified)
    }

    /// True only when candidates are verified AND neither the app inventory nor
    /// the corresponding maintenance scan is stale or reloading.
    var canConfirmTrash: Bool {
        guard trashPhase == .review, hasVerifiedTrashCandidates else { return false }
        let snapshot = currentInventorySnapshot()
        guard snapshot.ready, !isInventoryReloading, snapshot.generation == reviewInventoryGeneration else {
            return false
        }
        switch trashKind {
        case .orphans: return !isScanningOrphans && orphanScanVersion == reviewScanVersion
        case .startupItems: return !isScanningStartup && startupScanVersion == reviewScanVersion
        case nil: return false
        }
    }

    var trashCandidatesBytes: UInt64 {
        trashCandidates.reduce(0) { $0 &+ $1.sizeBytes }
    }

    var trashCandidatesRequireAdmin: Bool {
        trashCandidates.contains { $0.isVerified && $0.requiresAdmin }
    }

    func confirmTrash() {
        guard canConfirmTrash else { return }
        Task { await performTrash() }
    }

    func performTrash() async {
        guard canConfirmTrash, !trashCandidates.isEmpty else { return }
        let batchEpoch = fdaEpoch
        activeTrashBatchID &+= 1
        let batchID = activeTrashBatchID
        let batchInventoryGeneration = reviewInventoryGeneration
        let batchScanVersion = reviewScanVersion
        let snapshot = trashCandidates
        let kind = trashKind
        let inventory = currentInventorySnapshot()
        guard inventory.ready, inventory.generation == batchInventoryGeneration else { return }
        let orphanScanner = effectiveOrphanService
        let startupScanner = effectiveStartupService
        trashPhase = .running

        // Live pre-execution revalidation reusing the FULL scanner rules (including
        // path-component & installed-zap-rule overlap) in a single pass off the main actor.
        let eligibilityMap = await withTaskGroup(of: [String: Bool].self) { group in
            group.addTask(priority: .userInitiated) {
                guard !Task.isCancelled else { return [:] }
                var results: [String: Bool] = [:]
                switch kind {
                case .orphans:
                    let freshReport = orphanScanner.scan(installedApps: inventory.records)
                    let byPath = Dictionary(uniqueKeysWithValues: freshReport.items.map { ($0.path, $0) })
                    for candidate in snapshot where candidate.isVerified {
                        guard let fresh = byPath[candidate.path],
                            fresh.canTrash,
                            let expected = candidate.expectedIdentity,
                            !expected.isSymlink,
                            fresh.fileIdentity == expected,
                            FileIdentity.capture(atPath: candidate.path) == expected
                        else {
                            results[candidate.id] = false
                            continue
                        }
                        results[candidate.id] = true
                    }
                case .startupItems:
                    let freshItems = startupScanner.scan(installedApps: inventory.records)
                    let byID = Dictionary(uniqueKeysWithValues: freshItems.map { ($0.id, $0) })
                    for candidate in snapshot where candidate.isVerified {
                        guard let fresh = byID[candidate.id],
                            fresh.canTrash,
                            let expected = candidate.expectedIdentity,
                            !expected.isSymlink,
                            !expected.isDirectory,
                            fresh.fileIdentity == expected,
                            FileIdentity.capture(atPath: candidate.path) == expected
                        else {
                            results[candidate.id] = false
                            continue
                        }
                        results[candidate.id] = true
                    }
                case nil:
                    break
                }
                return results
            }
            for await map in group { return map }
            return [:]
        }

        // If FDA changed while revalidating, abort BEFORE handing anything to Finder
        // and only clear `.running` if this exact batch still owns the active sheet.
        guard self.fdaEpoch == batchEpoch && self.activeTrashBatchID == batchID else {
            if self.activeTrashBatchID == batchID && self.trashPhase == .running {
                self.trashPhase = nil
                self.trashKind = nil
                self.trashCandidates = []
                self.reviewOrphansByPath = [:]
                self.reviewStartupByID = [:]
            }
            return
        }

        // Re-check inventory and maintenance scan versions right before dispatch;
        // if either changed while revalidating, return to `.review` (revalidating
        // candidates against the newer scan) instead of handing stale items to Finder.
        let postInventory = currentInventorySnapshot()
        let scanStillCurrent: Bool = {
            switch kind {
            case .orphans: !isScanningOrphans && orphanScanVersion == batchScanVersion
            case .startupItems: !isScanningStartup && startupScanVersion == batchScanVersion
            case nil: false
            }
        }()
        guard postInventory.ready,
            !isInventoryReloading,
            postInventory.generation == batchInventoryGeneration,
            scanStillCurrent
        else {
            trashPhase = .review
            switch kind {
            case .orphans:
                if !isScanningOrphans {
                    revalidateOpenOrphanReview(against: orphanReport.items, generation: orphanScanGeneration)
                }
            case .startupItems:
                if !isScanningStartup {
                    revalidateOpenStartupReview(against: startupItems, generation: startupScanGeneration)
                }
            case nil:
                break
            }
            return
        }

        var eligibleTargets: [TrashTarget] = []
        var skippedResults: [TrashItemResult] = []
        for candidate in snapshot {
            if !candidate.isVerified {
                skippedResults.append(
                    TrashItemResult(
                        path: candidate.path,
                        name: candidate.name,
                        bytes: candidate.sizeBytes,
                        error: candidate.rejectionMessage ?? TrashRejection.unverifiedIdentity.message
                    )
                )
                continue
            }
            if eligibilityMap[candidate.id] != true {
                skippedResults.append(
                    TrashItemResult(
                        path: candidate.path,
                        name: candidate.name,
                        bytes: candidate.sizeBytes,
                        error: L10n.string(
                            kind == .orphans ? "orphans.error.nowLive" : "startup.error.noLongerEligible")
                    )
                )
                continue
            }
            eligibleTargets.append(
                TrashTarget(
                    url: URL(fileURLWithPath: candidate.path),
                    name: candidate.name,
                    bytes: candidate.sizeBytes,
                    expectedIdentity: candidate.expectedIdentity
                )
            )
        }

        let trashReport =
            eligibleTargets.isEmpty
            ? TrashBatchReport()
            : await trashService.trashItems(
                eligibleTargets,
                requireIdentity: true,
                forceStopRunning: false,
                shouldContinue: { [weak self] in self?.fdaEpoch == batchEpoch }
            )

        // If FDA changed while Finder was running, do NOT backfill stale state or
        // republish protected paths; only clear `.running` if this exact batch still owns it.
        guard self.fdaEpoch == batchEpoch && self.activeTrashBatchID == batchID else {
            if self.activeTrashBatchID == batchID && self.trashPhase == .running {
                self.trashPhase = nil
                self.trashKind = nil
                self.trashCandidates = []
                self.reviewOrphansByPath = [:]
                self.reviewStartupByID = [:]
            }
            return
        }

        let combinedReport = TrashBatchReport(
            items: trashReport.items + skippedResults,
            auditLogError: trashReport.auditLogError
        )
        let removedPaths = Set(trashReport.succeeded.map(\.path))

        if !removedPaths.isEmpty {
            switch kind {
            case .orphans:
                checkedOrphanPaths.subtract(removedPaths)
                let remaining = orphanReport.items.filter { !removedPaths.contains($0.path) }
                orphanReport = OrphanScanReport(
                    items: remaining,
                    totalBytes: remaining.reduce(0) { $0 &+ $1.sizeBytes },
                    skippedProtectedLocations: orphanReport.skippedProtectedLocations
                )
                if let selected = selectedOrphanID, removedPaths.contains(selected) {
                    selectedOrphanID = nil
                }
            case .startupItems:
                let remaining = startupItems.filter { !removedPaths.contains($0.path) }
                startupItems = remaining
                let validIDs = Set(remaining.map(\.id))
                checkedStartupIDs.formIntersection(validIDs)
                if let selected = selectedStartupID, !validIDs.contains(selected) {
                    selectedStartupID = nil
                }
            case nil:
                break
            }
        }
        trashPhase = .finished(combinedReport)
    }

    func dismissTrashFlow() {
        guard trashPhase != .running else { return }
        trashPhase = nil
        trashKind = nil
        trashCandidates = []
        reviewOrphansByPath = [:]
        reviewStartupByID = [:]
    }
}
