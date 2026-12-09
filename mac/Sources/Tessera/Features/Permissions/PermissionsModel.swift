import AppKit
import Foundation
import Observation

/// Grouping perspective in the «Permissions» section.
enum PermissionsViewMode: String, CaseIterable, Identifiable, Sendable {
    case byService, byApp

    var id: String { rawValue }
    var title: String { L10n.string("permissions.viewMode.\(rawValue)") }
}

/// Quick audit filters for TCC entries.
enum PermissionsFilter: String, CaseIterable, Identifiable, Sendable {
    case all, highRiskDormant, orphans, highRisk, allowedOnly

    var id: String { rawValue }
    var title: String { L10n.string("permissions.filter.\(rawValue)") }

    func matches(_ entry: TCCEntry) -> Bool {
        switch self {
        case .all: true
        case .highRiskDormant: entry.isHighRiskDormant
        case .orphans: entry.isOrphan
        case .highRisk: entry.descriptor.isHighRisk
        case .allowedOnly: entry.authState == .allowed || entry.authState == .limited
        }
    }
}

/// Grouped service bucket for `.byService` view mode.
struct TCCServiceGroup: Identifiable, Sendable {
    var id: String { descriptor.rawService }
    let descriptor: TCCServiceDescriptor
    let entries: [TCCEntry]

    var orphanCount: Int { entries.lazy.filter(\.isOrphan).count }
    var dormantCount: Int { entries.lazy.filter(\.isHighRiskDormant).count }
}

/// Grouped application/client bucket for `.byApp` view mode.
struct TCCAppGroup: Identifiable, Sendable {
    let id: String
    let title: String
    let subtitle: String
    let isOrphan: Bool
    let isApple: Bool
    let isTessera: Bool
    let entries: [TCCEntry]

    var dormantCount: Int { entries.lazy.filter(\.isHighRiskDormant).count }
}

/// Batch reset result summary for multiple revocable TCC entries.
struct PermissionsBatchResetResult: Equatable, Sendable {
    let total: Int
    let succeeded: Int
    let failedMessages: [String]
    let auditLogError: String?
}

/// Modal confirmation or result sheet for `tccutil reset`.
enum PermissionsActionSheet: Equatable, Sendable {
    case confirmResetApp(TCCEntry)
    case confirmResetBatch([TCCEntry])
    case confirmResetWholeService(descriptor: TCCServiceDescriptor, orphanCount: Int, affectedCount: Int)
    case result(CommandActionResult)
    case batchResult(PermissionsBatchResetResult)
}

/// State and strictly audited `tccutil reset` flow for the «Permissions» section (M7 / v0.3).
@MainActor
@Observable
final class PermissionsModel {
    var viewMode: PermissionsViewMode = .byApp
    var filter: PermissionsFilter = .all
    var searchText = ""
    var selectedEntryID: String?
    var checkedEntryIDs: Set<String> = []
    var uninstalledHistoryExpanded = false

    private(set) var report = TCCAuditReport()
    private(set) var hasScanned = false
    private(set) var isScanning = false
    private(set) var isExecutingReset = false
    private(set) var batchProgressCompleted = 0
    private(set) var batchProgressTotal = 0
    private(set) var activeSheet: PermissionsActionSheet?
    private(set) var fullDiskAccess: Bool?
    private(set) var isActive = false

    @ObservationIgnored private var appIconCache: [String: NSImage] = [:]

    @ObservationIgnored let auditService: TCCAuditService
    @ObservationIgnored let resetService: TCCResetService
    @ObservationIgnored var installedAppsProvider: (@MainActor () -> (records: [AppRecord], ready: Bool, generation: UInt64))?
    /// Invoked immediately after a whole-service `SystemPolicyAllFiles` reset succeeds
    /// so `SystemStatusModel` re-probes FDA right away without waiting for window activation.
    @ObservationIgnored var onFullDiskAccessInvalidated: (@MainActor () -> Void)?

    @ObservationIgnored private var fdaEpoch: UInt64 = 0
    @ObservationIgnored private var activeResetID: UInt64 = 0
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var pendingScanWhenReady = false

    init(
        auditService: TCCAuditService = TCCAuditService(hasFullDiskAccess: false),
        resetService: TCCResetService = TCCResetService(),
        fullDiskAccess: Bool? = nil
    ) {
        self.auditService = auditService
        self.resetService = resetService
        self.fullDiskAccess = fullDiskAccess
    }

    private var effectiveAuditService: TCCAuditService {
        var scanner = auditService
        scanner.hasFullDiskAccess = (fullDiskAccess == true)
        return scanner
    }

    // MARK: Lifecycle & FDA gating

    func activate() {
        isActive = true
        guard fullDiskAccess == true else { return }
        if !hasScanned && !isScanning {
            scan()
        }
    }

    func onInstalledAppsUpdated(ready: Bool) {
        guard ready, fullDiskAccess == true else { return }
        if pendingScanWhenReady || hasScanned || isActive {
            scan()
        }
    }

    /// Mirrors M5/M6 `fdaEpoch` semantics:
    /// - Ignores `nil -> false` and repeated `false -> false`.
    /// - On `true -> false`: cancels in-flight scans immediately, scrubs all
    ///   protected `TCC.db` entries and open sheets from UI, and invalidates
    ///   any in-flight reset result so stale protected info never reappears.
    /// - On `false/nil -> true`: scans automatically when active or previously scanned.
    func updateFullDiskAccess(_ granted: Bool?) {
        let previous = fullDiskAccess
        guard previous != granted else { return }
        let wasGranted = previous == true
        let isNowGranted = granted == true
        fullDiskAccess = granted
        guard wasGranted != isNowGranted else { return }

        fdaEpoch &+= 1
        if isNowGranted {
            if isActive || hasScanned || pendingScanWhenReady {
                scan()
            }
        } else {
            scanTask?.cancel()
            scanTask = nil
            pendingScanWhenReady = false
            isScanning = false
            hasScanned = false
            report = TCCAuditReport(requiresFullDiskAccess: true)
            selectedEntryID = nil
            checkedEntryIDs.removeAll()
            activeResetID &+= 1
            isExecutingReset = false
            batchProgressCompleted = 0
            batchProgressTotal = 0
            activeSheet = nil
        }
    }

    // MARK: Scanning

    func scan() {
        guard fullDiskAccess == true else {
            report = TCCAuditReport(requiresFullDiskAccess: true)
            isScanning = false
            hasScanned = false
            return
        }
        let snapshot = installedAppsProvider?() ?? (records: [], ready: true, generation: 0)
        guard snapshot.ready else {
            pendingScanWhenReady = true
            isScanning = true
            return
        }
        pendingScanWhenReady = false
        scanTask?.cancel()
        isScanning = true
        let epoch = fdaEpoch
        let scanner = effectiveAuditService
        let installedApps = snapshot.records
        scanTask = Task {
            let result = await withTaskGroup(of: TCCAuditReport?.self) { group in
                group.addTask(priority: .userInitiated) {
                    guard !Task.isCancelled else { return nil }
                    return scanner.scan(installedApps: installedApps)
                }
                for await report in group {
                    return report
                }
                return nil
            }
            guard !Task.isCancelled, self.fdaEpoch == epoch, let result else { return }
            self.report = result
            self.hasScanned = true
            self.isScanning = false
            let validIDs = Set(result.entries.map(\.id))
            if let selected = self.selectedEntryID, !validIDs.contains(selected) {
                self.selectedEntryID = nil
            }
            let batchableIDs = Set(result.entries.filter { $0.canResetClient && !$0.descriptor.isInputControl }.map(\.id))
            self.checkedEntryIDs.formIntersection(batchableIDs)
        }
    }

    // MARK: Filtering, Grouping & Summary

    var visibleEntries: [TCCEntry] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return report.entries.filter { entry in
            guard filter.matches(entry) else { return false }
            guard !query.isEmpty else { return true }
            return (entry.appName?.localizedCaseInsensitiveContains(query) == true)
                || entry.client.localizedCaseInsensitiveContains(query)
                || entry.descriptor.title.localizedCaseInsensitiveContains(query)
                || entry.rawService.localizedCaseInsensitiveContains(query)
                || (entry.indirectObject?.localizedCaseInsensitiveContains(query) == true)
        }
    }

    var serviceGroups: [TCCServiceGroup] {
        let grouped = Dictionary(grouping: visibleEntries, by: \.rawService)
        return grouped.values.compactMap { entries -> TCCServiceGroup? in
            guard let first = entries.first else { return nil }
            return TCCServiceGroup(descriptor: first.descriptor, entries: entries)
        }.sorted { lhs, rhs in
            if lhs.dormantCount != rhs.dormantCount { return lhs.dormantCount > rhs.dormantCount }
            if lhs.orphanCount != rhs.orphanCount { return lhs.orphanCount > rhs.orphanCount }
            if lhs.descriptor.isHighRisk != rhs.descriptor.isHighRisk { return lhs.descriptor.isHighRisk }
            return lhs.descriptor.title.localizedStandardCompare(rhs.descriptor.title) == .orderedAscending
        }
    }

    var appGroups: [TCCAppGroup] {
        let grouped = Dictionary(grouping: visibleEntries) { "\($0.clientType):\($0.client.lowercased())" }
        return grouped.compactMap { key, entries -> TCCAppGroup? in
            guard let first = entries.first else { return nil }
            let title = first.appName ?? first.client
            let subtitle = first.appName != nil ? first.client : (first.clientType == 1 ? L10n.string("permissions.clientType.binary") : first.client)
            return TCCAppGroup(
                id: key,
                title: title,
                subtitle: subtitle,
                isOrphan: entries.allSatisfy(\.isOrphan),
                isApple: entries.contains(where: \.isApple),
                isTessera: entries.contains(where: \.isTessera),
                entries: entries
            )
        }.sorted { lhs, rhs in
            if lhs.dormantCount != rhs.dormantCount { return lhs.dormantCount > rhs.dormantCount }
            if lhs.isOrphan != rhs.isOrphan { return lhs.isOrphan }
            if lhs.entries.count != rhs.entries.count { return lhs.entries.count > rhs.entries.count }
            return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
        }
    }

    var selectedEntry: TCCEntry? {
        guard let selectedEntryID else { return nil }
        return report.entries.first { $0.id == selectedEntryID }
    }

    var activeEntries: [TCCEntry] {
        visibleEntries.filter { !$0.isOrphan }
    }

    var orphanEntries: [TCCEntry] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return report.entries.filter { entry in
            guard entry.isOrphan else { return false }
            guard !query.isEmpty else { return true }
            return (entry.appName?.localizedCaseInsensitiveContains(query) == true)
                || entry.client.localizedCaseInsensitiveContains(query)
                || entry.descriptor.title.localizedCaseInsensitiveContains(query)
                || entry.rawService.localizedCaseInsensitiveContains(query)
        }
    }

    var activeServiceGroups: [TCCServiceGroup] {
        let grouped = Dictionary(grouping: activeEntries, by: \.rawService)
        return grouped.values.compactMap { entries -> TCCServiceGroup? in
            guard let first = entries.first else { return nil }
            return TCCServiceGroup(descriptor: first.descriptor, entries: entries)
        }.sorted { lhs, rhs in
            if lhs.dormantCount != rhs.dormantCount { return lhs.dormantCount > rhs.dormantCount }
            if lhs.descriptor.isHighRisk != rhs.descriptor.isHighRisk { return lhs.descriptor.isHighRisk }
            return lhs.descriptor.title.localizedStandardCompare(rhs.descriptor.title) == .orderedAscending
        }
    }

    var activeAppGroups: [TCCAppGroup] {
        let grouped = Dictionary(grouping: activeEntries) { "\($0.clientType):\($0.client.lowercased())" }
        return grouped.compactMap { key, entries -> TCCAppGroup? in
            guard let first = entries.first else { return nil }
            let title = first.appName ?? first.client
            let subtitle = first.appName != nil ? first.client : (first.clientType == 1 ? L10n.string("permissions.clientType.binary") : first.client)
            return TCCAppGroup(
                id: key,
                title: title,
                subtitle: subtitle,
                isOrphan: false,
                isApple: entries.contains(where: \.isApple),
                isTessera: entries.contains(where: \.isTessera),
                entries: entries
            )
        }.sorted { lhs, rhs in
            if lhs.dormantCount != rhs.dormantCount { return lhs.dormantCount > rhs.dormantCount }
            if lhs.isApple != rhs.isApple { return !lhs.isApple }
            if lhs.entries.count != rhs.entries.count { return lhs.entries.count > rhs.entries.count }
            return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
        }
    }

    var activeAppCount: Int {
        Set(report.entries.filter { !$0.isOrphan }.map { "\($0.clientType):\($0.client.lowercased())" }).count
    }

    var totalCount: Int { report.entries.count }
    var allowedCount: Int { report.entries.lazy.filter { $0.authState == .allowed || $0.authState == .limited }.count }
    var orphanCount: Int { report.entries.lazy.filter(\.isOrphan).count }
    var highRiskDormantCount: Int { report.entries.lazy.filter(\.isHighRiskDormant).count }

    /// Input-control permissions (`Accessibility`, `ListenEvent`, `PostEvent`) are
    /// excluded from batch revocation and require explicit single-item confirmation
    /// so keyboard/mouse helpers are never accidentally disabled in bulk.
    func canBatchReset(_ entry: TCCEntry) -> Bool {
        entry.canResetClient && !entry.descriptor.isInputControl
    }

    var checkedRevocableEntries: [TCCEntry] {
        report.entries.filter { checkedEntryIDs.contains($0.id) && canBatchReset($0) }
    }

    var revocableDormantEntries: [TCCEntry] {
        report.entries.filter { $0.isHighRiskDormant && canBatchReset($0) }
    }

    func toggleChecked(_ entry: TCCEntry) {
        guard canBatchReset(entry) else { return }
        if checkedEntryIDs.contains(entry.id) {
            checkedEntryIDs.remove(entry.id)
        } else {
            checkedEntryIDs.insert(entry.id)
        }
    }

    func selectAllRevocableDormant() {
        for entry in revocableDormantEntries {
            checkedEntryIDs.insert(entry.id)
        }
    }

    func clearChecked() {
        checkedEntryIDs.removeAll()
    }

    /// Returns a cached, downsampled 48×48px application icon for an installed app bundle
    /// (never returns a generic blue folder icon for `.app` bundles).
    func cachedAppIcon(forPath path: String?, isOrphan: Bool) -> NSImage {
        guard let path, !isOrphan else { return Self.genericAppIcon }
        if let hit = appIconCache[path] { return hit }
        let raw = NSWorkspace.shared.icon(forFile: path)
        let size = NSSize(width: 24, height: 24)
        let small = NSImage(size: size, flipped: false) { rect in
            raw.draw(in: rect)
            return true
        }
        if appIconCache.count > 256 { appIconCache.removeAll(keepingCapacity: true) }
        appIconCache[path] = small
        return small
    }

    private static let genericAppIcon: NSImage = {
        let icon = NSWorkspace.shared.icon(for: .applicationBundle)
        icon.size = NSSize(width: 24, height: 24)
        return icon
    }()

    /// FDA-safe Reveal-in-Finder path for a TCC entry's owning app or binary.
    func revealablePath(for entry: TCCEntry) -> String? {
        let home = LibraryScanPaths.standardized(FileManager.default.homeDirectoryForCurrentUser.path)
        let paths = LibraryScanPaths(home: home, hasFullDiskAccess: fullDiskAccess == true)
        if let appPath = entry.appPath, paths.canInspect(appPath), FileManager.default.fileExists(atPath: appPath) {
            return appPath
        }
        if entry.clientType == 1, entry.client.hasPrefix("/"),
            paths.canInspect(entry.client), FileManager.default.fileExists(atPath: entry.client)
        {
            return entry.client
        }
        return nil
    }

    // MARK: Reset actions

    func requestResetApp(_ entry: TCCEntry) {
        guard activeSheet == nil, !isExecutingReset, entry.canResetClient else { return }
        activeSheet = .confirmResetApp(entry)
    }

    func requestResetCheckedBatch() {
        guard activeSheet == nil, !isExecutingReset else { return }
        let targets = checkedRevocableEntries
        guard !targets.isEmpty else { return }
        if targets.count == 1, let only = targets.first {
            activeSheet = .confirmResetApp(only)
        } else {
            activeSheet = .confirmResetBatch(targets)
        }
    }

    func requestResetWholeService(_ descriptor: TCCServiceDescriptor) {
        guard activeSheet == nil, !isExecutingReset,
            let resetName = descriptor.resetName,
            TCCServiceDescriptor.allowedResetServices.contains(resetName),
            !TCCServiceDescriptor.blockedWholeServiceResets.contains(resetName)
        else { return }
        let serviceEntries = report.entries.filter { $0.rawService == descriptor.rawService }
        let orphans = serviceEntries.filter(\.isOrphan).count
        activeSheet = .confirmResetWholeService(
            descriptor: descriptor,
            orphanCount: orphans,
            affectedCount: serviceEntries.count
        )
    }

    func confirmActiveReset() {
        guard !isExecutingReset, activeSheet != nil else { return }
        Task { await performActiveReset() }
    }

    func performActiveReset() async {
        guard fullDiskAccess == true, !isExecutingReset, let sheet = activeSheet else { return }
        let batchEpoch = fdaEpoch
        activeResetID &+= 1
        let resetID = activeResetID
        isExecutingReset = true

        let resetTargetService: String?
        let result: CommandActionResult
        switch sheet {
        case .confirmResetApp(let entry):
            guard entry.canResetClient, let service = entry.descriptor.resetName else {
                isExecutingReset = false
                activeSheet = nil
                return
            }
            resetTargetService = nil
            result = await resetService.resetAppPermission(service: service, bundleID: entry.client)
        case .confirmResetBatch(let entries):
            batchProgressCompleted = 0
            batchProgressTotal = entries.count
            var succeeded = 0
            var failedMessages: [String] = []
            var logError: String?
            for entry in entries {
                guard self.fdaEpoch == batchEpoch && self.activeResetID == resetID else {
                    if self.activeResetID == resetID {
                        self.isExecutingReset = false
                        self.batchProgressCompleted = 0
                        self.batchProgressTotal = 0
                        self.activeSheet = nil
                    }
                    return
                }
                guard entry.canResetClient, let service = entry.descriptor.resetName else {
                    batchProgressCompleted += 1
                    continue
                }
                let itemResult = await resetService.resetAppPermission(service: service, bundleID: entry.client)
                if itemResult.succeeded {
                    succeeded += 1
                    checkedEntryIDs.remove(entry.id)
                } else {
                    let label = "\(entry.appName ?? entry.client) (\(entry.descriptor.title))"
                    failedMessages.append("\(label): \(itemResult.error ?? L10n.string("permissions.reset.failed"))")
                }
                if logError == nil, let err = itemResult.auditLogError {
                    logError = err
                }
                batchProgressCompleted += 1
            }
            guard self.fdaEpoch == batchEpoch && self.activeResetID == resetID else {
                if self.activeResetID == resetID {
                    self.isExecutingReset = false
                    self.batchProgressCompleted = 0
                    self.batchProgressTotal = 0
                    self.activeSheet = nil
                }
                return
            }
            isExecutingReset = false
            batchProgressCompleted = 0
            batchProgressTotal = 0
            activeSheet = .batchResult(
                PermissionsBatchResetResult(
                    total: entries.count,
                    succeeded: succeeded,
                    failedMessages: failedMessages,
                    auditLogError: logError
                )
            )
            if succeeded > 0 && fullDiskAccess == true {
                scan()
            }
            return
        case .confirmResetWholeService(let descriptor, _, _):
            guard let service = descriptor.resetName else {
                isExecutingReset = false
                activeSheet = nil
                return
            }
            resetTargetService = service
            result = await resetService.resetWholeService(service)
        case .result, .batchResult:
            isExecutingReset = false
            return
        }

        // Whole-service `SystemPolicyAllFiles` reset revokes Tessera's own Full Disk Access:
        // ALWAYS invalidate FDA globally independent of `batchEpoch`/`resetID` (even if FDA
        // flickered `true -> false -> true` while `tccutil` ran), cancel scans, scrub all
        // protected TCC data, invalidate any newer protected confirmation sheet, and keep
        // the result sheet ONLY when this reset is still the active reset.
        if resetTargetService == "SystemPolicyAllFiles" && result.succeeded {
            let isCurrentReset = self.activeResetID == resetID
            fdaEpoch &+= 1
            scanTask?.cancel()
            scanTask = nil
            pendingScanWhenReady = false
            isScanning = false
            hasScanned = false
            fullDiskAccess = false
            report = TCCAuditReport(requiresFullDiskAccess: true)
            selectedEntryID = nil
            isExecutingReset = false
            if isCurrentReset {
                activeSheet = .result(result)
            } else {
                activeResetID &+= 1
                activeSheet = nil
            }
            onFullDiskAccessInvalidated?()
            return
        }

        // If FDA changed while `tccutil` ran, do NOT clobber newer state or republish protected data.
        guard self.fdaEpoch == batchEpoch && self.activeResetID == resetID else {
            if self.activeResetID == resetID {
                self.isExecutingReset = false
                self.activeSheet = nil
            }
            return
        }
        isExecutingReset = false

        activeSheet = .result(result)
        if result.succeeded && fullDiskAccess == true {
            scan()
        }
    }

    func dismissSheet() {
        guard !isExecutingReset else { return }
        activeSheet = nil
    }
}
