import CoreServices
import Darwin
import Foundation
import Security

/// How an application bundle is code-signed.
enum AppSigningKind: String, Sendable, CaseIterable, Comparable {
    case apple, appStore, developerID, development, selfSigned, adHoc, unsigned

    var title: String { L10n.string("apps.signing.\(rawValue)") }

    /// Trust order used for sorting: Apple first, unsigned last.
    private var rank: Int { Self.allCases.firstIndex(of: self) ?? 0 }
    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rank < rhs.rank }
}

/// Where an application came from.
enum AppInstallSource: String, Sendable, CaseIterable, Comparable {
    case apple, appStore, homebrew, pkg, manual

    var title: String { L10n.string("apps.source.\(rawValue)") }

    private var rank: Int { Self.allCases.firstIndex(of: self) ?? 0 }
    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rank < rhs.rank }
}

/// CPU slices found in the main executable.
enum AppArchitecture: String, Sendable, CaseIterable, Comparable {
    case appleSilicon, universal, intel, unknown

    var title: String { L10n.string("apps.arch.\(rawValue)") }

    private var rank: Int { Self.allCases.firstIndex(of: self) ?? 0 }
    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rank < rhs.rank }
}

/// Native metadata of one `.app` bundle. Icons are loaded separately on the
/// main actor because `NSImage` is not `Sendable`.
struct AppRecord: Sendable, Identifiable, Hashable {
    var id: String { path }

    var path: String
    var name: String
    var sizeBytes: UInt64
    var version: String
    var bundleID: String
    var minOS: String
    var publisher: String
    /// Leaf certificate common name; empty for ad-hoc or unsigned code.
    var certificate: String
    var signingKind: AppSigningKind
    var teamID: String
    var installDate: Date?
    var modifiedDate: Date?
    var lastUsedDate: Date?
    var installSource: AppInstallSource
    var architecture: AppArchitecture
    /// Lives under `/System/Applications`.
    var isSystemLocation: Bool

    var caskToken: String? = nil
    var caskPrefix: String? = nil
    var pkgReceiptIDs: [String] = []
    var sharedPkgReceiptIDs: Set<String> = []
    var bundledUninstallerPath: String? = nil
    var associatedBytes: UInt64 = 0
    var associatedCount: Int = 0

    var totalSizeBytes: UInt64 { sizeBytes &+ associatedBytes }
    var url: URL { URL(fileURLWithPath: path) }
    var isApple: Bool { installSource == .apple || signingKind == .apple }
    /// Certificate column text: the signing kind, which the inspector expands.
    var certificateSummary: String { signingKind.title }
    var installLocation: String { (path as NSString).deletingLastPathComponent }
}

/// Signing facts read through the Security framework.
struct AppSigningInfo: Sendable, Equatable {
    var kind: AppSigningKind
    var certificate: String
    var teamID: String
    /// Organization parsed from the certificate, when it names one.
    var organization: String?
}

/// Scans application folders off the main thread.
struct AppInventoryService: Sendable {
    struct Options: Sendable, Equatable {
        var includeSystem = false
        /// Overrides the standard folders (tests).
        var roots: [URL]?
        var maxConcurrency = max(8, ProcessInfo.processInfo.activeProcessorCount)
        var caskrooms = HomebrewCaskInfo.defaultCaskrooms
        var receiptsRoot = AppReceiptService.defaultReceiptsRoot
        /// Known Full Disk Access state; `nil` probes it before scanning.
        var hasFullDiskAccess: Bool?
    }

    static func defaultRoots(includeSystem: Bool) -> [URL] {
        var roots = [
            URL(fileURLWithPath: "/Applications"),
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications"),
        ]
        if includeSystem {
            roots.append(URL(fileURLWithPath: "/System/Applications"))
        }
        return roots
    }

    private static let scanQueue = DispatchQueue(
        label: "com.tessera.app-inventory",
        qos: .userInitiated,
        attributes: .concurrent
    )

    /// Reads every bundle concurrently. `progress` receives (done, total).
    func scan(
        options: Options = Options(),
        progress: @escaping @Sendable (Int, Int) -> Void = { _, _ in }
    ) async -> [AppRecord] {
        let roots = options.roots ?? Self.defaultRoots(includeSystem: options.includeSystem)
        let hasFullDiskAccess = options.hasFullDiskAccess ?? SystemStatusService.hasFullDiskAccess()
        let bundles = Self.appBundles(in: roots, skippingProtectedLinks: !hasFullDiskAccess)
        let scanPaths = LibraryScanPaths(
            home: LibraryScanPaths.standardized(FileManager.default.homeDirectoryForCurrentUser.path),
            hasFullDiskAccess: hasFullDiskAccess
        )
        async let casksTask: HomebrewCaskInfo = withCheckedContinuation { continuation in
            Self.scanQueue.async {
                let info = HomebrewCaskInfo(
                    caskrooms: options.caskrooms,
                    canReadPath: { itemPath, rootPath in
                        scanPaths.canInspect(itemPath) && scanPaths.isUnredirected(itemPath, under: rootPath)
                    },
                    canInspectTarget: { targetPath in
                        scanPaths.canInspect(targetPath)
                    }
                )
                continuation.resume(returning: info)
            }
        }
        async let receiptsTask: PkgReceiptIndex = withCheckedContinuation { continuation in
            Self.scanQueue.async {
                let index = PkgReceiptIndex(
                    directory: options.receiptsRoot,
                    appURLs: bundles,
                    hasFullDiskAccess: hasFullDiskAccess
                )
                continuation.resume(returning: index)
            }
        }
        let (casks, receipts) = await (casksTask, receiptsTask)
        let total = bundles.count
        progress(0, total)
        return await withTaskGroup(of: AppRecord?.self) { group in
            var iterator = bundles.makeIterator()
            var results: [AppRecord] = []
            results.reserveCapacity(total)
            @Sendable func inspectOffPool(_ url: URL) async -> AppRecord? {
                guard !Task.isCancelled else { return nil }
                return await withCheckedContinuation { continuation in
                    Self.scanQueue.async {
                        continuation.resume(returning: Self.record(for: url, casks: casks, receipts: receipts))
                    }
                }
            }
            for _ in 0..<max(1, options.maxConcurrency) {
                guard !Task.isCancelled, let url = iterator.next() else { break }
                group.addTask { await inspectOffPool(url) }
            }
            var done = 0
            for await record in group {
                if Task.isCancelled {
                    group.cancelAll()
                    break
                }
                done += 1
                if let record { results.append(record) }
                if done % 4 == 0 || done == total { progress(done, total) }
                if let url = iterator.next() {
                    group.addTask { await inspectOffPool(url) }
                }
            }
            return results.sorted { $0.sizeBytes > $1.sizeBytes }
        }
    }

    // MARK: Discovery

    /// `.app` bundles directly in each root, plus one level of plain subfolders
    /// (for example `/Applications/Utilities`). Duplicates are dropped.
    ///
    /// With `skippingProtectedLinks` (no Full Disk Access), symbolic links whose
    /// target lies in a consent-guarded folder (`~/Desktop`, `~/Downloads`, …)
    /// are skipped without touching the target, so no folder prompt appears.
    static func appBundles(
        in roots: [URL],
        skippingProtectedLinks: Bool = false,
        home: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> [URL] {
        let fm = FileManager.default
        var seen = Set<String>()
        var result: [URL] = []
        func add(_ url: URL) {
            let key = url.standardizedFileURL.path
            if seen.insert(key).inserted { result.append(url.standardizedFileURL) }
        }
        func isBlocked(_ url: URL) -> Bool {
            skippingProtectedLinks && leadsIntoProtectedLocation(url, home: home)
        }
        for root in roots where !isBlocked(root) {
            guard let items = try? fm.contentsOfDirectory(
                at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles])
            else { continue }
            for item in items where !isBlocked(item) {
                if item.pathExtension == "app" {
                    add(item)
                    continue
                }
                let isDirectory = (try? item.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
                guard isDirectory,
                    let nested = try? fm.contentsOfDirectory(
                        at: item, includingPropertiesForKeys: [.isSymbolicLinkKey], options: [.skipsHiddenFiles])
                else { continue }
                nested.filter { $0.pathExtension == "app" && !isBlocked($0) }.forEach(add)
            }
        }
        return result
    }

    /// Whether `url`, or the chain of symbolic links starting at it, points into
    /// a consent-guarded folder. Only `lstat`/`readlink` on the links outside
    /// guarded folders are used; a guarded target itself is never touched.
    static func leadsIntoProtectedLocation(
        _ url: URL, home: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> Bool {
        let fm = FileManager.default
        var current = url.standardizedFileURL.path
        for _ in 0..<16 {
            if ProtectedLocations.contains(current, home: home) { return true }
            guard let target = try? fm.destinationOfSymbolicLink(atPath: current) else { return false }
            let base = (current as NSString).deletingLastPathComponent
            let absolute = target.hasPrefix("/") ? target : base + "/" + target
            current = URL(fileURLWithPath: absolute).standardized.path
        }
        // A loop of links: treat as unsafe rather than following it further.
        return true
    }

    // MARK: One bundle

    static func record(
        for url: URL, caskApps: Set<String> = [], casks: HomebrewCaskInfo? = nil, receipts: PkgReceiptIndex? = nil
    ) -> AppRecord? {
        let fm = FileManager.default
        let path = url.path
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else { return nil }

        let info = NSDictionary(contentsOf: url.appendingPathComponent("Contents/Info.plist")) as? [String: Any] ?? [:]
        func string(_ key: String) -> String { (info[key] as? String)?.trimmingCharacters(in: .whitespaces) ?? "" }

        let shortVersion = string("CFBundleShortVersionString")
        let build = string("CFBundleVersion")
        let version: String
        switch (shortVersion.isEmpty, build.isEmpty || build == shortVersion) {
        case (true, _): version = build
        case (false, true): version = shortVersion
        case (false, false): version = "\(shortVersion) (\(build))"
        }

        let resolved = url.resolvingSymlinksInPath()
        let values = try? resolved.resourceValues(forKeys: [
            .addedToDirectoryDateKey, .creationDateKey, .contentModificationDateKey,
        ])
        let signing = signingInfo(for: resolved)
        let isSystemLocation = resolved.path.hasPrefix("/System/")
        let copyrightHolder = publisher(fromCopyright: string("NSHumanReadableCopyright"))

        let publisher: String
        switch signing.kind {
        case .apple:
            publisher = "Apple Inc."
        case .developerID, .development, .selfSigned:
            publisher = signing.organization ?? copyrightHolder ?? ""
        case .appStore, .adHoc, .unsigned:
            publisher = copyrightHolder ?? signing.organization ?? ""
        }

        let executableName = string("CFBundleExecutable")
        let architecture =
            executableName.isEmpty
            ? .unknown
            : self.architecture(ofExecutable: resolved.appendingPathComponent("Contents/MacOS/\(executableName)"))

        let bundleID = string("CFBundleIdentifier")
        let caskEntry = casks?.entry(for: url)
        let caskToken = caskEntry?.token
        // Only expose `caskPrefix` (which enables `brew uninstall --cask`) when
        // the cask is single-app AND its exact installed path is verified.
        let caskPrefix = caskEntry?.isBrewUninstallable == true ? caskEntry?.brewPrefix : nil
        let pkgReceiptIDs = receipts?.receiptIDs(for: url, bundleID: bundleID) ?? []
        let sharedPkgReceiptIDs = receipts?.sharedReceiptIDs(for: url, receiptIDs: pkgReceiptIDs) ?? []

        return AppRecord(
            path: path,
            name: displayName(for: url, info: info),
            sizeBytes: allocatedSize(of: resolved),
            version: version,
            bundleID: bundleID,
            minOS: string("LSMinimumSystemVersion"),
            publisher: publisher,
            certificate: signing.certificate,
            signingKind: signing.kind,
            teamID: signing.teamID,
            installDate: values?.addedToDirectoryDate ?? values?.creationDate,
            modifiedDate: values?.contentModificationDate,
            lastUsedDate: lastUsedDate(of: url),
            installSource: installSource(
                for: url, resolved: resolved, signing: signing, isSystemLocation: isSystemLocation,
                caskApps: caskApps, caskToken: caskToken, pkgReceiptIDs: pkgReceiptIDs),
            architecture: architecture,
            isSystemLocation: isSystemLocation,
            caskToken: caskToken,
            caskPrefix: caskPrefix,
            pkgReceiptIDs: pkgReceiptIDs,
            sharedPkgReceiptIDs: sharedPkgReceiptIDs,
            bundledUninstallerPath: AppReceiptService.bundledUninstaller(for: url)
        )
    }

    /// Finder's localized name without the `.app` extension.
    static func displayName(for url: URL, info: [String: Any]) -> String {
        var name = FileManager.default.displayName(atPath: url.path)
        if name.hasSuffix(".app") { name = String(name.dropLast(4)) }
        if name.isEmpty {
            name = (info["CFBundleDisplayName"] as? String) ?? (info["CFBundleName"] as? String)
                ?? url.deletingPathExtension().lastPathComponent
        }
        return name
    }

    /// Allocated bytes, including a single file or link's own blocks.
    /// Uses `fts_open(FTS_PHYSICAL | FTS_NOCHDIR)` so symlinks are never followed
    /// and large `.app` bundles scan ~5-6× faster than `FileManager.enumerator`.
    static func allocatedSize(of url: URL) -> UInt64 {
        let path = url.path
        var info = stat()
        guard lstat(path, &info) == 0 else { return 0 }
        guard (info.st_mode & S_IFMT) == S_IFDIR else {
            return UInt64(max(0, info.st_blocks)) &* 512
        }
        return path.withCString { cPath -> UInt64 in
            var argv: [UnsafeMutablePointer<CChar>?] = [UnsafeMutablePointer(mutating: cPath), nil]
            guard let fts = fts_open(&argv, FTS_PHYSICAL | FTS_NOCHDIR, nil) else { return 0 }
            defer { fts_close(fts) }
            var total: UInt64 = 0
            var visited = 0
            while let entry = fts_read(fts) {
                visited &+= 1
                if (visited & 0x3FF) == 0 && Task.isCancelled { break }
                let kind = Int32(entry.pointee.fts_info)
                if kind == FTS_F || kind == FTS_SL || kind == FTS_SLNONE || kind == FTS_D || kind == FTS_DEFAULT {
                    if let statPtr = entry.pointee.fts_statp {
                        total &+= UInt64(max(0, statPtr.pointee.st_blocks)) &* 512
                    }
                }
            }
            return total
        }
    }

    /// Spotlight's `kMDItemLastUsedDate`, when indexed.
    static func lastUsedDate(of url: URL) -> Date? {
        guard let item = MDItemCreateWithURL(kCFAllocatorDefault, url as CFURL) else { return nil }
        return MDItemCopyAttribute(item, kMDItemLastUsedDate) as? Date
    }

    // MARK: Signing

    static func signingInfo(for url: URL) -> AppSigningInfo {
        let unsigned = AppSigningInfo(kind: .unsigned, certificate: "", teamID: "", organization: nil)
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &staticCode) == errSecSuccess, let staticCode else {
            return unsigned
        }
        var infoRef: CFDictionary?
        let flags = SecCSFlags(rawValue: UInt32(kSecCSSigningInformation))
        guard SecCodeCopySigningInformation(staticCode, flags, &infoRef) == errSecSuccess,
            let info = infoRef as? [String: Any],
            info[kSecCodeInfoIdentifier as String] != nil
        else { return unsigned }

        let teamID = info[kSecCodeInfoTeamIdentifier as String] as? String ?? ""
        let codeFlags = (info[kSecCodeInfoFlags as String] as? NSNumber)?.uint32Value ?? 0
        let certificates = info[kSecCodeInfoCertificates as String] as? [SecCertificate] ?? []
        if codeFlags & SecCodeSignatureFlags.adhoc.rawValue != 0 || certificates.isEmpty {
            return AppSigningInfo(kind: .adHoc, certificate: "", teamID: teamID, organization: nil)
        }
        let leaf = SecCertificateCopySubjectSummary(certificates[0]) as String? ?? ""
        let root = certificates.count > 1 ? SecCertificateCopySubjectSummary(certificates[certificates.count - 1]) as String? : nil
        // Platform binaries carry a platform identifier and no team.
        let isPlatform = info["platform-identifier"] != nil && teamID.isEmpty
        let kind = isPlatform ? .apple : classify(leafCommonName: leaf, rootCommonName: root)
        return AppSigningInfo(
            kind: kind,
            certificate: leaf,
            teamID: teamID,
            organization: kind == .apple ? "Apple Inc." : organization(fromCommonName: leaf)
        )
    }

    /// Maps a certificate chain to a signing kind.
    static func classify(leafCommonName leaf: String, rootCommonName root: String?) -> AppSigningKind {
        let anchoredAtApple = root.map { $0.hasPrefix("Apple Root CA") } ?? false
        if !anchoredAtApple { return .selfSigned }
        if leaf.hasPrefix("Developer ID Application") { return .developerID }
        if leaf.hasPrefix("Apple Mac OS Application Signing") || leaf.hasPrefix("Apple iPhone OS Application Signing")
            || leaf.hasPrefix("TestFlight Beta Distribution")
        {
            return .appStore
        }
        if leaf.hasSuffix("Software Signing") || leaf.hasPrefix("Apple Code Signing") || leaf.hasPrefix("Apple OS X Software") {
            return .apple
        }
        return .development
    }

    /// `"Developer ID Application: Google LLC (EQHXZ8M8AV)"` → `"Google LLC"`.
    static func organization(fromCommonName name: String) -> String? {
        guard let colon = name.firstIndex(of: ":") else { return name.isEmpty ? nil : name }
        var value = name[name.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        if value.hasSuffix(")"), let open = value.lastIndex(of: "(") {
            value = value[..<open].trimmingCharacters(in: .whitespaces)
        }
        return value.isEmpty ? nil : value
    }

    /// `"Copyright © 2015-2024 Foo Inc. All rights reserved."` → `"Foo Inc."`.
    static func publisher(fromCopyright text: String) -> String? {
        var value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        for pattern in [
            #"(?i)all rights reserved\.?"#, #"(?i)copyright"#, #"©"#, #"(?i)\(c\)"#,
            #"\b(19|20)\d{2}(\s*[-–—,]\s*((19|20)\d{2}|present))*\b"#, #"(?i)\bby\b"#,
        ] {
            value = value.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        }
        value = value.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: " ,.;-–—"))
        return value.isEmpty || value.count > 80 ? nil : value
    }

    // MARK: Source and architecture

    static func installSource(
        for url: URL,
        resolved: URL,
        signing: AppSigningInfo,
        isSystemLocation: Bool,
        caskApps: Set<String>,
        caskToken: String? = nil,
        pkgReceiptIDs: [String] = []
    ) -> AppInstallSource {
        let fm = FileManager.default
        if fm.fileExists(atPath: resolved.appendingPathComponent("Contents/_MASReceipt/receipt").path) {
            return .appStore
        }
        if isSystemLocation || signing.kind == .apple { return .apple }
        if caskToken != nil || resolved.path.contains("/Caskroom/") || caskApps.contains(url.lastPathComponent) {
            return .homebrew
        }
        if !pkgReceiptIDs.isEmpty { return .pkg }
        return .manual
    }

    /// App bundle names that Homebrew casks installed, read from cask metadata.
    static func homebrewCaskApps(caskrooms: [URL] = HomebrewCaskInfo.defaultCaskrooms) -> Set<String> {
        HomebrewCaskInfo(caskrooms: caskrooms).appNames
    }

    static let cpuTypeARM64: UInt32 = 0x0100_000C
    static let cpuTypeX86_64: UInt32 = 0x0100_0007

    /// Reads the Mach-O (thin or fat) header of an executable.
    static func architecture(ofExecutable url: URL) -> AppArchitecture {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return .unknown }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 4096), data.count >= 8 else { return .unknown }
        return architecture(ofHeader: data)
    }

    static func architecture(ofHeader data: Data) -> AppArchitecture {
        let bytes = [UInt8](data)
        func be32(_ offset: Int) -> UInt32? {
            guard offset + 4 <= bytes.count else { return nil }
            return bytes[offset..<offset + 4].reduce(0) { $0 << 8 | UInt32($1) }
        }
        func le32(_ offset: Int) -> UInt32? { be32(offset)?.byteSwapped }
        var cpus = Set<UInt32>()
        guard let magic = be32(0) else { return .unknown }
        if magic == 0xCAFE_BABE || magic == 0xCAFE_BABF, let count = be32(4), count > 0, count <= 32 {
            let stride = magic == 0xCAFE_BABF ? 32 : 20
            for index in 0..<Int(count) {
                if let cpu = be32(8 + index * stride) { cpus.insert(cpu) }
            }
        } else if let little = le32(0), little == 0xFEED_FACF || little == 0xFEED_FACE, let cpu = le32(4) {
            cpus.insert(cpu)
        } else {
            return .unknown
        }
        switch (cpus.contains(cpuTypeARM64), cpus.contains(cpuTypeX86_64)) {
        case (true, true): return .universal
        case (true, false): return .appleSilicon
        case (false, true): return .intel
        default: return .unknown
        }
    }
}
