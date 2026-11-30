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
    var brewExecutable: @MainActor () -> String?

    /// All methods write to the same audit file, including when injected in tests.
    var log: OperationLog { trashService.log }

    init(
        trashService: TrashService = TrashService(), runner: @escaping AppReceiptService.Runner = AppReceiptService.run,
        brewExecutable: @escaping @MainActor () -> String? = AppUninstallService.findBrew
    ) {
        self.trashService = trashService
        self.runner = runner
        self.brewExecutable = brewExecutable
    }

    static func findBrew() -> String? {
        ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"].first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Freeze identities when the review opens, then pass the same targets to
    /// `trash(frozenTargets:)` once the user confirms the selection.
    static func freezeTargets(apps: [AppRecord], selectedLeftovers: [AppLeftoverItem]) -> [TrashTarget] {
        var seen = Set<String>()
        let appTargets = apps.filter { $0.url.pathExtension.lowercased() == "app" }.map { app in
            TrashTarget(app, expectedIdentity: FileIdentity.capture(atPath: app.path))
        }
        let leftoverTargets = selectedLeftovers.map { item in
            TrashTarget(url: item.url, name: item.name, bytes: item.sizeBytes,
                expectedIdentity: FileIdentity.capture(atPath: item.path))
        }
        return (appTargets + leftoverTargets).filter { seen.insert($0.url.standardizedFileURL.path).inserted }
    }

    func trash(frozenTargets: [TrashTarget], forceStopRunning: Bool = false) async -> UninstallBatchReport {
        let report = await trashService.trashItems(frozenTargets, requireIdentity: true, forceStopRunning: forceStopRunning)
        return UninstallBatchReport(trashReport: report, auditLogError: report.auditLogError)
    }

    func uninstallHomebrewCask(token: String) async -> UninstallBatchReport {
        let action = "brew_uninstall_cask"
        var report = UninstallBatchReport()
        let title = L10n.format("uninstall.action.cask", token)
        let args = ["uninstall", "--zap", "--cask", token]
        let result: CommandActionResult
        if !AppReceiptService.validCaskToken(token) {
            result = rejected(action: action, target: token, title: title, command: "brew uninstall --zap --cask",
                error: L10n.string("uninstall.error.caskToken"), auditLogError: &report.auditLogError)
        } else if let executable = brewExecutable() {
            let attempt = await execute(executable, args, action: action, target: token, title: title)
            result = attempt.result
            report.auditLogError = attempt.auditError
        } else {
            result = rejected(action: action, target: token, title: title, command: "brew uninstall --zap --cask",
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
                let rejection = rejected(action: action, target: id, title: title, command: "\(executable) --forget",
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
                attempt = await execute("/usr/bin/osascript", ["-e", script, id], action: action, target: id, title: title,
                    commandLabel: "\(executable) --forget \(id) (administrator)")
                if report.auditLogError == nil { report.auditLogError = attempt.auditError }
            }
            report.pkgForgetResults?.append(attempt.result)
        }
        return report
    }

    /// `path` comes from the chosen app's review plan. The launch itself is
    /// audited because it hands off control to a vendor executable.
    func launchBundledUninstaller(at path: String) -> CommandActionResult {
        let action = "launch_bundled_uninstaller"
        let url = URL(fileURLWithPath: path).standardizedFileURL
        let title = L10n.string("uninstall.action.bundled")
        let command = "open \(url.path)"
        var auditError: String?
        let resolved = CoreTree.canonicalPath(url.path)
        let expected: FileAttributeType = url.pathExtension.lowercased() == "app" ? .typeDirectory : .typeRegular
        guard path.hasPrefix("/"), !path.split(separator: "/").contains(".."), !path.utf8.contains(0),
            AppReceiptService.isUninstaller(url), resolved == CoreTree.canonicalPath(url.deletingLastPathComponent().path) + "/" + url.lastPathComponent,
            let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
            attributes[.type] as? FileAttributeType == expected
        else {
            return rejected(action: action, target: path, title: title, command: command,
                error: L10n.string("uninstall.error.uninstallerPath"), auditLogError: &auditError)
        }
        if let rejection = trashService.rejection(for: url) {
            return rejected(action: action, target: path, title: title, command: command,
                error: rejection.message, auditLogError: &auditError)
        }
        let operationID = UUID().uuidString
        do {
            try write(operationID, phase: "intent", action: action, target: path, result: "pending", error: nil)
        } catch {
            return CommandActionResult(id: operationID, title: title, command: command, succeeded: false,
                error: L10n.format("trash.error.logWriteFailed", error.localizedDescription))
        }
        let succeeded = NSWorkspace.shared.open(url)
        var message = succeeded ? nil : L10n.string("uninstall.error.uninstallerOpen")
        do {
            try write(operationID, phase: "result", action: action, target: path,
                result: succeeded ? "success" : "failed", error: message)
        } catch {
            message = L10n.format("trash.error.logWriteFailed", error.localizedDescription)
        }
        return CommandActionResult(id: operationID, title: title, command: command, succeeded: succeeded, error: message)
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
            return Attempt(result: CommandActionResult(id: id, title: title, command: command, succeeded: false,
                error: L10n.format("trash.error.logWriteFailed", detail)), auditError: detail)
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
                denied = ["permission denied", "operation not permitted", "must be run as root", "must run as root",
                    "must be run by root", "requires root", "root privileges", "not authorized"].contains {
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
            try write(id, phase: "result", action: action, target: target,
                result: succeeded ? "success" : "failed", error: message)
        } catch {
            auditError = error.localizedDescription
        }
        return Attempt(result: CommandActionResult(id: id, title: title, command: command, succeeded: succeeded,
            error: message), auditError: auditError, permissionDenied: denied)
    }

    private func rejected(
        action: String, target: String, title: String, command: String, error: String, auditLogError: inout String?
    ) -> CommandActionResult {
        let id = UUID().uuidString
        do {
            try write(id, phase: "result", action: action, target: target, result: "rejected", error: error)
        } catch {
            if auditLogError == nil { auditLogError = error.localizedDescription }
        }
        return CommandActionResult(id: id, title: title, command: command, succeeded: false, error: error)
    }

    private func write(
        _ id: String, phase: String, action: String, target: String, result: String, error: String?
    ) throws {
        try log.append(OperationLogEntry(timestamp: TrashService.timestamp(), operationID: id, phase: phase,
            action: action, path: target, bytes: 0, result: result, error: error))
    }
}
