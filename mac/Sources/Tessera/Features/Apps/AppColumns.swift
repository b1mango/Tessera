import Foundation

/// Every column of the applications table. `name` cannot be hidden.
enum AppColumn: String, CaseIterable, Sendable, Identifiable {
    case name, size, version, publisher, certificate, installDate, installPath
    case associatedSize, associatedCount, lastUsed, installSource, teamID, bundleID, architecture, modifiedDate, minOS

    var id: String { rawValue }
    var title: String { L10n.string("apps.column.\(rawValue)") }

    static let defaultVisible: Set<AppColumn> = [
        .name, .size, .version, .publisher, .certificate, .installDate, .installPath,
    ]

    var isHideable: Bool { self != .name }

    var defaultWidth: CGFloat {
        switch self {
        case .name: 230
        case .size: 88
        case .associatedSize: 88
        case .associatedCount: 74
        case .version: 110
        case .publisher: 160
        case .certificate: 110
        case .installDate, .modifiedDate, .lastUsed: 104
        case .installPath: 260
        case .installSource: 96
        case .teamID: 100
        case .bundleID: 210
        case .architecture: 104
        case .minOS: 76
        }
    }

    var minWidth: CGFloat { self == .name ? 140 : 56 }

    /// First click sorts sizes and dates descending, text ascending.
    var prefersDescending: Bool {
        switch self {
        case .size, .associatedSize, .associatedCount, .installDate, .modifiedDate, .lastUsed: true
        default: false
        }
    }

    var isNumeric: Bool {
        switch self {
        case .size, .associatedSize, .associatedCount: true
        default: false
        }
    }

    /// Text shown in a cell.
    func text(for record: AppRecord) -> String {
        switch self {
        case .name: record.name
        case .size: Format.bytes(record.totalSizeBytes)
        case .associatedSize: record.associatedBytes > 0 ? Format.bytes(record.associatedBytes) : "—"
        case .associatedCount: record.associatedCount > 0 ? Format.count(record.associatedCount) : "—"
        case .version: Format.orDash(record.version)
        case .publisher: Format.orDash(record.publisher)
        case .certificate: record.certificateSummary
        case .installDate: Format.date(record.installDate)
        case .installPath: record.path
        case .lastUsed: Format.date(record.lastUsedDate)
        case .installSource: record.installSource.title
        case .teamID: Format.orDash(record.teamID)
        case .bundleID: Format.orDash(record.bundleID)
        case .architecture: record.architecture.title
        case .modifiedDate: Format.date(record.modifiedDate)
        case .minOS: Format.orDash(record.minOS)
        }
    }

    /// Ascending order for this column; ties fall back to the name.
    func compare(_ a: AppRecord, _ b: AppRecord) -> ComparisonResult {
        func text(_ x: String, _ y: String) -> ComparisonResult { x.localizedStandardCompare(y) }
        func value<T: Comparable>(_ x: T, _ y: T) -> ComparisonResult {
            x < y ? .orderedAscending : (x > y ? .orderedDescending : .orderedSame)
        }
        func date(_ x: Date?, _ y: Date?) -> ComparisonResult {
            value(x ?? .distantPast, y ?? .distantPast)
        }
        let primary: ComparisonResult =
            switch self {
            case .name: text(a.name, b.name)
            case .size: value(a.totalSizeBytes, b.totalSizeBytes)
            case .associatedSize: value(a.associatedBytes, b.associatedBytes)
            case .associatedCount: value(a.associatedCount, b.associatedCount)
            case .version: text(a.version, b.version)
            case .publisher: text(a.publisher, b.publisher)
            case .certificate: value(a.signingKind, b.signingKind)
            case .installDate: date(a.installDate, b.installDate)
            case .installPath: text(a.path, b.path)
            case .lastUsed: date(a.lastUsedDate, b.lastUsedDate)
            case .installSource: value(a.installSource, b.installSource)
            case .teamID: text(a.teamID, b.teamID)
            case .bundleID: text(a.bundleID, b.bundleID)
            case .architecture: value(a.architecture, b.architecture)
            case .modifiedDate: date(a.modifiedDate, b.modifiedDate)
            case .minOS: text(a.minOS, b.minOS)
            }
        return primary == .orderedSame && self != .name ? text(a.name, b.name) : primary
    }
}

/// Visible columns, persisted to `UserDefaults`. Widths and order are kept by
/// `NSTableView` autosave.
struct AppColumnSettings: Equatable, Sendable {
    static let defaultsKey = "apps.visibleColumns"

    private(set) var visible: Set<AppColumn>

    init(visible: Set<AppColumn> = AppColumn.defaultVisible) {
        self.visible = visible.union([.name])
    }

    func isVisible(_ column: AppColumn) -> Bool { visible.contains(column) }

    mutating func setVisible(_ column: AppColumn, _ isVisible: Bool) {
        guard column.isHideable else { return }
        if isVisible { visible.insert(column) } else { visible.remove(column) }
    }

    mutating func toggle(_ column: AppColumn) {
        setVisible(column, !isVisible(column))
    }

    static func load(from defaults: UserDefaults) -> AppColumnSettings {
        guard let stored = defaults.stringArray(forKey: defaultsKey) else { return AppColumnSettings() }
        return AppColumnSettings(visible: Set(stored.compactMap(AppColumn.init(rawValue:))))
    }

    func save(to defaults: UserDefaults) {
        defaults.set(AppColumn.allCases.filter(visible.contains).map(\.rawValue), forKey: Self.defaultsKey)
    }
}

/// Quick filters in the applications header.
enum AppSourceFilter: String, CaseIterable, Sendable, Identifiable {
    case all, thirdParty, apple, appStore, homebrew, pkg, unsigned

    /// Minimalist primary filters displayed in the Apps segmented control.
    static let barCases: [AppSourceFilter] = [.all, .thirdParty, .apple]

    var id: String { rawValue }
    var title: String { L10n.string("apps.filter.\(rawValue)") }

    func includes(_ record: AppRecord) -> Bool {
        switch self {
        case .all: true
        case .thirdParty: !record.isApple
        case .apple: record.isApple
        case .appStore: record.installSource == .appStore
        case .homebrew: record.installSource == .homebrew
        case .pkg: record.installSource == .pkg
        case .unsigned: record.signingKind == .unsigned || record.signingKind == .adHoc
        }
    }
}

/// Search, filter and sort applied to the inventory. Pure and testable.
struct AppQuery: Equatable, Sendable {
    var searchText = ""
    var source: AppSourceFilter = .all
    var sortColumn: AppColumn = .size
    var ascending = false
    /// When enabled, keeps third-party apps not used in 30+ days (or never used)
    /// and ranks large, long-unused apps first.
    var largeAndUnusedOnly = false

    static let unusedThresholdSeconds: TimeInterval = 30 * 24 * 60 * 60

    func apply(_ records: [AppRecord], now: Date = Date()) -> [AppRecord] {
        let tokens = Self.tokens(searchText)
        let cutoff = now.addingTimeInterval(-Self.unusedThresholdSeconds)
        let filtered = records.filter { record in
            guard source.includes(record), Self.matches(tokens, record) else { return false }
            if largeAndUnusedOnly {
                guard !record.isApple else { return false }
                if let lastUsed = record.lastUsedDate, lastUsed > cutoff { return false }
            }
            return true
        }
        if largeAndUnusedOnly {
            return filtered.sorted { a, b in
                let scoreA = Self.largeUnusedScore(a, now: now)
                let scoreB = Self.largeUnusedScore(b, now: now)
                if scoreA != scoreB { return scoreA > scoreB }
                if a.totalSizeBytes != b.totalSizeBytes { return a.totalSizeBytes > b.totalSizeBytes }
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
        }
        return filtered.sorted { a, b in
            let order = sortColumn.compare(a, b)
            return ascending ? order == .orderedAscending : order == .orderedDescending
        }
    }

    /// Combines real disk footprint with dormancy age (unused days, capped at 365;
    /// never-used apps receive a slight dormancy multiplier) so «large & unused»
    /// apps naturally surface at the top.
    static func largeUnusedScore(_ record: AppRecord, now: Date) -> Double {
        let sizeMB = Double(record.totalSizeBytes) / 1_000_000.0
        let ageDays: Double
        if let lastUsed = record.lastUsedDate {
            ageDays = min(365.0, max(30.0, now.timeIntervalSince(lastUsed) / 86_400.0))
        } else {
            ageDays = 400.0
        }
        return sizeMB * (1.0 + ageDays / 90.0)
    }

    static func tokens(_ text: String) -> [String] {
        normalize(text).split(whereSeparator: \.isWhitespace).map(String.init)
    }

    /// Every token must appear in a searchable field, or be a subsequence of
    /// the name (so "vsc" finds "Visual Studio Code").
    static func matches(_ tokens: [String], _ record: AppRecord) -> Bool {
        guard !tokens.isEmpty else { return true }
        let name = normalize(record.name)
        let fields = [
            name, normalize(record.publisher), normalize(record.certificate), normalize(record.signingKind.title),
            normalize(record.bundleID), normalize(record.path), normalize(record.caskToken ?? ""),
        ]
        return tokens.allSatisfy { token in
            fields.contains { $0.contains(token) } || (token.count >= 2 && isSubsequence(token, of: name))
        }
    }

    static func normalize(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }

    static func isSubsequence(_ needle: String, of haystack: String) -> Bool {
        var iterator = needle.makeIterator()
        var next = iterator.next()
        for character in haystack where character == next {
            next = iterator.next()
            if next == nil { return true }
        }
        return next == nil
    }
}

/// Totals shown in the status bar.
struct AppInventorySummary: Equatable, Sendable {
    var count = 0
    var totalBytes: UInt64 = 0
    var associatedBytes: UInt64 = 0
    var thirdParty = 0
    var unsigned = 0
    var homebrew = 0

    init(_ records: [AppRecord] = []) {
        count = records.count
        for record in records {
            totalBytes &+= record.totalSizeBytes
            associatedBytes &+= record.associatedBytes
            if !record.isApple { thirdParty += 1 }
            if record.signingKind == .unsigned || record.signingKind == .adHoc { unsigned += 1 }
            if record.installSource == .homebrew { homebrew += 1 }
        }
    }
}
