import AppKit
import Foundation

/// The caller selects the method and confirms the corresponding review.
enum UninstallMethod: String, Sendable, Equatable {
    case trash, homebrewCask, bundledUninstaller
}

struct CommandActionResult: Sendable, Equatable, Identifiable {
    var id = UUID().uuidString
    var title: String
    var command: String
    var succeeded: Bool
    var error: String?
    var auditLogError: String?
}

struct UninstallBatchReport: Sendable, Equatable {
    var trashReport = TrashBatchReport()
    var caskResults: [CommandActionResult]?
    var pkgForgetResults: [CommandActionResult]?
    var auditLogError: String?
}

@MainActor
struct AppUninstallService {
    var trashService: TrashService
    var runner: AppReceiptService.Runner
    /// Resolves the `brew` binary for a given Homebrew prefix (e.g. `/opt/homebrew`
    /// or `/usr/local`), returning `nil` if unavailable or prefix is unrecognized.
    var brewExecutable: @MainActor (String?) -> String?

    /// All methods write to the same audit file, including when injected in tests.
    var log: OperationLog { trashService.log }

    init(
        trashService: TrashService = TrashService(),
        runner: @escaping AppReceiptService.Runner = AppReceiptService.run,
        brewExecutable: @escaping @MainActor (String?) -> String? = AppUninstallService.findBrew(forPrefix:)
    ) {
        self.trashService = trashService
        self.runner = runner
        self.brewExecutable = brewExecutable
    }

    static let allowedBrewPrefixes = ["/opt/homebrew", "/usr/local"]

    static func findBrew(forPrefix prefix: String? = nil) -> String? {
        if let prefix {
            let std = URL(fileURLWithPath: prefix).standardizedFileURL.path
            guard allowedBrewPrefixes.contains(std) else { return nil }
            let candidate = std + "/bin/brew"
            return FileManager.default.isExecutableFile(atPath: candidate) ? candidate : nil
        }
        return allowedBrewPrefixes
            .map { $0 + "/bin/brew" }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Freeze identities when the review opens, then pass the same targets to
    /// `trash(frozenTargets:)` once the user confirms the selection.
    static func freezeTargets(apps: [AppRecord], selectedLeftovers: [AppLeftoverItem]) -> [TrashTarget] {
        var seen = Set<String>()
        let appTargets = apps.filter { $0.url.pathExtension.lowercased() == "app" }.map { app in
            TrashTarget(app, expectedIdentity: FileIdentity.capture(atPath: app.path))
        }
        let leftoverTargets = selectedLeftovers.map { item in
            TrashTarget(
                url: item.url,
                name: item.name,
                bytes: item.sizeBytes,
                expectedIdentity: FileIdentity.capture(atPath: item.path)
            )
        }
        return (appTargets + leftoverTargets).filter { seen.insert($0.url.standardizedFileURL.path).inserted }
    }

    func trash(frozenTargets: [TrashTarget], forceStopRunning: Bool = false) async -> UninstallBatchReport {
        let report = await trashService.trashItems(frozenTargets, requireIdentity: true, forceStopRunning: forceStopRunning)
        return UninstallBatchReport(trashReport: report, auditLogError: report.auditLogError)
    }

    /// Runs `brew uninstall --cask <token>` (WITHOUT `--zap`, so Tessera's frozen,
    /// user-reviewed leftover checklist handles associated data via Finder Trash
    /// and never wipes user content or overrides unchecked items).
    /// When `expectedAppURL` is provided, re-verifies the frozen `FileIdentity`
    /// before executing so a replaced or unrelated bundle is rejected.
    func uninstallHomebrewCask(
        token: String,
        brewPrefix: String? = nil,
        expectedAppURL: URL? = nil,
        expectedIdentity: FileIdentity? = nil
    ) async -> UninstallBatchReport {
        let action = "brew_uninstall_cask"
        var report = UninstallBatchReport()
        let title = L10n.format("uninstall.action.cask", token)
        let args = ["uninstall", "--cask", token]
        let result: CommandActionResult
        if !AppReceiptService.validCaskToken(token) {
            result = rejected(
                action: action, target: token, title: title, command: "brew uninstall --cask",
                error: L10n.string("uninstall.error.caskToken"), auditLogError: &report.auditLogError)
        } else if let appURL = expectedAppURL {
            guard let expectedIdentity else {
                result = rejected(
                    action: action, target: appURL.path, title: title, command: "brew uninstall --cask \(token)",
                    error: TrashRejection.unverifiedIdentity.message, auditLogError: &report.auditLogError)
                report.caskResults = [result]
                return report
            }
            guard let current = FileIdentity.capture(atPath: appURL.path), current == expectedIdentity else {
                result = rejected(
                    action: action, target: appURL.path, title: title, command: "brew uninstall --cask \(token)",
                    error: TrashRejection.identityChanged.message, auditLogError: &report.auditLogError)
                report.caskResults = [result]
                return report
            }
            if let executable = brewExecutable(brewPrefix) {
                let attempt = await execute(executable, args, action: action, target: token, title: title)
                result = attempt.result
                report.auditLogError = attempt.auditError
            } else {
                result = rejected(
                    action: action, target: token, title: title, command: "brew uninstall --cask \(token)",
                    error: L10n.string("uninstall.error.brewMissing"), auditLogError: &report.auditLogError)
            }
        } else if let executable = brewExecutable(brewPrefix) {
            let attempt = await execute(executable, args, action: action, target: token, title: title)
            result = attempt.result
            report.auditLogError = attempt.auditError
        } else {
            result = rejected(
                action: action, target: token, title: title, command: "brew uninstall --cask",
                error: L10n.string("uninstall.error.brewMissing"), auditLogError: &report.auditLogError)
        }
        report.caskResults = [result]
        return report
    }

    func forgetPackages(_ pkgIDs: [String]) async -> UninstallBatchReport {
        let action = "pkgutil_forget"
        let executable = AppReceiptService.pkgutil
        var report = UninstallBatchReport(pkgForgetResults: [])
        var seen = Set<String>()
        for id in pkgIDs where seen.insert(id).inserted {
            let title = L10n.format("uninstall.action.forget", id)
            guard AppReceiptService.validPkgID(id) else {
                let rejection = rejected(
                    action: action, target: id, title: title, command: "\(executable) --forget",
                    error: L10n.string("uninstall.error.pkgID"), auditLogError: &report.auditLogError)
                report.pkgForgetResults?.append(rejection)
                continue
            }
            var attempt = await execute(executable, ["--forget", id], action: action, target: id, title: title)
            if report.auditLogError == nil { report.auditLogError = attempt.auditError }
            if attempt.permissionDenied && attempt.auditError == nil {
                // The package ID is passed as argv, not embedded in the AppleScript.
                // `quoted form of` protects the operand in the only shell command.
                let script = """
                    on run argv
                        do shell script "/usr/sbin/pkgutil --forget " & quoted form of (item 1 of argv) with administrator privileges
                    end run
                    """
                attempt = await execute(
                    "/usr/bin/osascript", ["-e", script, id], action: action, target: id, title: title,
                    commandLabel: "\(executable) --forget \(id) (administrator)")
                if report.auditLogError == nil { report.auditLogError = attempt.auditError }
            }
            report.pkgForgetResults?.append(attempt.result)
        }
        return report
    }

    /// Launches a verified bundled uninstaller after re-checking its canonical path,
    /// type, frozen identity, and (when provided) its owning app's frozen identity.
    func launchBundledUninstaller(
        at path: String,
        expectedIdentity: FileIdentity? = nil,
        forApp appURL: URL? = nil,
        expectedAppIdentity: FileIdentity? = nil,
        applicationsRoot: URL = URL(fileURLWithPath: "/Applications")
    ) -> CommandActionResult {
        let action = "launch_bundled_uninstaller"
        let url = URL(fileURLWithPath: path).standardizedFileURL
        let title = L10n.string("uninstall.action.bundled")
        let command = "open \(url.path)"
        var auditError: String?
        let resolved = CoreTree.canonicalPath(url.path)
        let parentCanonical = CoreTree.canonicalPath(url.deletingLastPathComponent().path)
        let expectedJoined = ZapRuleCatalog.joinPath(parentCanonical, url.lastPathComponent)
        let expectedType: FileAttributeType = url.pathExtension.lowercased() == "app" ? .typeDirectory : .typeRegular
        guard path.hasPrefix("/"), !path.split(separator: "/").contains(".."), !path.utf8.contains(0),
            AppReceiptService.isUninstaller(url), resolved == expectedJoined,
            let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
            attributes[.type] as? FileAttributeType == expectedType
        else {
            return rejected(
                action: action, target: path, title: title, command: command,
                error: L10n.string("uninstall.error.uninstallerPath"), auditLogError: &auditError)
        }
        if let rejection = trashService.rejection(for: url) {
            return rejected(
                action: action, target: path, title: title, command: command,
                error: rejection.message, auditLogError: &auditError)
        }
        if let expectedIdentity {
            guard let current = FileIdentity.capture(atPath: url.path), current == expectedIdentity else {
                return rejected(
                    action: action, target: path, title: title, command: command,
                    error: TrashRejection.identityChanged.message, auditLogError: &auditError)
            }
        }
        if let appURL {
            guard let expectedAppIdentity,
                let currentApp = FileIdentity.capture(atPath: appURL.path),
                currentApp == expectedAppIdentity,
                let currentUninstaller = AppReceiptService.bundledUninstaller(
                    for: appURL, applicationsRoot: applicationsRoot),
                CoreTree.canonicalPath(currentUninstaller) == resolved
            else {
                return rejected(
                    action: action, target: path, title: title, command: command,
                    error: TrashRejection.identityChanged.message, auditLogError: &auditError)
            }
        }
        let operationID = UUID().uuidString
        do {
            try write(operationID, phase: "intent", action: action, target: path, result: "pending", error: nil)
        } catch {
            let detail = error.localizedDescription
            return CommandActionResult(
                id: operationID, title: title, command: command, succeeded: false,
                error: L10n.format("trash.error.logWriteFailed", detail), auditLogError: detail)
        }
        let succeeded = NSWorkspace.shared.open(url)
        let message = succeeded ? nil : L10n.string("uninstall.error.uninstallerOpen")
        var postAuditError: String?
        do {
            try write(
                operationID, phase: "result", action: action, target: path,
                result: succeeded ? "success" : "failed", error: message)
        } catch {
            postAuditError = error.localizedDescription
        }
        return CommandActionResult(
            id: operationID, title: title, command: command, succeeded: succeeded,
            error: message, auditLogError: postAuditError)
    }

    private struct Attempt {
        let result: CommandActionResult
        let auditError: String?
        var permissionDenied = false
    }

    private func execute(
        _ executable: String, _ arguments: [String], action: String, target: String, title: String,
        commandLabel: String? = nil
    ) async -> Attempt {
        let command = commandLabel ?? ([executable] + arguments).joined(separator: " ")
        let id = UUID().uuidString
        do {
            try write(id, phase: "intent", action: action, target: target, result: "pending", error: nil)
        } catch {
            let detail = error.localizedDescription
            return Attempt(
                result: CommandActionResult(
                    id: id, title: title, command: command, succeeded: false,
                    error: L10n.format("trash.error.logWriteFailed", detail), auditLogError: detail),
                auditError: detail)
        }

        let runner = self.runner
        var succeeded = false
        var denied = false
        var message: String?
        do {
            let output = try await Task.detached { try runner(executable, arguments) }.value
            succeeded = output.status == 0
            if !succeeded {
                let error = output.error.trimmingCharacters(in: .whitespacesAndNewlines)
                let lowered = error.lowercased()
                denied = [
                    "permission denied", "operation not permitted", "must be run as root", "must run as root",
                    "must be run by root", "requires root", "root privileges", "not authorized",
                ].contains {
                    lowered.contains($0)
                }
                message = error.isEmpty ? L10n.format("uninstall.error.exitStatus", Int(output.status)) : error
            }
        } catch {
            denied = TrashService.isPermissionError(error)
            message = TrashService.describeError(error)
        }
        var auditError: String?
        do {
            try write(
                id, phase: "result", action: action, target: target,
                result: succeeded ? "success" : "failed", error: message)
        } catch {
            auditError = error.localizedDescription
        }
        return Attempt(
            result: CommandActionResult(
                id: id, title: title, command: command, succeeded: succeeded,
                error: message, auditLogError: auditError),
            auditError: auditError, permissionDenied: denied)
    }

    private func rejected(
        action: String, target: String, title: String, command: String, error: String, auditLogError: inout String?
    ) -> CommandActionResult {
        let id = UUID().uuidString
        var writeErr: String?
        do {
            try write(id, phase: "result", action: action, target: target, result: "rejected", error: error)
        } catch {
            writeErr = error.localizedDescription
            if auditLogError == nil { auditLogError = writeErr }
        }
        return CommandActionResult(
            id: id, title: title, command: command, succeeded: false, error: error, auditLogError: writeErr)
    }

    private func write(
        _ id: String, phase: String, action: String, target: String, result: String, error: String?
    ) throws {
        try log.append(
            OperationLogEntry(
                timestamp: TrashService.timestamp(), operationID: id, phase: phase,
                action: action, path: target, bytes: 0, result: result, error: error))
    }
}
