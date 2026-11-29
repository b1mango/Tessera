import AppKit
import Foundation
import Observation

/// State of the «Apps» section: the inventory, query, columns and selection.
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
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var icons: [String: NSImage] = [:]

    static let includeSystemKey = "apps.includeSystem"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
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
        let options = AppInventoryService.Options(includeSystem: includeSystemApps)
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
            self.records = records
            self.summary = AppInventorySummary(records)
            self.lastScan = Date()
            self.isLoading = false
            self.refilter()
        }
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
}
