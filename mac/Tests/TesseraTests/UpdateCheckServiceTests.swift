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
}
