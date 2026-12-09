import Foundation

/// Parsed semantic version for comparing local `CFBundleShortVersionString`
/// against GitHub Releases tags (e.g. `v0.4.0`, `0.4.1-beta.1`).
struct AppVersion: Comparable, Equatable, Sendable {
    let major: Int
    let minor: Int
    let patch: Int
    let prerelease: String?

    init?(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let stripped = (trimmed.hasPrefix("v") || trimmed.hasPrefix("V"))
            ? String(trimmed.dropFirst())
            : trimmed
        let withoutBuild = stripped.split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? stripped
        let parts = withoutBuild.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let core = parts[0].split(separator: ".").map(String.init)
        guard !core.isEmpty, core.count <= 3 else { return nil }
        var nums: [Int] = []
        for component in core {
            guard !component.isEmpty, let value = Int(component), value >= 0 else { return nil }
            nums.append(value)
        }
        self.major = nums[0]
        self.minor = nums.count > 1 ? nums[1] : 0
        self.patch = nums.count > 2 ? nums[2] : 0
        self.prerelease = parts.count > 1 && !parts[1].isEmpty ? String(parts[1]) : nil
    }

    var displayString: String {
        let base = "\(major).\(minor).\(patch)"
        if let prerelease { return "\(base)-\(prerelease)" }
        return base
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }
        switch (lhs.prerelease, rhs.prerelease) {
        case (nil, nil): return false
        case (nil, .some): return false
        case (.some, nil): return true
        case (.some(let l), .some(let r)):
            return l.compare(r, options: [.numeric, .caseInsensitive]) == .orderedAscending
        }
    }
}

/// On-demand update check status rendered inline in Settings → About.
enum UpdateCheckStatus: Equatable, Sendable {
    case idle
    case checking
    case upToDate(current: String)
    case noReleasePublished
    case available(latest: String, releaseURL: URL)
    case failed(String)
}

/// Strictly user-initiated GitHub Releases update checker (zero background polling).
struct UpdateCheckService: Sendable {
    static let repositorySlug = "b1mango/Tessera"
    static let latestReleaseEndpoint = URL(string: "https://api.github.com/repos/\(repositorySlug)/releases/latest")!
    static let releasesPageURL = URL(string: "https://github.com/\(repositorySlug)/releases")!

    typealias FetchHandler = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    private struct GitHubReleasePayload: Decodable {
        let tagName: String
        let htmlURL: String?
        let draft: Bool?
        let prerelease: Bool?

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case htmlURL = "html_url"
            case draft
            case prerelease
        }
    }

    private let fetch: FetchHandler

    init(fetch: @escaping FetchHandler = UpdateCheckService.defaultFetch) {
        self.fetch = fetch
    }

    func check(currentVersion: String) async -> UpdateCheckStatus {
        var request = URLRequest(url: Self.latestReleaseEndpoint)
        request.httpMethod = "GET"
        request.timeoutInterval = 10
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("Tessera/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await fetch(request)
        } catch is CancellationError {
            return .idle
        } catch {
            return .failed(L10n.string("settings.update.networkError"))
        }

        switch response.statusCode {
        case 200:
            return Self.evaluate(data: data, currentVersion: currentVersion)
        case 404:
            return .noReleasePublished
        case 403, 429:
            return .failed(L10n.string("settings.update.rateLimited"))
        default:
            return .failed(L10n.format("settings.update.httpError", "\(response.statusCode)"))
        }
    }

    static func evaluate(data: Data, currentVersion: String) -> UpdateCheckStatus {
        guard let payload = try? JSONDecoder().decode(GitHubReleasePayload.self, from: data) else {
            return .failed(L10n.string("settings.update.parseError"))
        }
        if payload.draft == true {
            return .noReleasePublished
        }
        guard let remote = AppVersion(payload.tagName),
            let local = AppVersion(currentVersion)
        else {
            return .failed(L10n.string("settings.update.parseError"))
        }
        if remote > local {
            let safeURL = validatedReleaseURL(payload.htmlURL) ?? releasesPageURL
            return .available(latest: remote.displayString, releaseURL: safeURL)
        }
        return .upToDate(current: local.displayString)
    }

    /// Only accepts `https://github.com/b1mango/Tessera/releases...` URLs.
    static func validatedReleaseURL(_ raw: String?) -> URL? {
        guard let raw,
            let url = URL(string: raw),
            url.scheme?.lowercased() == "https",
            url.host?.lowercased() == "github.com"
        else { return nil }
        let prefix = "/\(repositorySlug.lowercased())/releases"
        let normalizedPath = url.path.lowercased()
        guard normalizedPath == prefix || normalizedPath.hasPrefix(prefix + "/") else { return nil }
        return url
    }

    private static func defaultFetch(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 12
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        return (data, http)
    }
}
