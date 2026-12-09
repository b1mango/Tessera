import AppKit
import Foundation
import Observation

/// Filter tabs inside the «Clean» section.
enum CleanSectionFilter: String, CaseIterable, Identifiable, Sendable {
    case all, safe, confirm, duplicates

    var id: String { rawValue }
    var title: String { L10n.string("clean.filter.\(rawValue)") }
}

/// One grouped rule bucket rendered inside L1 or L2 sections.
struct CleanRuleGroup: Identifiable, Sendable {
    var id: String { "\(tier.rawValue):\(ruleID)" }
    let ruleID: String
    let tier: CoreCleanTier
    let ruleName: String
    let reason: String
    let consequence: String
    let regenerateHow: String
    let items: [CleanAuditItem]
    let totalBytes: UInt64
}

/// Currently inspected row in the «Clean» section.
enum CleanSelection: Equatable, Sendable {
    case audit(path: String)
    case duplicate(groupDigest: Data, path: String)
}

/// Frozen item ready for the unified Trash / permanent-delete review sheet.
struct CleanReviewItem: Identifiable, Equatable, Sendable {
    var id: String { path }
    let path: String
    let name: String
    let bytes: UInt64
    let ruleName: String
    let tier: CoreCleanTier
    let isDuplicate: Bool
    let mayRequireElevation: Bool
    let identity: FileIdentity
}

/// State machine for the «Clean» review and execution sheet.
enum CleanReviewPhase: Equatable, Sendable {
    case review
    case confirmingPermanent
    case confirmingStopRunning(permanent: Bool)
    case running(permanent: Bool)
    case finished(report: TrashBatchReport, permanent: Bool, trashSummary: TrashSummary?)
}

/// Single state owner for the «Clean» section: precision cleanup analysis,
/// APFS clone-aware duplicate detection, user exclusions, and safe Trash execution.
@MainActor
@Observable
final class CleanModel {
    enum AnalysisPhase: Equatable, Sendable {
        case idle
        case awaitingAccess
        case waitingForTree
        case analyzing
        case ready
        case failed(String)
    }

    enum DedupPhase: Equatable, Sendable {
        case idle
        case running(CoreDedupProgress)
        case ready
        case cancelled
        case failed(String)
    }

    private(set) var phase: AnalysisPhase = .idle
    private(set) var report: CleanReport?
    private(set) var dedupPhase: DedupPhase = .idle
    private(set) var dedupSummary: CoreDedupProgress?
    private(set) var dedupReport: DedupAuditReport?
    private(set) var exclusions = CleanExclusionStore.Snapshot()
    private(set) var lastAnalyzedRoot: String?
    private(set) var lastAnalyzedAt: Date?
    private(set) var scanCacheBytes: UInt64 = 0
    private(set) var scanCacheCleared = false

    var filter: CleanSectionFilter = .all
    var searchText = ""
    var expandedGroupIDs: Set<String> = []
    var selection: CleanSelection?

    /// User-checked paths for normal L1/L2 cleanup items.
    private(set) var checkedPaths: Set<String> = []
    /// User-checked paths for duplicate copies (never allows selecting every copy in a group).
    private(set) var checkedDuplicatePaths: Set<String> = []

    /// Frozen batch inside the review sheet.
    private(set) var reviewItems: [CleanReviewItem] = []
    private(set) var runningReviewPaths: Set<String> = []
    private(set) var reviewPhase: CleanReviewPhase?

    private(set) var fullDiskAccess: Bool?

    let exclusionStore: CleanExclusionStore
    @ObservationIgnored var trashService: TrashService

    /// Providers wired by `AppModel`.
    @ObservationIgnored var treeProvider: (@MainActor () -> (tree: CoreTree?, isScanning: Bool, isAwaitingAccess: Bool, location: SpaceLocation))?
    @ObservationIgnored var installedAppsProvider: (@MainActor () -> [AppRecord])?
    @ObservationIgnored var orphansProvider: (@MainActor () -> [OrphanItem])?
    @ObservationIgnored var onRequestSpaceScan: (@MainActor (SpaceLocation) -> Void)?
    @ObservationIgnored var onRequestRescan: (@MainActor () -> Void)?
    @ObservationIgnored var onTriggerSpaceRefresh: (@MainActor () -> Void)?
    @ObservationIgnored var onRefreshSystemStatus: (@MainActor () -> Void)?
    @ObservationIgnored var onRequestOrphansScan: (@MainActor () -> Void)?

    @ObservationIgnored private var activated = false
    @ObservationIgnored private var loadedExclusions = false
    @ObservationIgnored private var analysisTask: Task<Void, Never>?
    @ObservationIgnored private var dedupTask: Task<Void, Never>?
    @ObservationIgnored private var dedupSession: CoreDedupSession?
    @ObservationIgnored private var analysisGeneration: UInt64 = 0
    @ObservationIgnored private var dedupGeneration: UInt64 = 0
    @ObservationIgnored private var fdaEpoch: UInt64 = 0
    /// Keeps track of the last tree instance we analyzed so repeated notifications don't re-apply defaults unnecessarily.
    @ObservationIgnored private weak var lastTree: CoreTree?

    init(
        exclusionStore: CleanExclusionStore = CleanExclusionStore(),
        trashService: TrashService = TrashService()
    ) {
        self.exclusionStore = exclusionStore
        self.trashService = trashService
    }

    // MARK: Derived metrics

    var isPresentingReview: Bool { reviewPhase != nil }
    var isAnalyzing: Bool { phase == .analyzing || phase == .waitingForTree }
    var isRunningDedup: Bool {
        if case .running = dedupPhase { return true }
        return false
    }

    var allAuditItems: [CleanAuditItem] {
        guard let report else { return [] }
        return report.l1 + report.l2
    }

    var auditItemByPath: [String: CleanAuditItem] {
        Dictionary(uniqueKeysWithValues: allAuditItems.map { ($0.path, $0) })
    }

    var l1TotalBytes: UInt64 {
        (report?.l1 ?? []).reduce(0) { $0 &+ $1.bytes }
    }

    var l2TotalBytes: UInt64 {
        (report?.l2 ?? []).reduce(0) { $0 &+ $1.bytes }
    }

    var duplicateReclaimableBytes: UInt64 {
        (dedupReport?.groups ?? []).reduce(0) { $0 &+ $1.reclaimableBytes }
    }

    var l1Groups: [CleanRuleGroup] {
        grouped(items: filtered(report?.l1 ?? []), tier: .rebuildable)
    }

    var l2Groups: [CleanRuleGroup] {
        grouped(items: filtered(report?.l2 ?? []), tier: .confirm)
    }

    var filteredDuplicateGroups: [DedupAuditReport.Group] {
        guard let groups = dedupReport?.groups else { return [] }
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return groups }
        return groups.filter { group in
            group.entries.contains { entry in
                entry.file.path.lowercased().contains(query)
            }
        }
    }

    var totalCheckedCount: Int {
        checkedPaths.count + checkedDuplicatePaths.count
    }

    var totalCheckedBytes: UInt64 {
        let auditBytes = allAuditItems.reduce(UInt64(0)) { total, item in
            checkedPaths.contains(item.path) ? (total &+ item.bytes) : total
        }
        let dupBytes = (dedupReport?.groups ?? []).reduce(UInt64(0)) { total, group in
            group.entries.reduce(total) { partial, entry in
                checkedDuplicatePaths.contains(entry.file.path) ? (partial &+ entry.file.allocSize) : partial
            }
        }
        return auditBytes &+ dupBytes
    }

    var reviewTotalBytes: UInt64 {
        reviewItems.reduce(0) { $0 &+ $1.bytes }
    }

    var runningReviewNames: [String] {
        reviewItems.filter { runningReviewPaths.contains($0.path) }.map(\.name)
    }

    var selectedAuditItem: CleanAuditItem? {
        guard case .audit(let path) = selection else { return nil }
        return auditItemByPath[path]
    }

    var selectedDuplicateContext: (group: DedupAuditReport.Group, entry: DedupAuditReport.Entry, index: Int)? {
        guard case .duplicate(let digest, let path) = selection,
            let group = dedupReport?.groups.first(where: { $0.digest == digest }),
            let idx = group.entries.firstIndex(where: { $0.file.path == path })
        else { return nil }
        return (group, group.entries[idx], idx)
    }

    // MARK: Lifecycle & FDA

    func activate() {
        guard !activated else { return }
        activated = true
        Task {
            await loadExclusionsIfNeeded()
            syncWithSpaceState(applyDefaultChecks: true)
        }
    }

    func loadExclusionsIfNeeded() async {
        guard !loadedExclusions else { return }
        loadedExclusions = true
        if let loaded = try? await exclusionStore.snapshot() {
            exclusions = loaded
        }
    }

    func updateFullDiskAccess(_ granted: Bool?) {
        let previous = fullDiskAccess
        let wasGranted = previous == true
        let isNowGranted = granted == true
        if fullDiskAccess != granted { fullDiskAccess = granted }
        if wasGranted != isNowGranted { fdaEpoch &+= 1 }

        if granted == true {
            if activated {
                if phase == .awaitingAccess || phase == .idle {
                    syncWithSpaceState(applyDefaultChecks: true)
                }
            }
        } else if granted == false {
            let rootRequiresFDA = lastAnalyzedRoot.map {
                ProtectedLocations.intersects($0, home: trashService.home)
            } ?? true
            if wasGranted || rootRequiresFDA || report != nil || dedupReport != nil {
                clearProtectedState()
                if activated {
                    phase = .awaitingAccess
                }
            }
            scrubProtectedReviewIfNeeded()
        }
    }

    private func clearProtectedState() {
        analysisGeneration &+= 1
        analysisTask?.cancel()
        analysisTask = nil
        cancelDedupScan(resetReport: true)
        report = nil
        lastTree = nil
        lastAnalyzedRoot = nil
        checkedPaths.removeAll()
        checkedDuplicatePaths.removeAll()
        selection = nil
        QuickLookService.shared.updateIfVisible(path: nil)
    }

    private func scrubProtectedReviewIfNeeded() {
        let home = trashService.home
        switch reviewPhase {
        case .review, .confirmingPermanent, .confirmingStopRunning:
            let kept = reviewItems.filter { !ProtectedLocations.contains($0.path, home: home) }
            if kept.count != reviewItems.count {
                reviewItems = kept
                runningReviewPaths = runningReviewPaths.filter { !ProtectedLocations.contains($0, home: home) }
                if reviewItems.isEmpty {
                    reviewPhase = nil
                    runningReviewPaths = []
                }
            }
        case .running:
            reviewItems.removeAll { ProtectedLocations.contains($0.path, home: home) }
            runningReviewPaths = runningReviewPaths.filter { !ProtectedLocations.contains($0, home: home) }
        case .finished(let report, let permanent, _):
            let kept = report.items.filter { !ProtectedLocations.contains($0.path, home: home) }
            if kept.count != report.items.count {
                if kept.isEmpty && report.auditLogError == nil {
                    reviewPhase = nil
                    reviewItems = []
                    runningReviewPaths = []
                } else {
                    reviewPhase = .finished(
                        report: TrashBatchReport(items: kept, auditLogError: report.auditLogError),
                        permanent: permanent,
                        trashSummary: nil
                    )
                }
            }
        case nil:
            break
        }
    }

    // MARK: Synchronization with Space / Apps / Orphans

    func syncWithSpaceState(applyDefaultChecks: Bool = false) {
        guard activated else { return }
        guard let spaceState = treeProvider?() else { return }
        if fullDiskAccess == nil {
            phase = .waitingForTree
            return
        }
        if spaceState.isAwaitingAccess {
            phase = .awaitingAccess
            return
        }
        if let tree = spaceState.tree, !tree.isSynthetic, spaceState.location != .demo {
            let isNewTree = (lastTree !== tree)
            analyze(tree: tree, applyDefaultChecks: applyDefaultChecks || (isNewTree && report == nil))
        } else if spaceState.isScanning {
            phase = .waitingForTree
        } else {
            // Trigger default home scan if FDA is granted and space hasn't started yet.
            if fullDiskAccess == true {
                phase = .waitingForTree
                onRequestSpaceScan?(.home)
                onRequestOrphansScan?()
            } else {
                phase = .awaitingAccess
            }
        }
    }

    func onSpaceTreeUpdated(tree: CoreTree?, isScanning: Bool, isAwaitingAccess: Bool, location: SpaceLocation) {
        guard activated else { return }
        if isAwaitingAccess {
            phase = .awaitingAccess
            return
        }
        guard let tree, !tree.isSynthetic, location != .demo else {
            if isScanning { phase = .waitingForTree }
            return
        }
        // Wait until full scan finishes for heavy audit, unless we already had a ready tree (cache / FSEvents update).
        if isScanning && report == nil {
            phase = .waitingForTree
            return
        }
        let isInitial = (report == nil)
        analyze(tree: tree, applyDefaultChecks: isInitial)
    }

    func onSupplementalDataUpdated() {
        guard activated, let tree = lastTree, !tree.isSynthetic else { return }
        analyze(tree: tree, applyDefaultChecks: false)
    }

    func rescan() {
        cancelDedupScan(resetReport: true)
        report = nil
        lastTree = nil
        checkedPaths.removeAll()
        checkedDuplicatePaths.removeAll()
        onRequestOrphansScan?()
        onRequestRescan?()
        syncWithSpaceState(applyDefaultChecks: true)
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = L10n.string("space.location.choosePrompt")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        cancelDedupScan(resetReport: true)
        report = nil
        lastTree = nil
        checkedPaths.removeAll()
        checkedDuplicatePaths.removeAll()
        phase = .waitingForTree
        onRequestSpaceScan?(.folder(url.path))
    }

    func analyze(tree: CoreTree, applyDefaultChecks: Bool) {
        analysisTask?.cancel()
        analysisGeneration &+= 1
        let gen = analysisGeneration
        let epoch = fdaEpoch
        let hasFDA = fullDiskAccess == true
        let installed = installedAppsProvider?() ?? []
        let orphans = orphansProvider?() ?? []
        let snapshot = exclusions
        let service = CleanAuditService(trashService: trashService)
        let rootPath = tree.rootPath

        lastTree = tree
        if report == nil { phase = .analyzing }

        analysisTask = Task {
            let computed = await Task.detached(priority: .userInitiated) {
                service.report(
                    tree: tree,
                    exclusions: snapshot,
                    installed: installed,
                    orphans: orphans,
                    hasFullDiskAccess: hasFDA
                )
            }.value
            guard !Task.isCancelled, self.analysisGeneration == gen, self.fdaEpoch == epoch else { return }
            guard let computed else {
                self.phase = .failed(L10n.string("clean.error.analyzeFailed"))
                return
            }
            self.report = computed
            self.lastAnalyzedRoot = rootPath
            self.lastAnalyzedAt = Date()
            self.phase = .ready

            let validPaths = Set((computed.l1 + computed.l2).map(\.path))
            if applyDefaultChecks {
                self.checkedPaths = Set(computed.l1.filter(\.defaultSelected).map(\.path))
                // Expand the top L1 groups by default so users immediately see concrete evidence.
                self.expandedGroupIDs = Set(self.l1Groups.prefix(3).map(\.id))
            } else {
                self.checkedPaths = self.checkedPaths.intersection(validPaths)
            }
            if case .audit(let selectedPath) = self.selection, !validPaths.contains(selectedPath) {
                self.selection = nil
            }
        }
    }

    // MARK: Selection & Checking (L1 / L2)

    func isChecked(_ path: String) -> Bool {
        checkedPaths.contains(path)
    }

    func setChecked(_ path: String, _ checked: Bool) {
        if checked {
            checkedPaths.insert(path)
        } else {
            checkedPaths.remove(path)
        }
    }

    func toggleChecked(_ path: String) {
        setChecked(path, !isChecked(path))
    }

    func groupCheckState(_ group: CleanRuleGroup) -> Bool {
        let selectable = group.items.filter { group.tier == .confirm || !$0.isRunningApp }
        guard !selectable.isEmpty else { return false }
        return selectable.allSatisfy { checkedPaths.contains($0.path) }
    }

    func toggleGroup(_ group: CleanRuleGroup) {
        let selectable = group.items.filter { group.tier == .confirm || !$0.isRunningApp }
        guard !selectable.isEmpty else { return }
        if groupCheckState(group) {
            for item in group.items { checkedPaths.remove(item.path) }
        } else {
            for item in selectable { checkedPaths.insert(item.path) }
        }
    }

    func selectSafeDefaults() {
        checkedDuplicatePaths.removeAll()
        checkedPaths = Set((report?.l1 ?? []).filter(\.defaultSelected).map(\.path))
    }

    func clearAllChecks() {
        checkedPaths.removeAll()
        checkedDuplicatePaths.removeAll()
    }

    func toggleGroupExpanded(_ groupID: String) {
        if expandedGroupIDs.contains(groupID) {
            expandedGroupIDs.remove(groupID)
        } else {
            expandedGroupIDs.insert(groupID)
        }
    }

    // MARK: Duplicate Detection (M9 APFS Clone-Aware)

    func startDedupScan() {
        guard let tree = lastTree, !tree.isSynthetic else {
            syncWithSpaceState(applyDefaultChecks: false)
            return
        }
        cancelDedupScan(resetReport: false)
        dedupGeneration &+= 1
        let gen = dedupGeneration
        let epoch = fdaEpoch
        let minBytes = UInt64(max(1, exclusions.preferences.duplicateMinMB)) << 20
        let excludedPaths = exclusions.excludedPaths
        let validationContext = trashService.validationContext

        guard let session = CoreDedupSession(
            tree: tree,
            minFileBytes: minBytes,
            maxGroups: 500,
            excludedPaths: excludedPaths
        ) else {
            dedupPhase = .failed(L10n.string("clean.dedup.startFailed"))
            return
        }
        dedupSession = session
        dedupSummary = nil
        dedupReport = nil
        checkedDuplicatePaths.removeAll()

        dedupTask = Task {
            while !Task.isCancelled, self.dedupGeneration == gen, self.fdaEpoch == epoch {
                guard let polled = session.poll(includeReport: true) else {
                    self.dedupPhase = .failed(session.errorMessage ?? L10n.string("clean.dedup.failed"))
                    self.dedupSession = nil
                    return
                }
                self.dedupSummary = polled.progress
                switch polled.progress.state {
                case .running:
                    self.dedupPhase = .running(polled.progress)
                case .complete:
                    let rawReport = polled.report
                    let validated = await Task.detached(priority: .userInitiated) {
                        rawReport?.validated(context: validationContext)
                    }.value
                    guard !Task.isCancelled, self.dedupGeneration == gen, self.fdaEpoch == epoch else { return }
                    self.dedupReport = validated ?? DedupAuditReport(groups: [])
                    self.dedupPhase = .ready
                    self.dedupSession = nil
                    return
                case .cancelled:
                    self.dedupPhase = .cancelled
                    self.dedupSession = nil
                    return
                case .failed:
                    self.dedupPhase = .failed(session.errorMessage ?? L10n.string("clean.dedup.failed"))
                    self.dedupSession = nil
                    return
                }
                try? await Task.sleep(for: .milliseconds(80))
            }
        }
    }

    func cancelDedupScan(resetReport: Bool = false) {
        dedupGeneration &+= 1
        dedupTask?.cancel()
        dedupTask = nil
        dedupSession?.cancel()
        dedupSession = nil
        if resetReport {
            dedupReport = nil
            dedupSummary = nil
            checkedDuplicatePaths.removeAll()
            dedupPhase = .idle
        } else if case .running = dedupPhase {
            dedupPhase = .cancelled
        }
    }

    /// Strict safety invariant: at least ONE copy in every duplicate group MUST stay unchecked.
    func canCheckDuplicate(path: String, in group: DedupAuditReport.Group) -> Bool {
        if checkedDuplicatePaths.contains(path) { return true }
        let uncheckedOthers = group.entries.filter {
            $0.file.path != path && !checkedDuplicatePaths.contains($0.file.path)
        }
        return !uncheckedOthers.isEmpty
    }

    func isDuplicateChecked(_ path: String) -> Bool {
        checkedDuplicatePaths.contains(path)
    }

    func setDuplicateChecked(_ path: String, in group: DedupAuditReport.Group, _ checked: Bool) {
        if checked {
            guard canCheckDuplicate(path: path, in: group) else { return }
            checkedDuplicatePaths.insert(path)
        } else {
            checkedDuplicatePaths.remove(path)
        }
    }

    func checkRecommendedDuplicates() {
        guard let groups = dedupReport?.groups else { return }
        var next = Set<String>()
        for group in groups {
            guard group.entries.count >= 2 else { continue }
            for (index, entry) in group.entries.enumerated() where index != group.recommendedKeepIndex {
                next.insert(entry.file.path)
            }
        }
        checkedDuplicatePaths = next
    }

    func clearDuplicateChecks() {
        checkedDuplicatePaths.removeAll()
    }

    // MARK: Exclusions & Preferences

    func addExclusion(path rawPath: String) {
        let standardized = LibraryScanPaths.standardized(rawPath)
        var next = exclusions
        if !next.excludedPaths.contains(where: { $0.caseInsensitiveCompare(standardized) == .orderedSame }) {
            next.excludedPaths.append(standardized)
        }
        saveExclusions(next)
    }

    func removeExclusion(path rawPath: String) {
        let standardized = LibraryScanPaths.standardized(rawPath)
        var next = exclusions
        next.excludedPaths.removeAll { $0.caseInsensitiveCompare(standardized) == .orderedSame }
        saveExclusions(next)
    }

    func updatePreferences(_ mutate: (inout CleanPreferences) -> Void) {
        var next = exclusions
        mutate(&next.preferences)
        saveExclusions(next)
    }

    private func saveExclusions(_ next: CleanExclusionStore.Snapshot) {
        Task {
            do {
                try await exclusionStore.save(next)
                let saved = try await exclusionStore.snapshot()
                self.exclusions = saved
                // Remove any checked path now covered by the updated exclusions.
                self.checkedPaths = self.checkedPaths.filter { !saved.intersects($0) }
                self.checkedDuplicatePaths = self.checkedDuplicatePaths.filter { !saved.intersects($0) }
                if let tree = self.lastTree, !tree.isSynthetic {
                    self.analyze(tree: tree, applyDefaultChecks: false)
                }
            } catch {
                // Keep previous snapshot on write failure.
            }
        }
    }

    // MARK: Quick Look & Trash Access

    func quickLook(path: String) {
        QuickLookService.shared.toggle(path: path)
    }

    func openTrashInFinder() {
        let trashURL = URL(fileURLWithPath: trashService.home + "/.Trash")
        NSWorkspace.shared.open(trashURL)
    }

    func refreshScanCacheSize() {
        let dir = ScanCache.directory
        Task {
            let bytes = await Task.detached(priority: .utility) { () -> UInt64 in
                guard let urls = try? FileManager.default.contentsOfDirectory(
                    at: dir, includingPropertiesForKeys: [.fileAllocatedSizeKey]
                ) else { return 0 }
                return urls.reduce(0) { sum, url in
                    let size = (try? url.resourceValues(forKeys: [.fileAllocatedSizeKey]).fileAllocatedSize) ?? 0
                    return sum &+ UInt64(max(0, size))
                }
            }.value
            self.scanCacheBytes = bytes
        }
    }

    func clearScanCache() {
        let dir = ScanCache.directory
        Task {
            await Task.detached(priority: .utility) {
                guard let urls = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
                    return
                }
                for url in urls where url.pathExtension == "tscache" {
                    try? FileManager.default.removeItem(at: url)
                }
            }.value
            self.scanCacheCleared = true
            self.refreshScanCacheSize()
        }
    }

    // MARK: Unified Review & Trash Execution

    func beginReview() {
        guard totalCheckedCount > 0, reviewPhase == nil else { return }
        var frozen: [CleanReviewItem] = []
        var seen = Set<String>()

        func appendIfUnique(_ item: CleanReviewItem) {
            let key = item.path.lowercased()
            guard !exclusions.intersects(item.path) else { return }
            guard !seen.contains(where: { ProtectedLocations.isSameOrInside(key, $0) }) else { return }
            frozen.removeAll { ProtectedLocations.isSameOrInside($0.path.lowercased(), key) }
            seen.insert(key)
            frozen.append(item)
        }

        for item in allAuditItems where checkedPaths.contains(item.path) {
            let url = URL(fileURLWithPath: item.path)
            appendIfUnique(
                CleanReviewItem(
                    path: item.path,
                    name: url.lastPathComponent,
                    bytes: item.bytes,
                    ruleName: item.ruleName,
                    tier: item.tier,
                    isDuplicate: false,
                    mayRequireElevation: TrashService.mayRequireElevation(for: url),
                    identity: item.fileIdentity
                )
            )
        }

        if let groups = dedupReport?.groups {
            for group in groups {
                let selectedEntries = group.entries.filter { checkedDuplicatePaths.contains($0.file.path) }
                // Hard safety check: never allow deleting every copy in a duplicate group.
                guard !selectedEntries.isEmpty, selectedEntries.count < group.entries.count else { continue }
                for entry in selectedEntries {
                    let url = URL(fileURLWithPath: entry.file.path)
                    appendIfUnique(
                        CleanReviewItem(
                            path: entry.file.path,
                            name: url.lastPathComponent,
                            bytes: entry.file.allocSize,
                            ruleName: L10n.string("clean.dedup.ruleName"),
                            tier: .confirm,
                            isDuplicate: true,
                            mayRequireElevation: TrashService.mayRequireElevation(for: url),
                            identity: entry.identity
                        )
                    )
                }
            }
        }

        guard !frozen.isEmpty else { return }
        frozen.sort {
            if $0.bytes != $1.bytes { return $0.bytes > $1.bytes }
            return $0.path < $1.path
        }
        reviewItems = frozen
        reviewPhase = .review
    }

    func removeReviewItem(path: String) {
        checkedPaths.remove(path)
        checkedDuplicatePaths.remove(path)
        reviewItems.removeAll { $0.path == path }
        if reviewItems.isEmpty && reviewPhase == .review {
            reviewPhase = nil
        }
    }

    func requestPermanentDeleteConfirmation() {
        guard reviewPhase == .review, !reviewItems.isEmpty else { return }
        reviewPhase = .confirmingPermanent
    }

    func cancelPermanentDeleteConfirmation() {
        guard reviewPhase == .confirmingPermanent else { return }
        reviewPhase = .review
    }

    func confirmTrash(permanent: Bool = false) {
        switch reviewPhase {
        case .review where !permanent, .confirmingPermanent where permanent:
            break
        default:
            return
        }
        let targets = reviewItems.map {
            TrashTarget(
                url: URL(fileURLWithPath: $0.path),
                name: $0.name,
                bytes: $0.bytes,
                expectedIdentity: $0.identity
            )
        }
        runningReviewPaths = TrashService.runningPaths(of: targets)
        if !runningReviewPaths.isEmpty {
            reviewPhase = .confirmingStopRunning(permanent: permanent)
            return
        }
        Task { await performTrash(permanent: permanent, forceStopRunning: false) }
    }

    func confirmStopRunningAndTrash() {
        guard case .confirmingStopRunning(let permanent) = reviewPhase else { return }
        Task { await performTrash(permanent: permanent, forceStopRunning: true) }
    }

    func cancelStopRunningConfirmation() {
        guard case .confirmingStopRunning(let permanent) = reviewPhase else { return }
        reviewPhase = permanent ? .confirmingPermanent : .review
    }

    func performTrash(permanent: Bool, forceStopRunning: Bool) async {
        let frozen = reviewItems
        guard !frozen.isEmpty else { return }
        reviewPhase = .running(permanent: permanent)
        let batchEpoch = fdaEpoch
        let targets = frozen.map {
            TrashTarget(
                url: URL(fileURLWithPath: $0.path),
                name: $0.name,
                bytes: $0.bytes,
                expectedIdentity: $0.identity
            )
        }
        let continueBatch: @MainActor () -> Bool = { [weak self] in
            guard let self else { return false }
            return self.fdaEpoch == batchEpoch
        }
        let batchReport =
            permanent
            ? await trashService.permanentlyDeleteItems(
                targets, forceStopRunning: forceStopRunning, shouldContinue: continueBatch)
            : await trashService.trashItems(
                targets,
                requireIdentity: true,
                forceStopRunning: forceStopRunning,
                shouldContinue: continueBatch
            )

        let removed = Set(batchReport.succeeded.map { LibraryScanPaths.standardized($0.path) })
        if !removed.isEmpty {
            checkedPaths.subtract(removed)
            checkedDuplicatePaths.subtract(removed)
            reviewItems.removeAll { removed.contains(LibraryScanPaths.standardized($0.path)) }
            if let currentDedup = dedupReport {
                let prunedGroups = currentDedup.groups.compactMap { group -> DedupAuditReport.Group? in
                    let kept = group.entries.filter { !removed.contains(LibraryScanPaths.standardized($0.file.path)) }
                    guard kept.count >= 2 else { return nil }
                    let keepIdx = min(group.recommendedKeepIndex, kept.count - 1)
                    let bytes = kept.enumerated().filter { $0.offset != keepIdx }.reduce(UInt64(0)) {
                        $0 &+ $1.element.file.allocSize
                    }
                    return DedupAuditReport.Group(
                        digest: group.digest,
                        entries: kept,
                        recommendedKeepIndex: keepIdx,
                        reclaimableBytes: bytes
                    )
                }
                dedupReport = DedupAuditReport(groups: prunedGroups)
            }
            if fdaEpoch == batchEpoch {
                onTriggerSpaceRefresh?()
                onRefreshSystemStatus?()
                onRequestOrphansScan?()
            }
        }

        let home = trashService.home
        let hasFDA = fullDiskAccess == true && fdaEpoch == batchEpoch
        let freshTrash = await Task.detached(priority: .utility) {
            TrashSummary.read(home: home, hasFullDiskAccess: hasFDA)
        }.value

        if fdaEpoch != batchEpoch {
            let filtered = batchReport.items.filter { !ProtectedLocations.contains($0.path, home: home) }
            if filtered.isEmpty && batchReport.auditLogError == nil {
                reviewPhase = nil
                reviewItems = []
                runningReviewPaths = []
            } else {
                reviewPhase = .finished(
                    report: TrashBatchReport(items: filtered, auditLogError: batchReport.auditLogError),
                    permanent: permanent,
                    trashSummary: nil
                )
            }
            return
        }

        reviewPhase = .finished(report: batchReport, permanent: permanent, trashSummary: freshTrash)
    }

    func dismissReview() {
        if case .running = reviewPhase { return }
        reviewPhase = nil
        reviewItems = []
        runningReviewPaths = []
    }

    // MARK: Filtering & Grouping Helpers

    private func filtered(_ items: [CleanAuditItem]) -> [CleanAuditItem] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return items }
        return items.filter { item in
            item.ruleName.lowercased().contains(query)
                || item.path.lowercased().contains(query)
                || item.reason.lowercased().contains(query)
                || (item.installedMatchName?.lowercased().contains(query) ?? false)
                || (item.anchorEvidence?.lowercased().contains(query) ?? false)
        }
    }

    private func grouped(items: [CleanAuditItem], tier: CoreCleanTier) -> [CleanRuleGroup] {
        var order: [String] = []
        var buckets: [String: [CleanAuditItem]] = [:]
        for item in items {
            if buckets[item.ruleID] == nil { order.append(item.ruleID) }
            buckets[item.ruleID, default: []].append(item)
        }
        return order.compactMap { ruleID in
            guard let list = buckets[ruleID], let first = list.first else { return nil }
            let sorted = list.sorted {
                if $0.bytes != $1.bytes { return $0.bytes > $1.bytes }
                return $0.path < $1.path
            }
            let total = sorted.reduce(UInt64(0)) { $0 &+ $1.bytes }
            return CleanRuleGroup(
                ruleID: ruleID,
                tier: tier,
                ruleName: first.ruleName,
                reason: first.reason,
                consequence: first.consequence,
                regenerateHow: first.regenerateHow,
                items: sorted,
                totalBytes: total
            )
        }.sorted {
            if $0.totalBytes != $1.totalBytes { return $0.totalBytes > $1.totalBytes }
            return $0.ruleID < $1.ruleID
        }
    }
}
