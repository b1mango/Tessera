import AppKit
import Foundation
import Observation

/// Review → (optional stop-running alert) → run → result of a batch «Move to Trash».
enum AppTrashPhase: Equatable, Sendable {
    case review
    case confirmingStopRunning
    case running
    case finished(TrashBatchReport)
}

/// State of the «Apps» section: the inventory, query, columns, selection and
/// the checked rows of a batch deletion.
@MainActor
@Observable
final class AppsModel {
    private(set) var records: [AppRecord] = []
    /// Records after search, filter and sort; the table's data source.
    private(set) var visibleRecords: [AppRecord] = []
    /// Bumped whenever `visibleRecords` changes so the table reloads once.
    private(set) var listVersion = 0
    private(set) var isLoading = false
    private(set) var loadProgress: (done: Int, total: Int) = (0, 0)
    private(set) var lastScan: Date?
    private(set) var summary = AppInventorySummary()
    private(set) var visibleSummary = AppInventorySummary()

    /// Paths ticked in the checkbox column (independent of row selection).
    private(set) var checkedPaths: Set<String> = []

    /// Batch deletion flow; `nil` when the review sheet is closed.
    private(set) var trashPhase: AppTrashPhase?
    /// Applications listed in the review sheet, frozen when it opens.
    private(set) var trashCandidates: [AppRecord] = []
    /// Candidates running when the review opened; they are asked to quit first.
    private(set) var runningCandidatePaths: Set<String> = []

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

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let service = AppInventoryService()
    @ObservationIgnored private let inventoryRoots: [URL]?
    @ObservationIgnored let trashService: TrashService
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var icons: [String: NSImage] = [:]
    @ObservationIgnored private var trashCandidateIdentities: [String: FileIdentity] = [:]

    static let includeSystemKey = "apps.includeSystem"

    init(defaults: UserDefaults = .standard, inventoryRoots: [URL]? = nil, trashService: TrashService = TrashService()) {
        self.defaults = defaults
        self.inventoryRoots = inventoryRoots
        self.trashService = trashService
        self.columns = AppColumnSettings.load(from: defaults)
        self.includeSystemApps = defaults.bool(forKey: Self.includeSystemKey)
    }

    var selectedRecord: AppRecord? {
        guard let selectedID else { return nil }
        return records.first { $0.id == selectedID }
    }

    /// Rescans the application folders in the background.
    func reload() {
        loadTask?.cancel()
        isLoading = true
        loadProgress = (0, 0)
        let options = AppInventoryService.Options(includeSystem: includeSystemApps, roots: inventoryRoots)
        let service = self.service
        // The model lives as long as the app, so strong captures are fine.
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

    /// Checked applications, largest first.
    var checkedApps: [AppRecord] {
        records.filter { checkedPaths.contains($0.path) }.sorted { $0.sizeBytes > $1.sizeBytes }
    }

    var checkedTotalBytes: UInt64 {
        records.reduce(0) { checkedPaths.contains($1.path) ? $0 &+ $1.sizeBytes : $0 }
    }

    // MARK: Batch deletion

    /// Opens the review sheet for the checked applications and freezes their
    /// on-disk identities so replacement before execution is detected.
    func beginTrashReview() {
        let candidates = checkedApps
        guard !candidates.isEmpty, trashPhase == nil else { return }
        trashCandidates = candidates
        var identities: [String: FileIdentity] = [:]
        for record in candidates {
            if let id = FileIdentity.capture(atPath: record.path) {
                identities[record.path] = id
            }
        }
        trashCandidateIdentities = identities
        runningCandidatePaths = TrashService.runningPaths(of: candidates.map { TrashTarget($0) })
        trashPhase = .review
    }

    var trashCandidatesBytes: UInt64 { trashCandidates.reduce(0) { $0 &+ $1.sizeBytes } }

    func isCandidateUnverified(_ record: AppRecord) -> Bool {
        trashCandidateIdentities[record.path] == nil
    }

    var hasVerifiedTrashCandidates: Bool {
        trashCandidates.contains { trashCandidateIdentities[$0.path] != nil }
    }

    var runningCandidateNames: [String] {
        trashCandidates.filter { runningCandidatePaths.contains($0.path) }.map(\.name)
    }

    /// Confirms the review: if any verified candidate is currently running, pops
    /// a confirmation alert asking whether to stop it and move it to the Trash.
    func confirmTrash() {
        guard trashPhase == .review else { return }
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

    func performTrash(forceStopRunning: Bool = false) async {
        guard trashPhase == .review || trashPhase == .confirmingStopRunning, !trashCandidates.isEmpty else { return }
        trashPhase = .running
        let targets = trashCandidates.map { record in
            TrashTarget(record, expectedIdentity: trashCandidateIdentities[record.path])
        }
        let report = await trashService.trashApplications(
            targets, requireIdentity: true, forceStopRunning: forceStopRunning)
        let removed = Set(report.succeeded.map(\.path))
        checkedPaths.subtract(removed)
        removed.forEach { icons[$0] = nil }
        if !removed.isEmpty {
            if let selectedID, removed.contains(selectedID) { self.selectedID = nil }
            install(records.filter { !removed.contains($0.path) })
            reload()
        }
        trashPhase = .finished(report)
    }

    /// Closes the sheet (not while items are moving).
    func dismissTrashFlow() {
        guard trashPhase != .running else { return }
        trashPhase = nil
        trashCandidates = []
        trashCandidateIdentities = [:]
        runningCandidatePaths = []
    }
}
