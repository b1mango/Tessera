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

/// State and strictly-audited Finder Trash flow for M6:
/// «Orphan Leftovers» (`AppOrphanService`) and «Startup Items» (`StartupItemsService`).
@MainActor
@Observable
final class AppsMaintenanceModel {
    var activeTab: AppsTab = .installed

    // MARK: Orphans

    private(set) var orphanReport = OrphanScanReport()
    private(set) var hasScannedOrphans = false
    private(set) var isScanningOrphans = false
    var orphanSearchText = ""
    var orphanSort: OrphanSort = .largest
    var selectedOrphanID: String?
    /// Orphan paths ticked by the user (ALWAYS empty by default).
    private(set) var checkedOrphanPaths: Set<String> = []

    // MARK: Startup items

    private(set) var startupItems: [StartupItem] = []
    private(set) var hasScannedStartup = false
    private(set) var isScanningStartup = false
    var startupSearchText = ""
    var startupCategoryFilter: StartupCategoryFilter = .all
    var startupBrokenOnly = false
    var selectedStartupID: String?
    /// Checked `StartupItem.id`s (ONLY items with `canTrash == true`).
    private(set) var checkedStartupIDs: Set<String> = []

    // MARK: Review & execution

    private(set) var trashPhase: MaintenanceTrashPhase?
    private(set) var trashKind: MaintenanceTrashKind?
    private(set) var trashCandidates: [MaintenanceTrashCandidate] = []

    // MARK: FDA & dependencies

    private(set) var fullDiskAccess: Bool?

    @ObservationIgnored let trashService: TrashService
    @ObservationIgnored let orphanService: AppOrphanService
    @ObservationIgnored let startupService: StartupItemsService
    @ObservationIgnored var installedAppsProvider: (@MainActor () -> (records: [AppRecord], ready: Bool))?

    @ObservationIgnored private var fdaEpoch: UInt64 = 0
    @ObservationIgnored private var orphanTask: Task<Void, Never>?
    @ObservationIgnored private var startupTask: Task<Void, Never>?
    @ObservationIgnored private var pendingOrphanScanWhenReady = false
    @ObservationIgnored private var pendingStartupScanWhenReady = false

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

    /// Called by `AppModel` whenever `AppsModel` completes an inventory scan or uninstall.
    func onInstalledAppsUpdated(ready: Bool) {
        guard ready else { return }
        if pendingOrphanScanWhenReady || hasScannedOrphans || activeTab == .orphans {
            scanOrphans()
        }
        if pendingStartupScanWhenReady || hasScannedStartup || activeTab == .startup {
            scanStartupItems()
        }
    }

    /// Mirrors M5 `AppsModel.updateFullDiskAccess` semantics:
    /// - Ignores `nil -> false` and repeated `false -> false` so startup scans
    ///   never stall and user checkboxes are never wiped.
    /// - On `true -> false`, cancels in-flight scans immediately via structured
    ///   concurrency, clears stale protected items & any unexecuted review sheet,
    ///   and re-scans under restricted permissions if already active/scanned.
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
            if trashPhase == .review {
                dismissTrashFlow()
            }
            if shouldRescanOrphans { scanOrphans() }
            if shouldRescanStartup { scanStartupItems() }
        }
    }

    // MARK: Scanning

    func scanOrphans() {
        let snapshot = installedAppsProvider?() ?? (records: [], ready: true)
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
            self.hasScannedOrphans = true
            self.isScanningOrphans = false
            let present = Set(report.items.map(\.path))
            let kept = self.checkedOrphanPaths.intersection(present)
            if kept != self.checkedOrphanPaths { self.checkedOrphanPaths = kept }
            if let selected = self.selectedOrphanID, !present.contains(selected) {
                self.selectedOrphanID = nil
            }
        }
    }

    func scanStartupItems() {
        let snapshot = installedAppsProvider?() ?? (records: [], ready: true)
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
            self.hasScannedStartup = true
            self.isScanningStartup = false
            let trashable = Set(items.filter(\.canTrash).map(\.id))
            let kept = self.checkedStartupIDs.intersection(trashable)
            if kept != self.checkedStartupIDs { self.checkedStartupIDs = kept }
            let present = Set(items.map(\.id))
            if let selected = self.selectedStartupID, !present.contains(selected) {
                self.selectedStartupID = nil
            }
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

    var selectedOrphan: OrphanItem? {
        guard let selectedOrphanID else { return nil }
        return orphanReport.items.first { $0.id == selectedOrphanID }
    }

    func canCheckOrphan(_ item: OrphanItem) -> Bool {
        trashService.rejection(for: item.url, resolveLinks: false) == nil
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
        orphanReport.items.filter { checkedOrphanPaths.contains($0.path) }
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
        visibleStartupItems.lazy.filter { $0.health == .broken && $0.canTrash }.count
    }

    var selectedStartupItem: StartupItem? {
        guard let selectedStartupID else { return nil }
        return startupItems.first { $0.id == selectedStartupID }
    }

    func canCheckStartup(_ item: StartupItem) -> Bool {
        item.canTrash && trashService.rejection(for: URL(fileURLWithPath: item.path), resolveLinks: false) == nil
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

    // MARK: Trash review & execution (Finder Trash only, frozen POSIX identities)

    func beginOrphanTrashReview(for items: [OrphanItem]? = nil) {
        guard trashPhase == nil else { return }
        let source = items ?? checkedOrphans
        guard !source.isEmpty else { return }
        var seen = Set<String>()
        var frozen: [MaintenanceTrashCandidate] = []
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
            } else if let captured, !captured.isSymlink {
                identity = captured
                rejectionMessage = nil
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
        trashPhase = .review
    }

    func beginStartupTrashReview(for items: [StartupItem]? = nil) {
        guard trashPhase == nil else { return }
        let source = (items ?? checkedStartupItems).filter(\.canTrash)
        guard !source.isEmpty else { return }
        var seen = Set<String>()
        var frozen: [MaintenanceTrashCandidate] = []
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
            } else if let captured, !captured.isSymlink, !captured.isDirectory {
                // LaunchAgents, LaunchDaemons and PrivilegedHelperTools are regular files.
                identity = captured
                rejectionMessage = nil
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
        trashPhase = .review
    }

    var hasVerifiedTrashCandidates: Bool {
        trashCandidates.contains(where: \.isVerified)
    }

    var trashCandidatesBytes: UInt64 {
        trashCandidates.reduce(0) { $0 &+ $1.sizeBytes }
    }

    var trashCandidatesRequireAdmin: Bool {
        trashCandidates.contains { $0.isVerified && $0.requiresAdmin }
    }

    func confirmTrash() {
        guard trashPhase == .review, hasVerifiedTrashCandidates else { return }
        Task { await performTrash() }
    }

    func performTrash() async {
        guard trashPhase == .review, !trashCandidates.isEmpty else { return }
        let snapshot = trashCandidates
        let kind = trashKind
        trashPhase = .running

        let targets = snapshot.map { candidate in
            TrashTarget(
                url: URL(fileURLWithPath: candidate.path),
                name: candidate.name,
                bytes: candidate.sizeBytes,
                expectedIdentity: candidate.isVerified ? candidate.expectedIdentity : nil
            )
        }
        let report = await trashService.trashItems(targets, requireIdentity: true, forceStopRunning: false)
        let removedPaths = Set(report.succeeded.map(\.path))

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
        trashPhase = .finished(report)
    }

    func dismissTrashFlow() {
        guard trashPhase != .running else { return }
        trashPhase = nil
        trashKind = nil
        trashCandidates = []
    }
}
