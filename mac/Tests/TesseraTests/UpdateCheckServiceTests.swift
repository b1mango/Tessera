import Foundation
import Testing
@testable import Tessera

@Suite("UpdateCheckService & UI Polish")
struct UpdateCheckServiceTests {
    @Test("AppVersion parses v-prefixes, semver tuples, and prerelease ordering")
    func versionComparison() {
        #expect(AppVersion("0.0.1")! < AppVersion("v0.4.0")!)
        #expect(AppVersion("v0.4.0-beta.1")! < AppVersion("v0.4.0")!)
        #expect(AppVersion("0.10.0")! > AppVersion("0.9.9")!)
        #expect(AppVersion("1.2") == AppVersion("v1.2.0"))
        #expect(AppVersion("not-a-version") == nil)
    }

    @Test("UpdateCheckService detects newer release and validates GitHub release URL")
    func newerReleaseAndURLValidation() async {
        let json = """
        {
          "tag_name": "v0.5.0",
          "html_url": "https://github.com/b1mango/Tessera/releases/tag/v0.5.0",
          "draft": false
        }
        """.data(using: .utf8)!
        let service = UpdateCheckService { request in
            #expect(request.url == UpdateCheckService.latestReleaseEndpoint)
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (json, response)
        }
        let status = await service.check(currentVersion: "0.4.0")
        #expect(
            status
                == .available(
                    latest: "0.5.0",
                    releaseURL: URL(string: "https://github.com/b1mango/Tessera/releases/tag/v0.5.0")!
                ))
    }

    @Test("UpdateCheckService rejects untrusted release URLs and falls back safely")
    func untrustedURLFallback() {
        let json = """
        {
          "tag_name": "v1.0.0",
          "html_url": "https://evil.example.com/download.dmg",
          "draft": false
        }
        """.data(using: .utf8)!
        let status = UpdateCheckService.evaluate(data: json, currentVersion: "0.0.1")
        #expect(status == .available(latest: "1.0.0", releaseURL: UpdateCheckService.releasesPageURL))
    }

    @Test("UpdateCheckService handles up-to-date, 404 (no release), and network failures")
    func statusVariants() async {
        let same = """
        {"tag_name": "v0.4.0", "html_url": "https://github.com/b1mango/Tessera/releases/tag/v0.4.0"}
        """.data(using: .utf8)!
        let upToDateService = UpdateCheckService { request in
            (same, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        #expect(await upToDateService.check(currentVersion: "0.4.0") == .upToDate(current: "0.4.0"))

        let noReleaseService = UpdateCheckService { request in
            (Data(), HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!)
        }
        #expect(await noReleaseService.check(currentVersion: "0.0.1") == .noReleasePublished)

        let offlineService = UpdateCheckService { _ in
            throw URLError(.notConnectedToInternet)
        }
        if case .failed(let message) = await offlineService.check(currentVersion: "0.0.1") {
            #expect(!message.isEmpty)
        } else {
            Issue.record("Expected .failed on offline error")
        }
    }

    @Test("Decimal threshold formatting yields crisp integer MB/GB values")
    func decimalThresholds() {
        for mb in [UInt32(100), 200, 500, 1000, 2000] {
            let text = Format.bytes(UInt64(mb) * 1_000_000)
            #expect(!text.contains("."), "Expected clean integer threshold for \(mb) MB, got \(text)")
        }
    }

    @Test("Known TCC descriptors expose non-empty plain-language summaries and symbols")
    func tccPlainSummaries() {
        let fda = TCCServiceDescriptor.forService("kTCCServiceSystemPolicyAllFiles")
        #expect(!fda.plainSummary.isEmpty)
        #expect(!fda.plainSummary.hasPrefix("tcc.summary."))
        #expect(!fda.symbolName.isEmpty)
    }

    @Test("Chunked trash batching merges Finder IPCs, batches audit log fsyncs, and emits progress")
    @MainActor
    func chunkedTrashBatchingAndProgress() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tessera-chunk-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        var targets: [TrashTarget] = []
        for idx in 0..<12 {
            let file = root.appendingPathComponent("cache-\(idx).tmp")
            try Data("hello-\(idx)".utf8).write(to: file)
            let identity = try #require(FileIdentity.capture(atPath: file.path))
            targets.append(TrashTarget(url: file, name: file.lastPathComponent, bytes: 100, expectedIdentity: identity))
        }

        let logDir = root.appendingPathComponent("logs", isDirectory: true)
        var batchCalls = 0
        var batchedCount = 0
        let service = TrashService(
            log: OperationLog(directory: logDir),
            home: root.path,
            selfBundle: root.appendingPathComponent("Tessera.app"),
            recycle: { url in try FileManager.default.removeItem(at: url) },
            recycleBatch: { urls in
                batchCalls += 1
                batchedCount += urls.count
                for url in urls { try FileManager.default.removeItem(at: url) }
            }
        )

        var progressEvents: [TrashProgress] = []
        let report = await service.trashItems(
            targets,
            requireIdentity: true,
            preExecuteCheck: { _, _ in nil },
            chunkedBatchFilter: { _ in true },
            onProgress: { progressEvents.append($0) }
        )

        #expect(report.failed.isEmpty)
        #expect(report.succeeded.count == 12)
        #expect(batchCalls == 1)
        #expect(batchedCount == 12)
        #expect(progressEvents.last?.completed == 12)
        #expect(progressEvents.last?.freedBytes == 1200)
        let logged = try OperationLog(directory: logDir).entries()
        #expect(logged.count == 24) // 12 write-ahead intents + 12 results
    }

    @Test("Input-control whole-service resets are hard-blocked and excluded from batch revocation")
    @MainActor
    func inputControlSafetyGate() async throws {
        let logDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tessera-tcc-guard-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: logDir) }

        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func inc() { lock.withLock { value += 1 } }
            var count: Int { lock.withLock { value } }
        }
        let counter = Counter()
        let resetService = TCCResetService(
            log: OperationLog(directory: logDir),
            runner: { _, _ in
                counter.inc()
                return AppReceiptService.CommandOutput(status: 0, output: Data(), error: "")
            }
        )

        for service in ["Accessibility", "ListenEvent", "PostEvent"] {
            let result = await resetService.resetWholeService(service)
            #expect(!result.succeeded, "Whole-service reset of \(service) must be hard-blocked")
        }
        #expect(counter.count == 0)

        let model = PermissionsModel(resetService: resetService, fullDiskAccess: true)
        let accEntry = TCCEntry(
            id: "acc", scope: .system, rawService: "kTCCServiceAccessibility",
            descriptor: TCCServiceDescriptor.forService("kTCCServiceAccessibility"),
            client: "com.vendor.helper", clientType: 0, authState: .allowed,
            lastModified: nil, indirectObject: nil, appName: "Helper", appPath: "/Applications/Helper.app",
            appLastUsedDate: nil, clientStatus: .installed, isHighRiskDormant: true,
            isApple: false, isTessera: false
        )
        let camEntry = TCCEntry(
            id: "cam", scope: .user, rawService: "kTCCServiceCamera",
            descriptor: TCCServiceDescriptor.forService("kTCCServiceCamera"),
            client: "com.vendor.cam", clientType: 0, authState: .allowed,
            lastModified: nil, indirectObject: nil, appName: "Cam", appPath: "/Applications/Cam.app",
            appLastUsedDate: nil, clientStatus: .installed, isHighRiskDormant: true,
            isApple: false, isTessera: false
        )
        #expect(accEntry.descriptor.isInputControl)
        #expect(!model.canBatchReset(accEntry))
        #expect(model.canBatchReset(camEntry))
    }
}
