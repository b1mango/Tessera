import AppKit
import CTesseraCore
import Darwin
import Foundation

struct DirectoryStamp: Sendable, Equatable {
  let seconds, nanoseconds: Int

  static func capture(_ path: String, identity: FileIdentity) -> Self? {
    guard identity.isDirectory, let st = LibraryScanPaths.metadata(path),
      st.st_mode & S_IFMT == S_IFDIR, st.st_dev == identity.device, st.st_ino == identity.inode
    else { return nil }
    return Self(seconds: st.st_mtimespec.tv_sec, nanoseconds: st.st_mtimespec.tv_nsec)
  }

  func matches(_ path: String, identity: FileIdentity) -> Bool {
    FileIdentity.capture(atPath: path) == identity && Self.capture(path, identity: identity) == self
  }
}

struct CleanAuditItem: Sendable, Identifiable {
  var id: String { path }
  let path: String
  let bytes: UInt64
  let tier: CoreCleanTier
  let ruleID, ruleName, reason, consequence, regenerateHow: String
  let anchorEvidence: String?
  var minDormantDays: UInt32 = 0
  let dormantDays: UInt32?
  let runningAppName, installedMatchName: String?
  var isRunningApp: Bool { runningAppName != nil }
  var defaultSelected: Bool { tier == .rebuildable && !isRunningApp }
  var directoryStamp: DirectoryStamp? = nil
  let fileIdentity: FileIdentity
  var trashTarget: TrashTarget {
    .init(
      url: URL(fileURLWithPath: path), name: (path as NSString).lastPathComponent, bytes: bytes,
      expectedIdentity: fileIdentity)
  }
}
struct CleanReport: Sendable {
  let l1, l2: [CleanAuditItem]
  let summary: CoreCleanSummary
  let trash: TrashSummary?
}
struct RunningCacheOwner: Sendable {
  let bundleID, name, executable: String?
  @MainActor static func snapshot() -> [Self] {
    NSWorkspace.shared.runningApplications.map {
      .init(
        bundleID: $0.bundleIdentifier, name: $0.localizedName,
        executable: $0.executableURL?.lastPathComponent)
    }
  }
  func matches(_ path: String) -> Bool {
    guard path.range(of: "/Library/Caches/", options: .caseInsensitive) != nil else { return false }
    let parts = URL(fileURLWithPath: path).pathComponents.map { $0.lowercased() }
    guard
      let i = parts.indices.last(where: {
        $0 > 0 && parts[$0 - 1] == "library" && parts[$0] == "caches"
      })
    else { return false }
    let tokens = parts.dropFirst(i + 1)
    let aliases = [bundleID, name, executable].compactMap { $0?.lowercased() }.filter {
      !$0.isEmpty
    }
    if aliases.contains(where: { alias in
      tokens.contains { $0 == alias || $0.hasPrefix(alias + ".") }
    }) {
      return true
    }
    // Chromium vendors use product paths separately from the reverse-DNS application ID.
    let browsers = [
      "com.google.chrome": "google/chrome", "com.microsoft.edgemac": "microsoft edge",
      "company.thebrowser.browser": "company.thebrowser.browser",
      "com.brave.browser": "bravesoftware/brave-browser",
    ]
    guard let prefix = browsers[bundleID?.lowercased() ?? ""] else { return false }
    return (tokens.joined(separator: "/") + "/").hasPrefix(prefix + "/")
  }
}

struct TrashSummary: Sendable, Equatable {
  var itemCount = 0
  var allocatedBytes: UInt64 = 0
  /// Count immediate Trash entries. Count their physical allocation once per inode.
  static func read(home: String, hasFullDiskAccess: Bool) -> Self? {
    guard hasFullDiskAccess else { return nil }
    let path = home + "/.Trash"
    guard let root = LibraryScanPaths.metadata(path), root.st_mode & S_IFMT == S_IFDIR,
      CoreTree.strictCanonicalPath(path) == path
    else { return nil }
    return path.withCString { pointer in
      var argv: [UnsafeMutablePointer<CChar>?] = [UnsafeMutablePointer(mutating: pointer), nil]
      guard let walk = fts_open(&argv, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) else {
        return nil
      }
      defer { fts_close(walk) }
      var result = Self()
      var links = Set<ino_t>()
      while true {
        errno = 0
        guard let entry = fts_read(walk) else { return errno == 0 ? result : nil }
        let e = entry.pointee
        let kind = Int32(e.fts_info)
        guard !Task.isCancelled, ![FTS_DNR, FTS_ERR, FTS_NS].contains(kind) else { return nil }
        guard e.fts_level > 0, kind != FTS_DP, let stat = e.fts_statp?.pointee else { continue }
        if e.fts_level == 1 { result.itemCount += 1 }
        guard stat.st_dev == root.st_dev, stat.st_flags & UInt32(SF_DATALESS) == 0 else {
          if kind == FTS_D { fts_set(walk, entry, FTS_SKIP) }
          continue
        }
        if kind != FTS_D && stat.st_nlink > 1 && !links.insert(stat.st_ino).inserted { continue }
        result.allocatedBytes += UInt64(max(0, stat.st_blocks)) * 512
      }
    }
  }
}

struct CleanAuditService: Sendable {
  let validation: TrashService.ValidationContext
  let running: [RunningCacheOwner]
  let home: String
  @MainActor init(trashService: TrashService, runningApplications: [RunningCacheOwner]? = nil) {
    validation = trashService.validationContext
    running = runningApplications ?? RunningCacheOwner.snapshot()
    home = CoreTree.canonicalPath(trashService.home)
  }

  private struct Candidate {
    let path: String
    let expected: FileIdentity?
    let makeItem: (FileIdentity) -> CleanAuditItem
  }

  // Fixed-size worker set. Children own their results and inherit cancellation.
  private func validatedPaths(_ paths: [String]) async -> [String: FileIdentity] {
    let workers = min(4, paths.count)
    return await withTaskGroup(of: [String: FileIdentity].self) { group in
      for worker in 0..<workers {
        group.addTask {
          var valid: [String: FileIdentity] = [:]
          for i in stride(from: worker, to: paths.count, by: workers) {
            guard !Task.isCancelled else { break }
            valid[paths[i]] = TrashService.validate(paths[i], context: validation)
          }
          return valid
        }
      }
      var identities: [String: FileIdentity] = [:]
      for await part in group { identities.merge(part) { first, _ in first } }
      return identities
    }
  }

  func report(
    tree: CoreTree, exclusions: CleanExclusionStore.Snapshot, installed: [AppRecord],
    orphans: [OrphanItem] = [], hasFullDiskAccess: Bool, now: Date = Date()
  ) async -> CleanReport? {
    let prefs = exclusions.preferences
    let clock = UInt32(clamping: Int64(now.timeIntervalSince1970))
    guard !Task.isCancelled else { return nil }
    guard
      let plan = tree.computeCleanPlan(
        nowUnix: clock, dormantDaysOverride: prefs.buildDormantDays,
        largeFileMinBytes: UInt64(prefs.largeFileMinMB) * 1_000_000,
        excludedPaths: exclusions.excludedPaths)
    else { return nil }
    guard !Task.isCancelled else { return nil }
    let paths = LibraryScanPaths(home: home, hasFullDiskAccess: hasFullDiskAccess)
    let zh = L10n.isChinese
    async let trash = TrashSummary.read(home: home, hasFullDiskAccess: hasFullDiskAccess)
    var candidates: [Candidate] = []
    func add(
      _ path: String, bytes: UInt64, tier: CoreCleanTier, id: String, name: String, reason: String,
      consequence: String, regenerate: String, anchor: String? = nil, days: UInt32? = nil,
      minDays: UInt32 = 0, owner: String? = nil, match: String? = nil, expected: FileIdentity? = nil
    ) {
      guard bytes > 0, !exclusions.intersects(path), paths.canInspect(path, recursively: true)
      else { return }
      candidates.append(Candidate(path: path, expected: expected) { identity in
        .init(
          path: path, bytes: bytes, tier: tier, ruleID: id, ruleName: name, reason: reason,
          consequence: consequence, regenerateHow: regenerate, anchorEvidence: anchor,
          minDormantDays: minDays, dormantDays: days, runningAppName: owner, installedMatchName: match,
          directoryStamp: DirectoryStamp.capture(path, identity: identity), fileIdentity: identity)
      })
    }
    func owner(_ path: String) -> String? {
      guard let app = running.first(where: { $0.matches(path) }) else { return nil }
      return app.name ?? app.executable ?? app.bundleID
    }
    for item in plan.items {
      guard !Task.isCancelled else { return nil }
      guard let path = tree.nodePath(item.nodeID) else { continue }
      let r = plan.rules[item.ruleIndex]
      add(
        path, bytes: item.allocSize, tier: r.tier, id: r.id, name: zh ? r.nameZh : r.nameEn,
        reason: zh ? r.reasonZh : r.reasonEn, consequence: zh ? r.consequenceZh : r.consequenceEn,
        regenerate: zh ? r.regenerateHowZh : r.regenerateHowEn, anchor: item.anchorEvidence,
        days: item.dormantDays, minDays: item.minDormantDays, owner: r.tier == .rebuildable ? owner(path) : nil)
    }
    for o in orphans
    where o.canTrash && o.fileIdentity != nil && ts_clean_supplemental_path_allowed(o.path) {
      add(
        o.path, bytes: o.sizeBytes, tier: .rebuildable, id: "app-leftover",
        name: zh ? "卸载残留" : "App leftovers", reason: o.reasonText,
        consequence: zh ? "移除已卸载应用的临时数据。" : "Removes transient data for an uninstalled app.",
        regenerate: zh ? "重装应用时生成。" : "Reinstall the app to regenerate transient files.",
        owner: owner(o.path), expected: o.fileIdentity)
    }
    let downloads = home + "/Downloads"
    if hasFullDiskAccess && !Task.isCancelled {
      for path in paths.children(of: downloads, under: home) {
        guard !Task.isCancelled else { return nil }
        let url = URL(fileURLWithPath: path)
        let ext = url.pathExtension.lowercased()
        guard ["dmg", "pkg", "mpkg"].contains(ext), !exclusions.intersects(path),
          let meta = LibraryScanPaths.metadata(path), meta.st_flags & UInt32(SF_DATALESS) == 0,
          meta.st_mode & S_IFMT == S_IFREG || ext != "dmg"
        else { continue }
        let latestMtimeSec: Int64
        if (meta.st_mode & S_IFMT) == S_IFDIR {
          guard let subtreeMax = Self.latestDirectoryMtimeSeconds(at: path, rootDevice: meta.st_dev)
          else { continue }
          latestMtimeSec = subtreeMax
        } else {
          latestMtimeSec = Int64(meta.st_mtimespec.tv_sec)
        }
        let age = max(0, Int64(clock) - latestMtimeSec) / 86400
        guard age >= prefs.downloadInstallerMinDays else { continue }
        let stem = url.deletingPathExtension().lastPathComponent.lowercased()
        let match = installed.first { app in
          let name = app.name.lowercased()
          return !name.isEmpty
            && (stem == name || stem.hasPrefix(name + "-") || stem.hasPrefix(name + " ")
              || stem.hasPrefix(name + "_"))
        }?.name
        add(
          path, bytes: paths.allocatedSize(of: path), tier: .confirm, id: "download-installer",
          name: zh ? "旧安装包" : "Stale installer",
          reason: zh ? "下载目录顶层的陈旧安装包。" : "An older installer at the top of Downloads.",
          consequence: zh ? "将失去此安装包的本地副本。" : "Removes the local installer copy.",
          regenerate: zh ? "从发行方重新下载。" : "Download it again from the publisher.",
          days: UInt32(clamping: age), minDays: UInt32(clamping: prefs.downloadInstallerMinDays), match: match)
      }
    }
    for f in plan.largeFiles {
      guard let path = tree.nodePath(f.nodeID) else { continue }
      add(
        path, bytes: f.allocSize, tier: .confirm, id: "large-file", name: zh ? "大文件" : "Large file",
        reason: zh ? "实际占用达到大小阈值。" : "Allocated size meets the threshold.",
        consequence: zh ? "文件可能是唯一副本。" : "The file may be the only copy.",
        regenerate: zh ? "请先核实备份。" : "Verify a backup first.",
        days: (clock - min(clock, f.mtime)) / 86400)
    }
    guard !Task.isCancelled else { return nil }
    let identities = await validatedPaths(Array(Set(candidates.map(\.path))))
    var items: [CleanAuditItem] = []
    var seen = Set<String>()
    var ancestors = Set<String>()
    // Replay original priority, accepting overlap only after the row's evidence matches.
    for candidate in candidates {
      guard !Task.isCancelled else { return nil }
      let key = candidate.path.lowercased()
      guard let identity = identities[candidate.path],
        candidate.expected == nil || candidate.expected == identity, !ancestors.contains(key)
      else { continue }
      var cursor = key
      var parents: [String] = []
      while cursor != "/", !cursor.isEmpty, !seen.contains(cursor) {
        cursor = (cursor as NSString).deletingLastPathComponent
        parents.append(cursor)
      }
      guard !seen.contains(cursor) else { continue }
      seen.insert(key)
      ancestors.formUnion(parents)
      items.append(candidate.makeItem(identity))
    }
    let summary = await trash
    guard !Task.isCancelled else { return nil }
    return .init(
      l1: items.filter { $0.tier == .rebuildable }, l2: items.filter { $0.tier == .confirm },
      summary: plan.summary,
      trash: summary)
  }

  /// Computes the latest modification time across a bundle directory (e.g. a `.pkg`
  /// directory in Downloads) so scan eligibility matches execution-time dormancy checks.
  private static func latestDirectoryMtimeSeconds(at path: String, rootDevice: dev_t) -> Int64? {
    path.withCString { pointer in
      var argv: [UnsafeMutablePointer<CChar>?] = [UnsafeMutablePointer(mutating: pointer), nil]
      guard let walk = fts_open(&argv, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) else {
        return nil
      }
      defer { fts_close(walk) }
      var latest: Int64 = 0
      var entries = 0
      while true {
        errno = 0
        guard let entry = fts_read(walk) else { return errno == 0 ? latest : nil }
        let e = entry.pointee
        let kind = Int32(e.fts_info)
        guard !Task.isCancelled, ![FTS_DNR, FTS_ERR, FTS_NS].contains(kind) else { return nil }
        guard kind != FTS_DP, let st = e.fts_statp?.pointee else { continue }
        guard st.st_dev == rootDevice, (st.st_flags & UInt32(SF_DATALESS)) == 0,
          Int(e.fts_level) <= 128
        else { return nil }
        entries += 1
        guard entries <= 250_000 else { return nil }
        latest = max(latest, Int64(st.st_mtimespec.tv_sec))
      }
    }
  }

  /// Checks whether any currently running application owns the cache path.
  @MainActor
  static func runningOwnerName(forCachePath path: String, snapshot: [RunningCacheOwner]? = nil) -> String? {
    let list = snapshot ?? RunningCacheOwner.snapshot()
    guard let app = list.first(where: { $0.matches(path) }) else { return nil }
    return app.name ?? app.executable ?? app.bundleID ?? "App"
  }
}
