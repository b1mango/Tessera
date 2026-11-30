import AppKit
import Darwin
import Foundation
import SQLite3

enum TCCDatabaseScope: String, Sendable, CaseIterable, Identifiable {
    case user, system

    var id: String { rawValue }
}

enum TCCAuthState: String, Sendable, CaseIterable, Comparable {
    case allowed, limited, denied, unknown

    private var sortOrder: Int {
        switch self {
        case .allowed: 0
        case .limited: 1
        case .denied: 2
        case .unknown: 3
        }
    }

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.sortOrder < rhs.sortOrder }
}

enum TCCServiceCategory: String, Sendable, CaseIterable, Identifiable {
    case highRisk, hardware, files, personal, automation, other

    var id: String { rawValue }
}

struct TCCServiceDescriptor: Sendable, Hashable, Identifiable {
    let rawService: String
    let resetName: String?
    let titleKey: String
    let category: TCCServiceCategory
    let isHighRisk: Bool
    let settingsAnchor: String

    var id: String { rawService }
    var title: String {
        let localized = L10n.string(titleKey)
        if resetName != nil && localized != titleKey { return localized }
        let name = rawService.hasPrefix(Self.prefix) ? String(rawService.dropFirst(Self.prefix.count)) : rawService
        return name.isEmpty ? localized : name
    }
    var settingsURL: URL {
        URL(string: "x-apple.systempreferences:com.apple.preference.security?\(settingsAnchor)")!
    }

    private static let prefix = "kTCCService"
    private static let known: [String: TCCServiceDescriptor] = {
        let services: [(String, TCCServiceCategory, String)] = [
            ("SystemPolicyAllFiles", .highRisk, "Privacy_AllFiles"),
            ("Accessibility", .highRisk, "Privacy_Accessibility"),
            ("ScreenCapture", .highRisk, "Privacy_ScreenCapture"),
            ("ListenEvent", .highRisk, "Privacy_ListenEvent"),
            ("PostEvent", .highRisk, "Privacy_Accessibility"),
            ("SystemPolicyAppBundles", .highRisk, "Privacy_AppBundles"),
            ("DeveloperTool", .highRisk, "Privacy_DevTools"),
            ("AppleEvents", .automation, "Privacy_Automation"),
            ("Camera", .hardware, "Privacy_Camera"),
            ("Microphone", .hardware, "Privacy_Microphone"),
            ("BluetoothAlways", .hardware, "Privacy_Bluetooth"),
            ("SystemPolicyDesktopFolder", .files, "Privacy_FilesAndFolders"),
            ("SystemPolicyDocumentsFolder", .files, "Privacy_FilesAndFolders"),
            ("SystemPolicyDownloadsFolder", .files, "Privacy_FilesAndFolders"),
            ("SystemPolicyRemovableVolumes", .files, "Privacy_FilesAndFolders"),
            ("SystemPolicyNetworkVolumes", .files, "Privacy_FilesAndFolders"),
            ("SystemPolicySysAdminFiles", .files, "Privacy_FilesAndFolders"),
            ("AddressBook", .personal, "Privacy_Contacts"),
            ("Calendar", .personal, "Privacy_Calendars"),
            ("Reminders", .personal, "Privacy_Reminders"),
            ("Photos", .personal, "Privacy_Photos"),
            ("PhotosAdd", .personal, "Privacy_Photos"),
            ("MediaLibrary", .personal, "Privacy_Media"),
        ]
        return Dictionary(uniqueKeysWithValues: services.map { name, category, anchor in
            let rawService = prefix + name
            return (rawService, TCCServiceDescriptor(
                rawService: rawService, resetName: name, titleKey: "tcc.service.\(name)",
                category: category, isHighRisk: category == .highRisk, settingsAnchor: anchor))
        })
    }()

    static let allowedResetServices: Set<String> = Set(known.values.compactMap(\.resetName))

    static func forService(_ rawService: String) -> Self {
        known[rawService] ?? Self(
            rawService: rawService, resetName: nil, titleKey: "tcc.service.unknown",
            category: .other, isHighRisk: false, settingsAnchor: "Privacy")
    }
}

struct TCCEntry: Sendable, Identifiable, Hashable {
    let id: String
    let scope: TCCDatabaseScope
    let rawService: String
    let descriptor: TCCServiceDescriptor
    let client: String
    let clientType: Int
    let authState: TCCAuthState
    let lastModified: Date?
    let indirectObject: String?
    let appName: String?
    let appPath: String?
    let appLastUsedDate: Date?
    let isOrphan: Bool
    let isHighRiskDormant: Bool
    let isApple: Bool
    let isTessera: Bool

    var canResetClient: Bool {
        clientType == 0 && TCCAuditService.validBundleID(client)
            && !isOrphan && !isApple && !isTessera && descriptor.resetName != nil
    }
}

struct TCCAuditReport: Sendable, Equatable {
    var entries: [TCCEntry] = []
    var requiresFullDiskAccess = false
    var userDatabaseError: String?
    var systemDatabaseError: String?
    var scannedAt = Date()
}

struct TCCAuditService: Sendable {
    var userDatabasePath = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/com.apple.TCC/TCC.db").path
    var systemDatabasePath = "/Library/Application Support/com.apple.TCC/TCC.db"
    var hasFullDiskAccess: Bool
    var systemAppRoots = [
        "/System/Applications", "/System/Applications/Utilities", "/Applications/Utilities",
        "/System/Library/CoreServices", "/System/Library/CoreServices/Applications",
    ]
    var runningBundleIDsProvider: (@Sendable () -> Set<String>)?
    var isBundleIDRegistered: (@Sendable (String) -> Bool)?
    var registeredApplicationURLsProvider: @Sendable (String) -> [URL] = AppOrphanService.registeredApplicationURLs
    var dormantThresholdDays: Double = 30
    var now: @Sendable () -> Date = Date.init

    func scan(installedApps: [AppRecord]) -> TCCAuditReport {
        let scannedAt = now()
        let empty = TCCAuditReport(scannedAt: scannedAt)
        guard hasFullDiskAccess else {
            return TCCAuditReport(requiresFullDiskAccess: true, scannedAt: scannedAt)
        }
        var report = empty
        var rows: [(TCCDatabaseScope, Row)] = []
        for (scope, path) in [(TCCDatabaseScope.user, userDatabasePath), (.system, systemDatabasePath)] {
            guard !Task.isCancelled else { return empty }
            do {
                rows += try Self.readDatabase(at: path).map { (scope, $0) }
            } catch {
                if Task.isCancelled { return empty }
                let message = error.localizedDescription
                switch scope {
                case .user: report.userDatabaseError = message
                case .system: report.systemDatabaseError = message
                }
            }
        }
        guard !Task.isCancelled else { return empty }
        guard !rows.isEmpty else { return report }

        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let paths = LibraryScanPaths(home: home, hasFullDiskAccess: hasFullDiskAccess)
        let registrationPaths = LibraryScanPaths(home: home, hasFullDiskAccess: false)
        let apps = appIndex(installedApps: installedApps, paths: paths)
        guard !Task.isCancelled else { return empty }
        let running = Set((runningBundleIDsProvider?() ?? Self.runningBundleIDs(paths: paths)).map { $0.lowercased() })
        let cutoff = scannedAt.addingTimeInterval(-dormantThresholdDays * 86_400)
        var registrations: [String: Bool] = [:]
        var occurrences: [String: Int] = [:]
        for (scope, row) in rows {
            guard !Task.isCancelled else { return empty }
            let descriptor = TCCServiceDescriptor.forService(row.service)
            let key = row.client.lowercased()
            let app = switch row.clientType {
            case 0: apps.byID[key]
            case 1: apps.owner(ofExecutable: row.client, paths: paths)
            default: Optional<AppMatch>.none
            }
            let isApple = Self.isAppleClient(row.client, appIsApple: app?.installed?.isApple == true)
                || Self.isAppleClient(app?.bundleID ?? "", appIsApple: false)
            let isTessera = Self.isTesseraClient(row.client) || Self.isTesseraClient(app?.bundleID ?? "")
            let isOrphan: Bool
            switch row.clientType {
            case 0:
                if isApple || isTessera || app != nil || running.contains(key) {
                    isOrphan = false
                } else if let registered = registrations[key] {
                    isOrphan = !registered
                } else {
                    let registered = isRegistered(row.client, paths: registrationPaths)
                    registrations[key] = registered
                    isOrphan = !registered
                }
            case 1:
                isOrphan = Self.isMissingPath(row.client, paths: paths)
            default:
                // A new client type cannot be checked reliably or reset by bundle ID.
                isOrphan = false
            }
            let dormant = descriptor.isHighRisk && row.authState == .allowed && !isOrphan && !isApple && !isTessera
                && (app?.installed.map { $0.lastUsedDate.map { $0 < cutoff } ?? true } ?? false)
            // Scope and indirect target distinguish independent Apple Events grants.
            // Length-prefix fields keep delimiters in clients/targets from colliding.
            let identity = [scope.rawValue, row.service, row.client, String(row.clientType), row.indirectObject ?? ""]
                .map { "\($0.utf8.count):\($0)" }.joined()
            let occurrence = occurrences[identity, default: 0]
            occurrences[identity] = occurrence + 1
            report.entries.append(TCCEntry(
                id: "\(identity):\(occurrence)", scope: scope, rawService: row.service, descriptor: descriptor,
                client: row.client, clientType: row.clientType, authState: row.authState,
                lastModified: row.lastModified, indirectObject: row.indirectObject, appName: app?.name,
                appPath: app?.path, appLastUsedDate: app?.installed?.lastUsedDate,
                isOrphan: isOrphan, isHighRiskDormant: dormant, isApple: isApple, isTessera: isTessera))
        }
        guard !Task.isCancelled else { return empty }
        let titles = Dictionary(
            Set(report.entries.map(\.descriptor)).map { ($0.rawService, $0.title) }, uniquingKeysWith: { first, _ in first })
        report.entries.sort { lhs, rhs in
            if lhs.isHighRiskDormant != rhs.isHighRiskDormant { return lhs.isHighRiskDormant }
            if lhs.isOrphan != rhs.isOrphan { return lhs.isOrphan }
            if lhs.authState != rhs.authState { return lhs.authState < rhs.authState }
            let serviceOrder = (titles[lhs.rawService] ?? "").localizedStandardCompare(titles[rhs.rawService] ?? "")
            if serviceOrder != .orderedSame { return serviceOrder == .orderedAscending }
            let clientOrder = (lhs.appName ?? lhs.client).localizedStandardCompare(rhs.appName ?? rhs.client)
            if clientOrder != .orderedSame { return clientOrder == .orderedAscending }
            return lhs.id < rhs.id
        }
        return Task.isCancelled ? empty : report
    }

    @MainActor
    static func openPrivacySettings(for descriptor: TCCServiceDescriptor) {
        NSWorkspace.shared.open(descriptor.settingsURL)
    }

    static func validBundleID(_ value: String) -> Bool {
        value.contains(".") && !value.contains("..") && !value.hasPrefix("-")
            && value.wholeMatch(of: #/[A-Za-z0-9._-]+/#) != nil
    }

    static func isAppleClient(_ client: String, appIsApple: Bool) -> Bool {
        if appIsApple { return true }
        if client.hasPrefix("/") {
            return ProtectedLocations.isSameOrInside(client, "/System")
                || ProtectedLocations.isSameOrInside(client, "/usr")
                || ProtectedLocations.isSameOrInside(client, "/bin")
                || ProtectedLocations.isSameOrInside(client, "/sbin")
                || ProtectedLocations.isSameOrInside(client, "/Library/Apple")
        }
        let id = client.lowercased()
        let stem = id.hasPrefix("group.") ? String(id.dropFirst("group.".count)) : id
        return ["com.apple", "org.apple", "net.apple", "apple"].contains { stem == $0 || stem.hasPrefix($0 + ".") }
    }

    static func isTesseraClient(_ client: String) -> Bool {
        AppOrphanService.isTesseraIdentifier(client)
    }

    private struct AppMatch {
        let bundleID: String
        let name: String
        let path: String
        let installed: AppRecord?
    }

    private struct AppIndex {
        var byID: [String: AppMatch] = [:]
        var byPath: [String: AppMatch] = [:]

        mutating func add(_ app: AppMatch) {
            let key = app.bundleID.lowercased()
            if !key.isEmpty && byID[key] == nil { byID[key] = app }
            byPath[app.path] = app
        }

        func owner(ofExecutable path: String, paths: LibraryScanPaths) -> AppMatch? {
            guard paths.canInspect(path) else { return nil }
            var directory = (CoreTree.canonicalPath(path) as NSString).deletingLastPathComponent
            while directory != "/" && !directory.isEmpty {
                if let owner = byPath[directory] { return owner }
                directory = (directory as NSString).deletingLastPathComponent
            }
            return nil
        }
    }

    private func appIndex(installedApps: [AppRecord], paths: LibraryScanPaths) -> AppIndex {
        var index = AppIndex()
        func addEmbedded(in root: String, owner: AppMatch) {
            var pending = [root]
            while !Task.isCancelled, let bundle = pending.popLast() {
                for (relative, ext) in AppOrphanService.embeddedRoots {
                    let directory = ZapRuleCatalog.joinPath(bundle, relative)
                    for child in paths.children(of: directory, under: bundle)
                    where (child as NSString).pathExtension.lowercased() == ext {
                        if Task.isCancelled { return }
                        guard let id = paths.bundleInfo(at: child)?["CFBundleIdentifier"] as? String else { continue }
                        index.add(AppMatch(bundleID: id, name: owner.name, path: child, installed: owner.installed))
                        pending.append(child)
                    }
                }
            }
        }
        // Prefer a direct bundle match and the most recent use among duplicate installs.
        let sortedApps = installedApps.sorted { lhs, rhs in
            if lhs.isApple != rhs.isApple { return lhs.isApple }
            let lhsDate = lhs.lastUsedDate ?? .distantPast
            let rhsDate = rhs.lastUsedDate ?? .distantPast
            return lhsDate == rhsDate ? lhs.path < rhs.path : lhsDate > rhsDate
        }
        var installed: [AppMatch] = []
        for app in sortedApps {
            if Task.isCancelled { return index }
            let path = paths.canInspect(app.path) ? CoreTree.canonicalPath(app.path) : app.path
            let match = AppMatch(bundleID: app.bundleID, name: app.name, path: path, installed: app)
            index.add(match)
            installed.append(match)
        }
        for app in installed { addEmbedded(in: app.path, owner: app) }
        for root in systemAppRoots {
            if Task.isCancelled { return index }
            for child in paths.children(of: root, under: root) where (child as NSString).pathExtension.lowercased() == "app" {
                if Task.isCancelled { return index }
                guard let bundleID = paths.bundleInfo(at: child)?["CFBundleIdentifier"] as? String else { continue }
                let app = AppMatch(bundleID: bundleID, name: URL(fileURLWithPath: child).deletingPathExtension().lastPathComponent,
                                   path: child, installed: nil)
                index.add(app)
                addEmbedded(in: child, owner: app)
            }
        }
        return index
    }

    private static func runningBundleIDs(paths: LibraryScanPaths) -> Set<String> {
        var ids = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        let extensions = Set(AppOrphanService.embeddedRoots.map { $0.1 })
        for bundle in AppOrphanService.runningProcessBundles(extensions: extensions) {
            if Task.isCancelled { break }
            if let id = paths.bundleInfo(at: bundle)?["CFBundleIdentifier"] as? String { ids.insert(id) }
        }
        return ids
    }

    private func isRegistered(_ bundleID: String, paths: LibraryScanPaths) -> Bool {
        guard Self.validBundleID(bundleID) else { return false }
        if let isBundleIDRegistered { return isBundleIDRegistered(bundleID) }
        return registeredApplicationURLsProvider(bundleID).contains { url in
            guard !Task.isCancelled, url.isFileURL, !Self.isInTrash(url.standardizedFileURL.path) else { return false }
            guard paths.canInspect(url.path) else { return true }
            guard !Self.isInTrash(CoreTree.canonicalPath(url.path)) else { return false }
            return !Self.isMissingPath(url.path, paths: paths)
        }
    }

    private static func isInTrash(_ path: String) -> Bool {
        path.split(separator: "/").contains { [".trash", ".trashes"].contains($0.lowercased()) }
    }

    private static func isMissingPath(_ path: String, paths: LibraryScanPaths) -> Bool {
        guard paths.canInspect(path) else { return false }
        var info = stat()
        guard stat(path, &info) != 0 else { return false }
        return errno == ENOENT || errno == ENOTDIR
    }

    private struct Row {
        let service: String
        let client: String
        let clientType: Int
        let authState: TCCAuthState
        let lastModified: Date?
        let indirectObject: String?
    }

    private enum DatabaseError: LocalizedError {
        case invalidFile, unsupportedSchema, sqlite(Int32)

        var errorDescription: String? {
            switch self {
            case .invalidFile: L10n.string("tcc.error.databaseFile")
            case .unsupportedSchema: L10n.string("tcc.error.databaseSchema")
            case .sqlite(let code): L10n.format("tcc.error.databaseRead", Int(code))
            }
        }
    }

    private static func readDatabase(at path: String) throws -> [Row] {
        do {
            return try readDatabase(at: path, immutable: false)
        } catch DatabaseError.sqlite(let code) {
            // A read-only WAL database can need a writable -shm file. An immutable
            // connection can read a checkpointed snapshot without that file.
            guard !Task.isCancelled, [SQLITE_CANTOPEN, SQLITE_READONLY, SQLITE_IOERR].contains(code & 0xff) else {
                throw DatabaseError.sqlite(code)
            }
            return try readDatabase(at: path, immutable: true)
        }
    }

    private static func readDatabase(at path: String, immutable: Bool) throws -> [Row] {
        try Task.checkCancellation()
        guard path.hasPrefix("/"), !path.utf8.contains(0),
            let info = LibraryScanPaths.metadata(path), info.st_mode & S_IFMT == S_IFREG
        else { throw DatabaseError.invalidFile }

        var db: OpaquePointer?
        var flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX | SQLITE_OPEN_NOFOLLOW
        let filename: String
        if immutable {
            flags |= SQLITE_OPEN_URI
            filename = URL(fileURLWithPath: path).absoluteString + "?mode=ro&immutable=1"
        } else {
            filename = path
        }
        let opened = sqlite3_open_v2(filename, &db, flags, nil)
        defer { if let db { sqlite3_close(db) } }
        guard opened == SQLITE_OK, let db else { throw DatabaseError.sqlite(opened) }
        guard sqlite3_db_readonly(db, "main") == 1 else { throw DatabaseError.sqlite(SQLITE_READONLY) }
        sqlite3_extended_result_codes(db, 1)
        sqlite3_progress_handler(db, 1_000, { _ in Task.isCancelled ? 1 : 0 }, nil)
        let pragma = sqlite3_exec(db, "PRAGMA query_only = ON; PRAGMA trusted_schema = OFF;", nil, nil, nil)
        guard pragma == SQLITE_OK else { throw DatabaseError.sqlite(pragma) }

        var columns = Set<String>()
        try eachRow(db, "PRAGMA table_info(access)") { statement in
            if let name = text(statement, 1) { columns.insert(name.lowercased()) }
        }
        let modern = columns.contains("auth_value")
        guard columns.isSuperset(of: ["service", "client", "client_type"]), modern || columns.contains("allowed") else {
            throw DatabaseError.unsupportedSchema
        }
        let auth = modern ? "auth_value" : "allowed"
        let modified = columns.contains("last_modified") ? "last_modified" : "NULL"
        let indirect = columns.contains("indirect_object_identifier") ? "indirect_object_identifier" : "NULL"
        // Select only fixed, known columns. Order duplicates independently of table layout.
        let query = """
            SELECT service, client, client_type, \(auth), \(modified), \(indirect)
            FROM access ORDER BY 1, 2, 3, 6, 5, 4
            """
        var rows: [Row] = []
        try eachRow(db, query) { statement in
            guard let service = text(statement, 0), !service.isEmpty,
                let client = text(statement, 1), !client.isEmpty
            else { return }
            let authorization = integer(statement, 3)
            let state: TCCAuthState = switch (modern, authorization) {
            case (true, 2), (false, 1): .allowed
            case (true, 3): .limited
            case (_, 0): .denied
            default: .unknown
            }
            let date = integer(statement, 4).map { Date(timeIntervalSince1970: Double($0)) }
            let indirectObject = text(statement, 5)
            rows.append(Row(
                service: service, client: client, clientType: integer(statement, 2) ?? -1, authState: state,
                lastModified: date, indirectObject: indirectObject == "UNUSED" ? nil : indirectObject))
        }
        return rows
    }

    private static func eachRow(_ db: OpaquePointer, _ sql: String, visit: (OpaquePointer) -> Void) throws {
        var statement: OpaquePointer?
        let prepared = sqlite3_prepare_v3(db, sql, -1, UInt32(SQLITE_PREPARE_NO_VTAB), &statement, nil)
        guard prepared == SQLITE_OK, let statement else { throw DatabaseError.sqlite(prepared) }
        defer { sqlite3_finalize(statement) }
        while true {
            try Task.checkCancellation()
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { return }
            guard status == SQLITE_ROW else { throw DatabaseError.sqlite(status) }
            visit(statement)
        }
    }

    private static func text(_ statement: OpaquePointer, _ column: Int32) -> String? {
        guard sqlite3_column_type(statement, column) == SQLITE_TEXT,
            let bytes = sqlite3_column_text(statement, column)
        else { return nil }
        // Preserve embedded NUL so a malformed client cannot become a valid command operand.
        let count = Int(sqlite3_column_bytes(statement, column))
        return String(bytes: UnsafeBufferPointer(start: bytes, count: count), encoding: .utf8)
    }

    private static func integer(_ statement: OpaquePointer, _ column: Int32) -> Int? {
        guard sqlite3_column_type(statement, column) == SQLITE_INTEGER else { return nil }
        return Int(exactly: sqlite3_column_int64(statement, column))
    }
}

@MainActor
struct TCCResetService {
    var log = OperationLog()
    var runner: AppReceiptService.Runner = AppReceiptService.run

    private static let executable = "/usr/bin/tccutil"

    func resetAppPermission(service: String, bundleID: String) async -> CommandActionResult {
        await reset(service: service, bundleID: bundleID, action: "tcc_reset_app", allowAll: false)
    }

    func resetAppBeforeUninstall(bundleID: String, services: [String] = ["All"]) async -> [CommandActionResult] {
        var seen = Set<String>()
        var results: [CommandActionResult] = []
        for service in services where seen.insert(service).inserted {
            results.append(await reset(service: service, bundleID: bundleID, action: "tcc_reset_uninstall", allowAll: true))
        }
        return results
    }

    func resetWholeService(_ service: String) async -> CommandActionResult {
        await reset(service: service, bundleID: nil, action: "tcc_reset_service", allowAll: false)
    }

    private func reset(service: String, bundleID: String?, action: String, allowAll: Bool) async -> CommandActionResult {
        let validService = TCCServiceDescriptor.allowedResetServices.contains(service)
            || (allowAll && bundleID != nil && service == "All")
        let validID = bundleID.map(TCCAuditService.validBundleID) ?? true
        let safeService = validService ? service : nil
        let safeID = validID ? bundleID : nil
        let arguments = ["reset"] + [safeService, safeID].compactMap { $0 }
        let target = [safeService, safeID].compactMap { $0 }.joined(separator: " ")
        let title = L10n.format("tcc.reset.action", target)
        var result = CommandActionResult(
            title: title, command: ([Self.executable] + arguments).joined(separator: " "), succeeded: false)

        let rejection: String?
        if !validService {
            rejection = L10n.string("tcc.error.resetService")
        } else if !validID {
            rejection = L10n.string("tcc.error.resetBundleID")
        } else if let bundleID,
            TCCAuditService.isAppleClient(bundleID, appIsApple: false) || TCCAuditService.isTesseraClient(bundleID)
        {
            rejection = L10n.string("tcc.error.resetProtectedApp")
        } else if Task.isCancelled {
            rejection = L10n.string("tcc.error.resetCancelled")
        } else {
            rejection = nil
        }
        if let rejection {
            result.error = rejection
            recordResult(&result, action: action, target: target, status: "rejected")
            return result
        }

        do {
            try write(result.id, action: action, target: target, phase: "intent", status: "pending", error: nil)
        } catch {
            let detail = error.localizedDescription
            result.error = L10n.format("trash.error.logWriteFailed", detail)
            result.auditLogError = detail
            return result
        }

        let runner = self.runner
        let executable = Self.executable
        do {
            let output = try await Task.detached { try runner(executable, arguments) }.value
            result.succeeded = output.status == 0
            if !result.succeeded {
                let detail = output.error.trimmingCharacters(in: .whitespacesAndNewlines)
                result.error = detail.isEmpty ? L10n.format("uninstall.error.exitStatus", Int(output.status)) : detail
            }
        } catch {
            result.error = TrashService.describeError(error)
        }
        recordResult(&result, action: action, target: target, status: result.succeeded ? "success" : "failed")
        return result
    }

    private func recordResult(_ result: inout CommandActionResult, action: String, target: String, status: String) {
        do {
            try write(result.id, action: action, target: target, phase: "result", status: status, error: result.error)
        } catch {
            result.auditLogError = error.localizedDescription
        }
    }

    private func write(_ id: String, action: String, target: String, phase: String, status: String, error: String?) throws {
        try log.append(OperationLogEntry(
            timestamp: TrashService.timestamp(), operationID: id, phase: phase, action: action,
            path: target, bytes: 0, result: status, error: error))
    }
}
