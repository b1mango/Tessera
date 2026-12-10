import AppKit
import Darwin
import Foundation
import Observation
import UniformTypeIdentifiers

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

/// Frozen live-disk version expectation for a duplicate file (either a target
/// being deleted or a retained copy outside the deletion batch).
struct DuplicateFileExpectation: Equatable, Sendable {
    let path: String
    let identity: FileIdentity
    let logicalSize: UInt64
    let mtimeSeconds: Int64
    let mtimeNanoseconds: UInt32

    init(entry: DedupAuditReport.Entry) {
        self.path = entry.file.path
        self.identity = entry.identity
        self.logicalSize = entry.file.logicalSize
        self.mtimeSeconds = entry.file.mtimeSeconds
        self.mtimeNanoseconds = entry.file.mtimeNanoseconds
    }

    /// Re-verifies right before mutation that the path still refers to the exact
    /// same non-symlink regular file with unchanged `(dev, ino)`, size, and mtime.
    func matchesLiveDisk(at actualPath: String? = nil) -> Bool {
        let path = actualPath ?? self.path
        guard let liveIdentity = FileIdentity.capture(atPath: path),
            liveIdentity == identity,
            !liveIdentity.isSymlink,
            !liveIdentity.isDirectory,
            let st = LibraryScanPaths.metadata(path),
            (st.st_mode & S_IFMT) == S_IFREG,
            (st.st_flags & UInt32(SF_DATALESS)) == 0,
            st.st_dev == identity.device,
            st.st_ino == identity.inode,
            st.st_size >= 0,
            UInt64(st.st_size) == logicalSize,
            st.st_mtimespec.tv_sec == mtimeSeconds,
            st.st_mtimespec.tv_nsec == mtimeNanoseconds
        else { return false }
        return true
    }
}

/// Execution-time safety evidence bound to each duplicate deletion target:
/// both the target itself AND at least one retained copy outside the batch
/// must still match their frozen identity + size + mtime right before mutation.
struct DuplicateExecutionEvidence: Equatable, Sendable {
    let groupDigest: Data
    let target: DuplicateFileExpectation
    let retainedCopies: [DuplicateFileExpectation]
}

/// Frozen item ready for the unified Trash / permanent-delete review sheet.
struct CleanReviewItem: Identifiable, Equatable, Sendable {
    var id: String { path }
    let path: String
    let name: String
    let bytes: UInt64
    var expectedAnchor: String? = nil
    var minDormantDays: UInt32 = 0
    var ruleID: String? = nil
    var directoryStamp: DirectoryStamp? = nil
    let ruleName: String
    let tier: CoreCleanTier
    let isDuplicate: Bool
    let mayRequireElevation: Bool
    let identity: FileIdentity
    /// Duplicate-safety evidences bound to this target: for a standalone duplicate
    /// copy this holds 1 evidence; for an audit directory that covers duplicate
    /// group entries, this inherits every covered entry's live target + retained
    /// outside-copy check so deleting the directory can never wipe the last copy.
    let duplicateEvidences: [DuplicateExecutionEvidence]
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
    private(set) var report: CleanReport? {
        didSet {
            auditItemByPath = Dictionary(uniqueKeysWithValues: allAuditItems.map { ($0.path, $0) })
            refreshGroups()
        }
    }
    private(set) var dedupPhase: DedupPhase = .idle
    private(set) var dedupSummary: CoreDedupProgress?
    private(set) var dedupReport: DedupAuditReport?
    private(set) var exclusions = CleanExclusionStore.Snapshot()
    /// True only once `CleanExclusionStore.snapshot()` has succeeded at least once.
    private(set) var loadedExclusions = false
    /// Count of in-flight exclusion/preference writes; fails closed until all finish.
    private(set) var pendingPolicyMutations = 0
    /// Non-nil whenever loading or saving `exclusions.json` failed; fails closed by
    /// blocking destructive actions until resolved.
    private(set) var exclusionStoreError: String?
    /// True while displaying results from a disk-cached tree snapshot (and remains true
    /// until a live analysis actually replaces `report`).
    private(set) var isShowingCachedPreview = false
    private(set) var lastAnalyzedRoot: String?
    private(set) var lastAnalyzedAt: Date?
    private(set) var scanCacheBytes: UInt64 = 0
    private(set) var scanCacheStatusMessage: String?
    private(set) var scanCacheError: String?

    var filter: CleanSectionFilter = .all
    var searchText = "" {
        didSet { if oldValue != searchText { refreshGroups() } }
    }
    var expandedGroupIDs: Set<String> = []
    var expandedGroupLimits: [String: Int] = [:]
    var selection: CleanSelection?

    static let initialExpandedPageSize = 50
    static let expandedPageIncrement = 100

    /// User-checked paths for normal L1/L2 cleanup items.
    private(set) var checkedPaths: Set<String> = []
    /// User-checked paths for duplicate copies (never allows selecting every copy in a group).
    private(set) var checkedDuplicatePaths: Set<String> = []

    /// Frozen batch inside the review sheet.
    private(set) var reviewItems: [CleanReviewItem] = []
    private(set) var runningReviewPaths: Set<String> = []
    private(set) var reviewPhase: CleanReviewPhase?
    private(set) var trashProgress: TrashProgress?
    var resultDetailsExpanded = false

    private(set) var fullDiskAccess: Bool?

    let exclusionStore: CleanExclusionStore
    @ObservationIgnored var trashService: TrashService
    /// Injectable running-application provider so unit tests can simulate newly launched apps.
    @ObservationIgnored var runningOwnersProvider: @MainActor () -> [RunningCacheOwner] = {
        RunningCacheOwner.snapshot()
    }

    /// Providers wired by `AppModel`.
    @ObservationIgnored var treeProvider: (@MainActor () -> SpaceTreeSnapshotState?)?
    @ObservationIgnored var installedAppsProvider: (@MainActor () -> [AppRecord])?
    @ObservationIgnored var orphansProvider: (@MainActor () -> [OrphanItem])?
    @ObservationIgnored var onRequestSpaceScan: (@MainActor (SpaceLocation) -> Void)?
    @ObservationIgnored var onRequestRescan: (@MainActor () -> Void)?
    @ObservationIgnored var onTriggerSpaceRefresh: (@MainActor () -> Void)?
    @ObservationIgnored var onRefreshSystemStatus: (@MainActor () -> Void)?
    @ObservationIgnored var onRequestOrphansScan: (@MainActor () -> Void)?
    @ObservationIgnored var onSpaceReclaimed: (@MainActor (UInt64, Bool) -> Void)?

    @ObservationIgnored private var requestedInitialOrphans = false
    @ObservationIgnored private var activated = false
    @ObservationIgnored private var analysisTask: Task<Void, Never>?
    @ObservationIgnored private var dedupTask: Task<Void, Never>?
    @ObservationIgnored private var dedupSession: CoreDedupSession?
    @ObservationIgnored private var analysisGeneration: UInt64 = 0
    @ObservationIgnored private var dedupGeneration: UInt64 = 0
    @ObservationIgnored private var fdaEpoch: UInt64 = 0
    /// Monotonic epoch bumped synchronously on every exclusion/preference mutation so
    /// stale review sheets and in-flight batches are immediately invalidated.
    private(set) var policyEpoch: UInt64 = 0
    /// The latest `policyEpoch` whose snapshot has actually been saved to `exclusions`.
    private(set) var savedPolicyEpoch: UInt64 = 0
    /// The `savedPolicyEpoch` of the snapshot that produced the currently displayed `report`.
    private(set) var reportPolicyEpoch: UInt64 = 0
    /// Monotonic commit revision returned by `CleanExclusionStore` actor so out-of-order
    /// MainActor continuations can never overwrite a newer committed snapshot with an older one.
    @ObservationIgnored private var lastAppliedStoreRevision: UInt64 = 0
    /// Tracks the active `SpaceModel.locationGeneration` so location switches or
    /// ejected external volumes immediately invalidate stale reports and review sheets.
    @ObservationIgnored private var pendingDefaultChecksLocationGeneration: UInt64?
    @ObservationIgnored private var activeLocationGeneration: UInt64 = 0
    @ObservationIgnored private var currentTreeUserInitiated = false
    /// Root path currently being analyzed (populated immediately when analysis starts so
    /// repeated `FDA == false` probes never mistake an in-flight ordinary folder for protected).
    @ObservationIgnored private var activeAnalysisRoot: String?
    /// Tracks whether `lastTree` itself came from disk cache (separate from whether the
    /// currently visible `report` on screen is still the old cached preview).
    @ObservationIgnored private var lastTreeIsFromCache = false
    @ObservationIgnored private weak var lastTree: CoreTree?
    @ObservationIgnored private var iconCache: [String: NSImage] = [:]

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

    /// True only when policy is loaded, idle, saved, matches the currently displayed
    /// report, and the report was produced from a live (non-cached) tree.
    var isPolicyReadyForSelection: Bool {
        loadedExclusions
            && exclusionStoreError == nil
            && pendingPolicyMutations == 0
            && savedPolicyEpoch == policyEpoch
            && reportPolicyEpoch == policyEpoch
            && !isShowingCachedPreview
    }

    var canExecuteCleanup: Bool {
        isPolicyReadyForSelection && !isAnalyzing && totalCheckedCount > 0
    }

    var allAuditItems: [CleanAuditItem] {
        guard let report else { return [] }
        return report.l1 + report.l2
    }

    private(set) var auditItemByPath: [String: CleanAuditItem] = [:]

    var l1TotalBytes: UInt64 {
        (report?.l1 ?? []).reduce(0) { $0 &+ $1.bytes }
    }

    var l2TotalBytes: UInt64 {
        (report?.l2 ?? []).reduce(0) { $0 &+ $1.bytes }
    }

    var duplicateReclaimableBytes: UInt64 {
        (dedupReport?.groups ?? []).reduce(0) { $0 &+ $1.reclaimableBytes }
    }

    private(set) var l1Groups: [CleanRuleGroup] = []
    private(set) var l2Groups: [CleanRuleGroup] = []

    private func refreshGroups() {
        l1Groups = grouped(items: filtered(report?.l1 ?? []), tier: .rebuildable)
        l2Groups = grouped(items: filtered(report?.l2 ?? []), tier: .confirm)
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
        let auditBytes = checkedPaths.reduce(UInt64(0)) { total, path in
            total &+ (auditItemByPath[path]?.bytes ?? 0)
        }
        let dupBytes = (dedupReport?.groups ?? []).reduce(UInt64(0)) { total, group in
            group.entries.reduce(total) { partial, entry in
                checkedDuplicatePaths.contains(entry.file.path) ? (partial &+ entry.file.reclaimableBytes) : partial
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
            if loadedExclusions {
                syncWithSpaceState(applyDefaultChecks: true)
            }
        }
    }

    func loadExclusionsIfNeeded(forceReload: Bool = false) async {
        guard forceReload || !loadedExclusions else { return }
        do {
            let committed = try await exclusionStore.loadCommitted()
            if committed.revision >= lastAppliedStoreRevision {
                lastAppliedStoreRevision = committed.revision
                exclusions = committed.snapshot
            }
            exclusionStoreError = nil
            loadedExclusions = true
            // When recovering via explicit retry after a failed write (once no writes are
            // still pending), resynchronize policy epochs to the persisted disk state and
            // re-analyze so cleanup unlocks cleanly against the real whitelist.
            if forceReload && pendingPolicyMutations == 0 {
                policyEpoch &+= 1
                savedPolicyEpoch = policyEpoch
                checkedPaths = checkedPaths.filter { !exclusions.intersects($0) }
                checkedDuplicatePaths = checkedDuplicatePaths.filter { !exclusions.intersects($0) }
                if let tree = lastTree, !tree.isSynthetic {
                    analyze(tree: tree, isCachedPreview: lastTreeIsFromCache, applyDefaultChecks: false)
                } else {
                    reportPolicyEpoch = policyEpoch
                }
            }
        } catch {
            exclusionStoreError = error.localizedDescription
            loadedExclusions = false
            invalidateOpenReview()
        }
    }

    func updateFullDiskAccess(_ granted: Bool?) {
        let previous = fullDiskAccess
        let wasGranted = previous == true
        let isNowGranted = granted == true
        if fullDiskAccess != granted { fullDiskAccess = granted }
        if wasGranted != isNowGranted { fdaEpoch &+= 1 }

        if granted == true {
            if activated, loadedExclusions, phase == .awaitingAccess || phase == .idle {
                syncWithSpaceState(applyDefaultChecks: true)
            }
        } else if granted == false {
            let knownRoot = activeAnalysisRoot ?? lastAnalyzedRoot
            let rootRequiresFDA = knownRoot.map {
                ProtectedLocations.intersects($0, home: trashService.home)
            } ?? true

            if rootRequiresFDA {
                if wasGranted || report != nil || dedupReport != nil || isAnalyzing {
                    clearAllAnalysisState(dismissFinishedReview: false)
                    if activated {
                        phase = .awaitingAccess
                    }
                } else if activated && phase == .idle {
                    phase = .awaitingAccess
                }
            } else if wasGranted {
                // Ordinary non-protected folder stays visible, but unconditionally cancel in-flight
                // analysis & dedup workers and scrub any FDA-gated data (including Trash summary).
                analysisGeneration &+= 1
                analysisTask?.cancel()
                analysisTask = nil
                cancelDedupScan(resetReport: false)
                if let existing = report {
                    let home = trashService.home
                    let l1 = existing.l1.filter { !ProtectedLocations.contains($0.path, home: home) }
                    let l2 = existing.l2.filter { !ProtectedLocations.contains($0.path, home: home) }
                    report = CleanReport(l1: l1, l2: l2, summary: existing.summary, trash: nil)
                    let valid = Set((l1 + l2).map(\.path))
                    checkedPaths = checkedPaths.intersection(valid)
                } else if let tree = lastTree {
                    analyze(tree: tree, isCachedPreview: lastTreeIsFromCache, applyDefaultChecks: false)
                }
                if let existingDedup = dedupReport {
                    let home = trashService.home
                    let keptGroups = existingDedup.groups.compactMap { group -> DedupAuditReport.Group? in
                        let kept = group.entries.filter { !ProtectedLocations.contains($0.file.path, home: home) }
                        guard kept.count >= 2 else { return nil }
                        let keepIdx = min(group.recommendedKeepIndex, kept.count - 1)
                        let bytes = kept.enumerated().filter { $0.offset != keepIdx }.reduce(UInt64(0)) {
                            $0 &+ $1.element.file.reclaimableBytes
                        }
                        return DedupAuditReport.Group(
                            digest: group.digest, entries: kept, recommendedKeepIndex: keepIdx, reclaimableBytes: bytes)
                    }
                    dedupReport = DedupAuditReport(groups: keptGroups)
                    let validDup = Set(keptGroups.flatMap { $0.entries.map(\.file.path) })
                    checkedDuplicatePaths = checkedDuplicatePaths.intersection(validDup)
                }
            }
            scrubProtectedReviewIfNeeded()
        }
    }

    private func clearAllAnalysisState(dismissFinishedReview: Bool = true) {
        analysisGeneration &+= 1
        analysisTask?.cancel()
        analysisTask = nil
        cancelDedupScan(resetReport: true)
        report = nil
        lastTree = nil
        activeAnalysisRoot = nil
        lastAnalyzedRoot = nil
        isShowingCachedPreview = false
        checkedPaths.removeAll()
        checkedDuplicatePaths.removeAll()
        expandedGroupIDs.removeAll()
        expandedGroupLimits.removeAll()
        selection = nil
        invalidateOpenReview(dismissFinished: dismissFinishedReview)
        QuickLookService.shared.updateIfVisible(path: nil)
    }

    private func invalidateOpenReview(dismissFinished: Bool = false) {
        switch reviewPhase {
        case .review, .confirmingPermanent, .confirmingStopRunning:
            reviewPhase = nil
            reviewItems = []
            runningReviewPaths = []
        case .finished where dismissFinished:
            reviewPhase = nil
            reviewItems = []
            runningReviewPaths = []
        case .running, .finished, nil:
            break
        }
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
        case .finished(let report, let permanent, let trashSummary):
            let kept = report.items.filter { !ProtectedLocations.contains($0.path, home: home) }
            if kept.count != report.items.count || trashSummary != nil {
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
        guard let state = treeProvider?() else { return }
        if fullDiskAccess == nil {
            phase = .waitingForTree
            return
        }
        onSpaceTreeUpdated(state, forceDefaultChecks: applyDefaultChecks)
    }

    func onSpaceTreeUpdated(_ state: SpaceTreeSnapshotState, forceDefaultChecks: Bool = false) {
        guard activated else { return }
        let locationChanged = state.locationGeneration != activeLocationGeneration
        if locationChanged {
            activeLocationGeneration = state.locationGeneration
            currentTreeUserInitiated = state.userInitiated
            clearAllAnalysisState()
        } else {
            currentTreeUserInitiated = state.userInitiated
        }

        guard state.viewMode == .folders else {
            clearAllAnalysisState()
            phase = .idle
            return
        }
        if state.isAwaitingAccess {
            clearAllAnalysisState()
            phase = .awaitingAccess
            return
        }

        guard let tree = state.tree, !tree.isSynthetic, state.location != .demo else {
            if state.isScanning {
                phase = .waitingForTree
            } else if state.isIdleInitial && fullDiskAccess == true && state.location != .demo && !locationChanged && report == nil {
                phase = .waitingForTree
                onRequestSpaceScan?(.home)
            } else if fullDiskAccess != true && state.tree == nil {
                phase = .awaitingAccess
            } else {
                // External volume disconnected or switched away to demo/byApp: keep cleared state.
                clearAllAnalysisState()
                phase = .idle
            }
            return
        }

        if state.isScanning && report == nil {
            phase = .waitingForTree
            return
        }

        if !requestedInitialOrphans, fullDiskAccess == true, !state.isFromCache, !state.isScanning {
            requestedInitialOrphans = true
            onRequestOrphansScan?()
        }
        if state.isPassiveWatchUpdate {
            func directoryChanged(_ path: String, identity: FileIdentity, stamp: DirectoryStamp?, bytes: UInt64) -> Bool {
                if stamp?.matches(path, identity: identity) != true { return true }
                guard let nodeID = tree.node(atPath: path), let info = tree.nodeInfo(nodeID) else { return true }
                return info.allocSize != bytes
            }
            for item in allAuditItems where checkedPaths.contains(item.path) && item.fileIdentity.isDirectory {
                if directoryChanged(item.path, identity: item.fileIdentity, stamp: item.directoryStamp, bytes: item.bytes) {
                    checkedPaths.remove(item.path)
                }
            }
            if reviewItems.contains(where: {
                $0.identity.isDirectory
                    && directoryChanged($0.path, identity: $0.identity, stamp: $0.directoryStamp, bytes: $0.bytes)
            }) {
                invalidateOpenReview()
            }
        }
        if state.isPassiveWatchUpdate, !state.isFromCache, !locationChanged,
            report != nil, !isShowingCachedPreview, !forceDefaultChecks {
            lastTree = tree
            lastTreeIsFromCache = false
            return
        }
        let wasCachedPreview = isShowingCachedPreview
        if state.isFromCache {
            isShowingCachedPreview = true
        }
        let isInitialLive = !state.isFromCache && (report == nil || wasCachedPreview || forceDefaultChecks)

        analyze(tree: tree, isCachedPreview: state.isFromCache, applyDefaultChecks: isInitialLive)

        // Cached snapshots are display-only; immediately request a live refresh so rule
        // evidence and POSIX identities come exclusively from current on-disk state.
        if state.isFromCache && !state.isScanning {
            onTriggerSpaceRefresh?()
        }
    }

    func onSupplementalDataUpdated() {
        guard activated, let tree = lastTree, !tree.isSynthetic else { return }
        if lastTreeIsFromCache, treeProvider?()?.isScanning == true { return }
        analyze(tree: tree, isCachedPreview: lastTreeIsFromCache, applyDefaultChecks: false)
    }

    func rescan() {
        requestedInitialOrphans = fullDiskAccess == true
        clearAllAnalysisState()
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
        clearAllAnalysisState()
        phase = .waitingForTree
        onRequestSpaceScan?(.folder(url.path))
    }

    func analyze(tree: CoreTree, isCachedPreview: Bool = false, applyDefaultChecks: Bool) {
        analysisTask?.cancel()
        analysisGeneration &+= 1
        let gen = analysisGeneration
        let epoch = fdaEpoch
        let locGen = activeLocationGeneration
        if applyDefaultChecks { pendingDefaultChecksLocationGeneration = locGen }
        let hasFDA = fullDiskAccess == true
        let installed = installedAppsProvider?() ?? []
        let orphans = orphansProvider?() ?? []
        let rootPath = tree.rootPath

        lastTree = tree
        lastTreeIsFromCache = isCachedPreview
        activeAnalysisRoot = rootPath
        if isCachedPreview {
            isShowingCachedPreview = true
            checkedPaths.removeAll()
            invalidateOpenReview()
        }
        // Note: when transitioning from cached preview -> live tree, keep `isShowingCachedPreview = true`
        // until the live analysis ACTUALLY replaces `self.report` so the old cached report stays read-only.
        if report == nil { phase = .analyzing }

        analysisTask = Task {
            if !self.loadedExclusions {
                await self.loadExclusionsIfNeeded()
                guard !Task.isCancelled,
                    self.analysisGeneration == gen,
                    self.fdaEpoch == epoch,
                    self.activeLocationGeneration == locGen
                else { return }
            }
            guard self.loadedExclusions && self.exclusionStoreError == nil else {
                self.phase = .ready
                return
            }
            // Bind this analysis strictly to the ALREADY-SAVED snapshot epoch that it reads,
            // never to an unsaved in-flight `policyEpoch`.
            let snapshot = self.exclusions
            let snapshotEpoch = self.savedPolicyEpoch
            let service = CleanAuditService(
                trashService: self.trashService,
                runningApplications: self.runningOwnersProvider()
            )
            let detached = Task.detached(priority: .userInitiated) {
                await service.report(
                    tree: tree,
                    exclusions: snapshot,
                    installed: installed,
                    orphans: orphans,
                    hasFullDiskAccess: hasFDA
                )
            }
            let computed = await withTaskCancellationHandler {
                await detached.value
            } onCancel: {
                detached.cancel()
            }
            guard !Task.isCancelled,
                self.analysisGeneration == gen,
                self.fdaEpoch == epoch,
                self.activeLocationGeneration == locGen,
                self.savedPolicyEpoch == snapshotEpoch
            else { return }
            guard let computed else {
                self.phase = .failed(L10n.string("clean.error.analyzeFailed"))
                return
            }
            self.report = computed
            self.reportPolicyEpoch = snapshotEpoch
            self.isShowingCachedPreview = isCachedPreview
            self.lastAnalyzedRoot = rootPath
            self.lastAnalyzedAt = Date()
            self.phase = .ready

            let validPaths = Set((computed.l1 + computed.l2).map(\.path))
            if isCachedPreview {
                self.checkedPaths.removeAll()
            } else if self.pendingDefaultChecksLocationGeneration == locGen {
                self.pendingDefaultChecksLocationGeneration = nil
                self.checkedPaths = Set(computed.l1.filter(\.defaultSelected).map(\.path))
                self.expandedGroupIDs.removeAll()
                self.expandedGroupLimits.removeAll()
            } else {
                // Keep only still-valid, non-running items.
                let selectable = Set((computed.l1 + computed.l2).filter { !$0.isRunningApp }.map(\.path))
                self.checkedPaths = self.checkedPaths.intersection(selectable)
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

    func canCheck(_ item: CleanAuditItem) -> Bool {
        isPolicyReadyForSelection && !item.isRunningApp
    }

    func setChecked(_ path: String, _ checked: Bool) {
        if checked {
            guard isPolicyReadyForSelection else { return }
            if let item = auditItemByPath[path], item.isRunningApp { return }
            checkedPaths.insert(path)
        } else {
            checkedPaths.remove(path)
        }
    }

    func toggleChecked(_ path: String) {
        setChecked(path, !isChecked(path))
    }

    func groupCheckState(_ group: CleanRuleGroup) -> Bool {
        let selectable = group.items.filter { canCheck($0) }
        guard !selectable.isEmpty else { return false }
        return selectable.allSatisfy { checkedPaths.contains($0.path) }
    }

    func toggleGroup(_ group: CleanRuleGroup) {
        let selectable = group.items.filter { canCheck($0) }
        guard !selectable.isEmpty else { return }
        if groupCheckState(group) {
            for item in group.items { checkedPaths.remove(item.path) }
        } else {
            for item in selectable { checkedPaths.insert(item.path) }
        }
    }

    func selectSafeDefaults() {
        guard isPolicyReadyForSelection else { return }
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
            expandedGroupLimits.removeValue(forKey: groupID)
        } else {
            expandedGroupIDs.insert(groupID)
        }
    }

    func visibleItemLimit(for groupID: String) -> Int {
        expandedGroupLimits[groupID] ?? Self.initialExpandedPageSize
    }

    func showMoreItems(for groupID: String) {
        let current = visibleItemLimit(for: groupID)
        expandedGroupLimits[groupID] = current + Self.expandedPageIncrement
    }

    /// Lightweight cached icon lookup keyed by directory vs file extension so
    /// expanding large categories never hits the filesystem per row on MainActor.
    func cachedIcon(forPath path: String, isDirectory: Bool) -> NSImage {
        let key: String
        if isDirectory {
            key = "__dir__"
        } else {
            let ext = (path as NSString).pathExtension.lowercased()
            key = ext.isEmpty ? "__file__" : ".\(ext)"
        }
        if let cached = iconCache[key] { return cached }
        let image: NSImage
        if isDirectory {
            image = NSWorkspace.shared.icon(for: .folder)
        } else if key == "__file__" {
            image = NSWorkspace.shared.icon(for: .data)
        } else if let type = UTType(filenameExtension: String(key.dropFirst())) {
            image = NSWorkspace.shared.icon(for: type)
        } else {
            image = NSWorkspace.shared.icon(for: .data)
        }
        if iconCache.count > 128 { iconCache.removeAll(keepingCapacity: true) }
        iconCache[key] = image
        return image
    }

    // MARK: Duplicate Detection (M9 APFS Clone-Aware)

    func startDedupScan() {
        guard loadedExclusions && exclusionStoreError == nil && pendingPolicyMutations == 0 else { return }
        guard let tree = lastTree, !tree.isSynthetic else {
            syncWithSpaceState(applyDefaultChecks: false)
            return
        }
        // Enforce FDA gating on protected roots unless user explicitly chose a non-protected folder.
        if fullDiskAccess != true,
            let root = tree.rootPath,
            ProtectedLocations.intersects(root, home: trashService.home)
        {
            dedupPhase = .failed(L10n.string("clean.dedup.requiresFDA"))
            return
        }

        cancelDedupScan(resetReport: false)
        dedupGeneration &+= 1
        let gen = dedupGeneration
        let epoch = fdaEpoch
        let locGen = activeLocationGeneration
        let polEpoch = policyEpoch
        let minBytes = UInt64(max(1, exclusions.preferences.duplicateMinMB)) * 1_000_000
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
        dedupPhase = .running(.initialRunning)

        dedupTask = Task {
            while !Task.isCancelled,
                self.dedupGeneration == gen,
                self.fdaEpoch == epoch,
                self.activeLocationGeneration == locGen,
                self.policyEpoch == polEpoch
            {
                guard let polled = session.poll(includeReport: false) else {
                    self.dedupPhase = .failed(session.errorMessage ?? L10n.string("clean.dedup.failed"))
                    self.dedupSession = nil
                    return
                }
                self.dedupSummary = polled.progress
                switch polled.progress.state {
                case .running:
                    self.dedupPhase = .running(polled.progress)
                case .complete:
                    let detached = Task.detached(priority: .userInitiated) {
                        session.poll(includeReport: true)?.report?.validated(context: validationContext)
                    }
                    let validated = await withTaskCancellationHandler {
                        await detached.value
                    } onCancel: {
                        detached.cancel()
                    }
                    guard !Task.isCancelled,
                        self.dedupGeneration == gen,
                        self.fdaEpoch == epoch,
                        self.activeLocationGeneration == locGen,
                        self.policyEpoch == polEpoch
                    else { return }
                    guard let validated else {
                        self.dedupPhase = .failed(L10n.string("clean.dedup.failed"))
                        self.dedupSession = nil
                        return
                    }
                    self.dedupReport = validated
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
        let polling = dedupTask
        polling?.cancel()
        dedupTask = nil
        if let session = dedupSession {
            session.cancel()
            dedupSession = nil
            // The MainActor poller also captures the session. Outlive it so the Rust
            // worker join on last release runs on the utility executor.
            Task.detached(priority: .utility) {
                await polling?.value
                withExtendedLifetime(session) {}
            }
        }
        if resetReport {
            dedupReport = nil
            dedupSummary = nil
            checkedDuplicatePaths.removeAll()
            dedupPhase = .idle
        } else if case .running = dedupPhase {
            dedupPhase = .cancelled
        }
    }

    /// Strict safety invariant: at least ONE copy in every duplicate group MUST stay
    /// outside both `checkedDuplicatePaths` AND any currently checked L1/L2 ancestor directory,
    /// and a duplicate copy inside a running app's cache cannot be selected.
    func canCheckDuplicate(path: String, in group: DedupAuditReport.Group) -> Bool {
        guard isPolicyReadyForSelection else { return false }
        if checkedDuplicatePaths.contains(path) { return true }
        if CleanAuditService.runningOwnerName(forCachePath: path, snapshot: runningOwnersProvider()) != nil {
            return false
        }
        let remaining = group.entries.filter { entry in
            entry.file.path != path
                && !checkedDuplicatePaths.contains(entry.file.path)
                && !isCoveredByCheckedAuditItem(entry.file.path)
        }
        return !remaining.isEmpty
    }

    private func isCoveredByCheckedAuditItem(_ path: String) -> Bool {
        checkedPaths.contains { ProtectedLocations.isSameOrInside(path, $0) }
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
        guard isPolicyReadyForSelection, let groups = dedupReport?.groups else { return }
        let liveOwners = runningOwnersProvider()
        var next = Set<String>()
        for group in groups {
            guard group.entries.count >= 2 else { continue }
            let uncoveredIndices = group.entries.indices.filter {
                !isCoveredByCheckedAuditItem(group.entries[$0].file.path)
            }
            guard uncoveredIndices.count >= 2 else { continue }
            let retainedIndex =
                uncoveredIndices.contains(group.recommendedKeepIndex)
                ? group.recommendedKeepIndex
                : uncoveredIndices[0]
            for index in uncoveredIndices where index != retainedIndex {
                let candidatePath = group.entries[index].file.path
                if CleanAuditService.runningOwnerName(forCachePath: candidatePath, snapshot: liveOwners) == nil {
                    next.insert(candidatePath)
                }
            }
        }
        checkedDuplicatePaths = next
    }

    func clearDuplicateChecks() {
        checkedDuplicatePaths.removeAll()
    }

    // MARK: Exclusions & Preferences (Serialized Actor Mutations)

    func addExclusion(path rawPath: String) {
        addExclusions(paths: [rawPath])
    }

    func addExclusions(paths rawPaths: [String]) {
        guard !rawPaths.isEmpty else { return }
        policyEpoch &+= 1
        pendingPolicyMutations += 1
        invalidateOpenReview()
        cancelDedupScan(resetReport: true)
        Task {
            do {
                let committed = try await exclusionStore.commitAddPaths(rawPaths)
                self.finishPolicyMutation(committed: committed, error: nil)
            } catch {
                self.finishPolicyMutation(committed: nil, error: error)
            }
        }
    }

    func removeExclusion(path rawPath: String) {
        policyEpoch &+= 1
        pendingPolicyMutations += 1
        invalidateOpenReview()
        cancelDedupScan(resetReport: true)
        Task {
            do {
                let committed = try await exclusionStore.commitRemovePath(rawPath)
                self.finishPolicyMutation(committed: committed, error: nil)
            } catch {
                self.finishPolicyMutation(committed: nil, error: error)
            }
        }
    }

    func updatePreferences(_ mutate: @escaping @Sendable (inout CleanPreferences) -> Void) {
        policyEpoch &+= 1
        pendingPolicyMutations += 1
        invalidateOpenReview()
        cancelDedupScan(resetReport: true)
        Task {
            do {
                let committed = try await exclusionStore.commitUpdatePreferences(mutate)
                self.finishPolicyMutation(committed: committed, error: nil)
            } catch {
                self.finishPolicyMutation(committed: nil, error: error)
            }
        }
    }

    private func finishPolicyMutation(committed: CleanExclusionStore.CommittedSnapshot?, error: Error?) {
        pendingPolicyMutations = max(0, pendingPolicyMutations - 1)
        if let error {
            self.exclusionStoreError = error.localizedDescription
            self.invalidateOpenReview()
            return
        }
        guard let committed else { return }
        // Only apply snapshots monotonically by actor commit revision so out-of-order
        // MainActor continuations can never revert to an older snapshot.
        if committed.revision >= self.lastAppliedStoreRevision {
            self.lastAppliedStoreRevision = committed.revision
            self.exclusions = committed.snapshot
        }
        self.loadedExclusions = true
        self.checkedPaths = self.checkedPaths.filter { !self.exclusions.intersects($0) }
        self.checkedDuplicatePaths = self.checkedDuplicatePaths.filter { !self.exclusions.intersects($0) }
        // If any concurrent mutation in the batch failed, preserve the fail-closed lock
        // until the user explicitly retries via `loadExclusionsIfNeeded(forceReload: true)`.
        guard self.exclusionStoreError == nil else {
            self.invalidateOpenReview()
            return
        }
        // Only advance `savedPolicyEpoch` and trigger re-analysis once ALL queued mutations
        // have settled, ensuring the published snapshot matches the latest committed state.
        if self.pendingPolicyMutations == 0 {
            self.savedPolicyEpoch = self.policyEpoch
            if let tree = self.lastTree, !tree.isSynthetic {
                self.analyze(tree: tree, isCachedPreview: self.lastTreeIsFromCache, applyDefaultChecks: false)
            } else {
                self.reportPolicyEpoch = self.policyEpoch
            }
        }
    }

    // MARK: Quick Look, Trash & Scan Cache

    func quickLook(path: String) {
        QuickLookService.shared.toggle(path: path)
    }

    func openTrashInFinder() {
        let trashURL = URL(fileURLWithPath: trashService.home + "/.Trash")
        NSWorkspace.shared.open(trashURL)
    }

    func refreshScanCacheSize() {
        Task {
            let bytes = await ScanCacheCoordinator.shared.measureSize()
            self.scanCacheBytes = bytes
        }
    }

    func clearScanCache() {
        scanCacheError = nil
        scanCacheStatusMessage = nil
        Task {
            do {
                let removed = try await ScanCacheCoordinator.shared.clearAll()
                self.scanCacheStatusMessage = L10n.format("settings.storage.cacheClearedCount", Format.count(removed))
                self.scanCacheBytes = await ScanCacheCoordinator.shared.measureSize()
            } catch {
                self.scanCacheError = error.localizedDescription
                self.scanCacheBytes = await ScanCacheCoordinator.shared.measureSize()
            }
        }
    }

    // MARK: Unified Review & Trash Execution

    func beginReview() {
        guard canExecuteCleanup, reviewPhase == nil else { return }
        let liveOwners = runningOwnersProvider()

        // Step 1: Collect normal audit items in O(N log N) instead of O(N²):
        // sorting by path guarantees any ancestor precedes its descendants, so a
        // single linear pass drops all nested duplicates in <1 ms even for 2,000+ items.
        let candidates = allAuditItems.filter { item in
            guard checkedPaths.contains(item.path), !exclusions.intersects(item.path) else {
                return false
            }
            if item.tier == .rebuildable,
                item.isRunningApp || CleanAuditService.runningOwnerName(forCachePath: item.path, snapshot: liveOwners) != nil
            {
                return false
            }
            return true
        }.sorted { $0.path < $1.path }

        let fm = FileManager.default
        var parentWritableCache: [String: Bool] = [:]
        var auditFrozen: [CleanReviewItem] = []
        var auditPaths: [String] = []
        auditFrozen.reserveCapacity(candidates.count)
        auditPaths.reserveCapacity(candidates.count)

        for item in candidates {
            if let lastPath = auditPaths.last, ProtectedLocations.isSameOrInside(item.path, lastPath) {
                continue
            }
            let url = URL(fileURLWithPath: item.path)
            let parentPath = url.deletingLastPathComponent().path
            let parentWritable: Bool
            if let cached = parentWritableCache[parentPath] {
                parentWritable = cached
            } else {
                let w = fm.isWritableFile(atPath: parentPath)
                parentWritableCache[parentPath] = w
                parentWritable = w
            }
            let mayElevate = !parentWritable || !fm.isWritableFile(atPath: item.path)
            auditPaths.append(item.path)
            auditFrozen.append(
                CleanReviewItem(
                    path: item.path,
                    name: url.lastPathComponent,
                    bytes: item.bytes,
                    expectedAnchor: item.anchorEvidence, minDormantDays: item.minDormantDays,
                    ruleID: item.ruleID, directoryStamp: item.directoryStamp,
                    ruleName: item.ruleName,
                    tier: item.tier,
                    isDuplicate: false,
                    mayRequireElevation: mayElevate,
                    identity: item.fileIdentity,
                    duplicateEvidences: []
                )
            )
        }

        // Step 2: Two-pass duplicate-safety reconciliation across the FINAL audit directory plan:
        // Pass 1: Drop any audit directory covering a group's recommended original whenever a
        //         known duplicate group would otherwise have zero surviving copies outside the batch.
        // Pass 2: Unconditionally bind live target + outside-retained evidence for EVERY duplicate
        //         group entry still covered by any audit directory in the final plan (whether 1 group
        //         or N groups share the same directory pair, and whether individually checked or not).
        var inheritedEvidencesByAuditPath: [String: [DuplicateExecutionEvidence]] = [:]
        var dupFrozen: [CleanReviewItem] = []
        if let groups = dedupReport?.groups, !groups.isEmpty {
            func partition(_ group: DedupAuditReport.Group) -> (
                covered: [DedupAuditReport.Entry],
                standalone: [DedupAuditReport.Entry],
                retained: [DedupAuditReport.Entry]
            ) {
                let covered = group.entries.filter { entry in
                    auditPaths.contains(where: { ProtectedLocations.isSameOrInside(entry.file.path, $0) })
                }
                let standalone = group.entries.filter { entry in
                    checkedDuplicatePaths.contains(entry.file.path)
                        && !exclusions.intersects(entry.file.path)
                        && !auditPaths.contains(where: { ProtectedLocations.isSameOrInside(entry.file.path, $0) })
                        && CleanAuditService.runningOwnerName(forCachePath: entry.file.path, snapshot: liveOwners) == nil
                }
                let retained = group.entries.filter { entry in
                    !checkedDuplicatePaths.contains(entry.file.path)
                        && !auditPaths.contains(where: { ProtectedLocations.isSameOrInside(entry.file.path, $0) })
                }
                return (covered, standalone, retained)
            }

            // Pass 1: Ensure no known duplicate group loses all copies to the combined plan.
            for group in groups {
                let parts = partition(group)
                guard parts.retained.isEmpty else { continue }
                let keepPath = group.entries[group.recommendedKeepIndex].file.path
                auditFrozen.removeAll { ProtectedLocations.isSameOrInside(keepPath, $0.path) }
                auditPaths.removeAll { ProtectedLocations.isSameOrInside(keepPath, $0) }
                // If the group STILL has no outside retained copy (e.g., all copies were covered
                // or checked), drop every remaining audit directory covering this group.
                let afterKeep = partition(group)
                if afterKeep.retained.isEmpty && !afterKeep.covered.isEmpty {
                    for entry in afterKeep.covered {
                        auditFrozen.removeAll { ProtectedLocations.isSameOrInside(entry.file.path, $0.path) }
                        auditPaths.removeAll { ProtectedLocations.isSameOrInside(entry.file.path, $0) }
                    }
                }
            }

            // Pass 2: Against the finalized `auditPaths`, unconditionally bind retained evidence
            // onto every covering audit directory AND every standalone duplicate entry.
            for group in groups {
                let parts = partition(group)
                guard !parts.retained.isEmpty else { continue }
                let retainedExpectations = parts.retained.map(DuplicateFileExpectation.init(entry:))

                for entry in parts.covered {
                    if let coveringAuditPath = auditPaths.first(where: {
                        ProtectedLocations.isSameOrInside(entry.file.path, $0)
                    }) {
                        inheritedEvidencesByAuditPath[coveringAuditPath, default: []].append(
                            DuplicateExecutionEvidence(
                                groupDigest: group.digest,
                                target: DuplicateFileExpectation(entry: entry),
                                retainedCopies: retainedExpectations
                            )
                        )
                    }
                }

                for entry in parts.standalone {
                    let url = URL(fileURLWithPath: entry.file.path)
                    let evidence = DuplicateExecutionEvidence(
                        groupDigest: group.digest,
                        target: DuplicateFileExpectation(entry: entry),
                        retainedCopies: retainedExpectations
                    )
                    dupFrozen.append(
                        CleanReviewItem(
                            path: entry.file.path,
                            name: url.lastPathComponent,
                            bytes: entry.file.reclaimableBytes,
                            ruleName: L10n.string("clean.dedup.ruleName"),
                            tier: .confirm,
                            isDuplicate: true,
                            mayRequireElevation: TrashService.mayRequireElevation(for: url),
                            identity: entry.identity,
                            duplicateEvidences: [evidence]
                        )
                    )
                }
            }
        }

        if !inheritedEvidencesByAuditPath.isEmpty {
            auditFrozen = auditFrozen.map { item in
                guard let extra = inheritedEvidencesByAuditPath[item.path], !extra.isEmpty else { return item }
                return CleanReviewItem(
                    path: item.path,
                    name: item.name,
                    bytes: item.bytes,
                    expectedAnchor: item.expectedAnchor, minDormantDays: item.minDormantDays,
                    ruleID: item.ruleID, directoryStamp: item.directoryStamp,
                    ruleName: item.ruleName,
                    tier: item.tier,
                    isDuplicate: item.isDuplicate,
                    mayRequireElevation: item.mayRequireElevation,
                    identity: item.identity,
                    duplicateEvidences: item.duplicateEvidences + extra
                )
            }
        }

        var frozen = auditFrozen + dupFrozen
        guard !frozen.isEmpty else { return }
        frozen.sort {
            if $0.bytes != $1.bytes { return $0.bytes > $1.bytes }
            return $0.path < $1.path
        }
        reviewItems = frozen
        resultDetailsExpanded = false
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
        guard reviewPhase == .review, !reviewItems.isEmpty, isPolicyReadyForSelection else {
            return
        }
        reviewPhase = .confirmingPermanent
    }

    func cancelPermanentDeleteConfirmation() {
        guard reviewPhase == .confirmingPermanent else { return }
        reviewPhase = .review
    }

    func confirmTrash(permanent: Bool = false) {
        guard isPolicyReadyForSelection else {
            invalidateOpenReview()
            return
        }
        switch reviewPhase {
        case .review where !permanent, .confirmingPermanent where permanent:
            break
        default:
            return
        }
        let targets = reviewItems.map { item in
            let fileVersion: FileContentVersion? =
                item.isDuplicate
                ? item.duplicateEvidences.first.map {
                    FileContentVersion(
                        logicalSize: $0.target.logicalSize,
                        mtimeSeconds: $0.target.mtimeSeconds,
                        mtimeNanoseconds: $0.target.mtimeNanoseconds
                    )
                }
                : nil
            return TrashTarget(
                url: URL(fileURLWithPath: item.path),
                name: item.name,
                bytes: item.bytes,
                expectedIdentity: item.identity,
                expectedVersion: fileVersion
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
        guard isPolicyReadyForSelection else {
            invalidateOpenReview()
            return
        }
        let frozen = reviewItems
        guard !frozen.isEmpty else { return }
        trashProgress = TrashProgress(
            completed: 0,
            total: frozen.count,
            freedBytes: 0,
            currentName: frozen.first?.name ?? ""
        )
        reviewPhase = .running(permanent: permanent)

        let batchEpoch = fdaEpoch
        let batchPolicyEpoch = policyEpoch
        let batchLocationGen = activeLocationGeneration
        let itemByPath = Dictionary(uniqueKeysWithValues: frozen.map { ($0.path, $0) })
        let useThrottledRunningOwners = frozen.count > 8
        var cachedRunningOwners: [RunningCacheOwner] = runningOwnersProvider()
        var lastRunningOwnersRefresh = ContinuousClock.now

        let targets = frozen.map { item in
            let fileVersion: FileContentVersion? =
                item.isDuplicate
                ? item.duplicateEvidences.first.map {
                    FileContentVersion(
                        logicalSize: $0.target.logicalSize,
                        mtimeSeconds: $0.target.mtimeSeconds,
                        mtimeNanoseconds: $0.target.mtimeNanoseconds
                    )
                }
                : nil
            return TrashTarget(
                url: URL(fileURLWithPath: item.path),
                name: item.name,
                bytes: item.bytes,
                expectedIdentity: item.identity,
                expectedVersion: fileVersion
            )
        }

        let continueBatch: @MainActor () -> Bool = { [weak self] in
            guard let self else { return false }
            return self.isPolicyReadyForSelection
                && self.fdaEpoch == batchEpoch
                && self.policyEpoch == batchPolicyEpoch
                && self.activeLocationGeneration == batchLocationGen
        }

        let excludedPaths = exclusions.excludedPaths
        let verifyItem: TrashService.PostStageCheck = { target, actualURL in
            guard let item = itemByPath[target.url.path] else { return L10n.string("trash.error.permissionChanged") }
            if item.identity.isDirectory && !CoreTree.directoryIsSafe(actualURL.path, originalPath: item.path,
                identity: item.identity, excludedPaths: excludedPaths, ruleID: item.ruleID,
                expectedAnchor: item.expectedAnchor, minDormantDays: item.minDormantDays) {
                return L10n.string("clean.error.excludedByPolicy")
            }
            var verifiedPairs: [(target: DuplicateFileExpectation, targetPath: String, retained: DuplicateFileExpectation)] = []
            for evidence in item.duplicateEvidences {
                let original = evidence.target.path
                let mapped: String
                if original == item.path {
                    mapped = actualURL.path
                } else if item.identity.isDirectory && original.hasPrefix(item.path + "/") {
                    mapped = actualURL.path + original.dropFirst(item.path.count)
                } else { return L10n.string("clean.error.duplicateChanged") }
                func verified(_ file: DuplicateFileExpectation, at path: String) -> Bool {
                    file.matchesLiveDisk(at: path) && (!permanent || CoreDedupSession.verifyDigest(
                        path: path, identity: file.identity, logicalSize: file.logicalSize,
                        mtimeSeconds: file.mtimeSeconds, mtimeNanoseconds: file.mtimeNanoseconds,
                        digest: evidence.groupDigest))
                }
                guard verified(evidence.target, at: mapped) else { return L10n.string("clean.error.duplicateChanged") }
                guard let matchedRetained = evidence.retainedCopies.first(where: { verified($0, at: $0.path) }) else {
                    return L10n.string("clean.error.duplicateRetainedMissing")
                }
                verifiedPairs.append((evidence.target, mapped, matchedRetained))
            }
            // Final fast version confirmation right before unlink/trash so neither a target
            // modified while hashing its retained copy nor an earlier retained copy removed
            // while hashing later groups can slip through.
            for pair in verifiedPairs {
                guard pair.target.matchesLiveDisk(at: pair.targetPath) else {
                    return L10n.string("clean.error.duplicateChanged")
                }
                guard pair.retained.matchesLiveDisk(at: pair.retained.path) else {
                    return L10n.string("clean.error.duplicateRetainedMissing")
                }
            }
            return nil
        }
        let perItemLiveGate: TrashService.PreExecuteCheck = { [weak self] target, phase in
            guard let self, continueBatch(), let item = itemByPath[target.url.path] else {
                return L10n.string("trash.error.permissionChanged")
            }
            if self.exclusions.intersects(item.path) { return L10n.string("clean.error.excludedByPolicy") }
            if !permanent && phase == .beforeExecute {
                let issue = await Task.detached(priority: .userInitiated) { verifyItem(target, target.url) }.value
                if let issue { return issue }
            }
            guard continueBatch() else { return L10n.string("trash.error.permissionChanged") }
            guard FileIdentity.capture(atPath: item.path) == item.identity else { return TrashRejection.identityChanged.message }
            if item.path.range(of: "/Library/Caches/", options: .caseInsensitive) != nil {
                let owners: [RunningCacheOwner]
                if useThrottledRunningOwners {
                    let now = ContinuousClock.now
                    if now - lastRunningOwnersRefresh >= .milliseconds(150) {
                        cachedRunningOwners = self.runningOwnersProvider()
                        lastRunningOwnersRefresh = now
                    }
                    owners = cachedRunningOwners
                } else {
                    owners = self.runningOwnersProvider()
                }
                if let owner = CleanAuditService.runningOwnerName(forCachePath: item.path, snapshot: owners) {
                    return L10n.format("clean.error.runningCacheSkipped", owner)
                }
            }
            return nil
        }

        let reportProgress: @MainActor (TrashProgress) -> Void = { [weak self] progress in
            self?.trashProgress = progress
        }

        let executedReport =
            permanent
            ? await trashService.permanentlyDeleteItems(
                targets,
                forceStopRunning: forceStopRunning,
                shouldContinue: continueBatch,
                preExecuteCheck: perItemLiveGate,
                postStageCheck: verifyItem,
                onProgress: reportProgress
            )
            : await trashService.trashItems(
                targets,
                requireIdentity: true,
                forceStopRunning: forceStopRunning,
                shouldContinue: continueBatch,
                preExecuteCheck: perItemLiveGate,
                chunkedBatchFilter: { itemByPath[$0.url.path]?.duplicateEvidences.isEmpty == true },
                onProgress: reportProgress
            )

        // If location switched or an external volume disconnected while deleting, do NOT
        // mutate the new location's state or surface a stale result sheet over the new location.
        guard self.activeLocationGeneration == batchLocationGen else {
            if case .running = self.reviewPhase {
                self.reviewPhase = nil
                self.reviewItems = []
                self.runningReviewPaths = []
                self.trashProgress = nil
            }
            return
        }

        let removed = executedReport.succeeded.map { LibraryScanPaths.standardized($0.path) }
        if !removed.isEmpty {
            let removedSet = Set(removed)
            let removedSorted = removedSet.sorted()
            var removedRoots: [String] = []
            removedRoots.reserveCapacity(removedSorted.count)
            for path in removedSorted {
                if let last = removedRoots.last, ProtectedLocations.isSameOrInside(path, last) { continue }
                removedRoots.append(path)
            }
            func isRemoved(_ candidate: String) -> Bool {
                if removedSet.contains(candidate) { return true }
                var lo = 0
                var hi = removedRoots.count
                while lo < hi {
                    let mid = (lo + hi) >> 1
                    if removedRoots[mid] <= candidate { lo = mid + 1 } else { hi = mid }
                }
                guard lo > 0 else { return false }
                return ProtectedLocations.isSameOrInside(candidate, removedRoots[lo - 1])
            }
            checkedPaths = checkedPaths.filter { !isRemoved($0) }
            checkedDuplicatePaths = checkedDuplicatePaths.filter { !isRemoved($0) }
            reviewItems.removeAll { isRemoved($0.path) }
            if let currentDedup = dedupReport {
                let prunedGroups = currentDedup.groups.compactMap { group -> DedupAuditReport.Group? in
                    let originalKeepPath = group.entries.indices.contains(group.recommendedKeepIndex)
                        ? group.entries[group.recommendedKeepIndex].file.path : nil
                    let kept = group.entries.filter { !isRemoved($0.file.path) }
                    guard kept.count >= 2 else { return nil }
                    let keepIdx = originalKeepPath.flatMap { path in
                        kept.firstIndex(where: { $0.file.path == path })
                    } ?? 0
                    let bytes = kept.enumerated().filter { $0.offset != keepIdx }.reduce(UInt64(0)) {
                        $0 &+ $1.element.file.reclaimableBytes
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

        guard self.activeLocationGeneration == batchLocationGen else {
            self.reviewPhase = nil
            self.reviewItems = []
            self.runningReviewPaths = []
            return
        }

        if fdaEpoch != batchEpoch {
            let filtered = executedReport.items.filter { !ProtectedLocations.contains($0.path, home: home) }
            if filtered.isEmpty && executedReport.auditLogError == nil {
                reviewPhase = nil
                reviewItems = []
                runningReviewPaths = []
            } else {
                reviewPhase = .finished(
                    report: TrashBatchReport(items: filtered, auditLogError: executedReport.auditLogError),
                    permanent: permanent,
                    trashSummary: nil
                )
            }
            return
        }

        trashProgress = nil
        reviewPhase = .finished(report: executedReport, permanent: permanent, trashSummary: freshTrash)
        if executedReport.freedBytes > 0 {
            onSpaceReclaimed?(executedReport.freedBytes, permanent)
        }
    }

    func dismissReview() {
        if case .running = reviewPhase { return }
        reviewPhase = nil
        reviewItems = []
        runningReviewPaths = []
        trashProgress = nil
        resultDetailsExpanded = false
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
