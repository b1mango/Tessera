import CTesseraCore
import Darwin
import Foundation

struct CoreDedupProgress: Equatable, Sendable {
  typealias State = CoreScanProgress.State
  enum Stage: UInt8, Sendable { case filtering, grouping, cloneCheck, sampling, hashing, done }
  let state: State
  let stage: Stage
  let candidatesTotal, candidatesProcessed, groupsFound, reclaimableBytes: UInt64
  let bytesTotal, bytesProcessed: UInt64
  let ignoredCloneCount, ignoredCloneBytes, ignoredHardlinkCount: UInt64

  static let initialRunning: CoreDedupProgress = {
    var raw = TsDedupProgress()
    raw.state = State.running.rawValue
    raw.stage = Stage.filtering.rawValue
    return CoreDedupProgress(raw)
  }()

  init(_ raw: TsDedupProgress) {
    state = State(rawValue: raw.state) ?? .failed
    stage = Stage(rawValue: raw.stage) ?? .done
    candidatesTotal = raw.candidates_total
    candidatesProcessed = raw.candidates_processed
    bytesTotal = raw.bytes_total
    bytesProcessed = raw.bytes_processed
    groupsFound = raw.groups_found
    reclaimableBytes = raw.reclaimable_bytes
    ignoredCloneCount = raw.ignored_clone_count
    ignoredCloneBytes = raw.ignored_clone_bytes
    ignoredHardlinkCount = raw.ignored_hardlink_count
  }
}

struct CoreDedupEntry: Sendable {
  var sharedBlocks = false
  var reclaimableBytes: UInt64 { sharedBlocks ? 0 : allocSize }
  let path: String
  let nodeID: UInt32
  let device, inode, logicalSize, allocSize: UInt64
  let mtimeSeconds: Int64
  let mtimeNanoseconds: UInt32
}

struct CoreDedupGroup: Sendable {
  let digest: Data
  let entries: [CoreDedupEntry]
  let recommendedKeepIndex: Int
  let reclaimableBytes: UInt64
}

struct CoreDedupReport: Sendable {
  let summary: CoreDedupProgress
  let groups: [CoreDedupGroup]

  fileprivate init?(copying handle: OpaquePointer) {
    var progress = TsDedupProgress()
    guard ts_dedup_report_summary(handle, &progress) else { return nil }
    summary = CoreDedupProgress(progress)
    var groups: [CoreDedupGroup] = []
    for i in 0..<ts_dedup_report_group_count(handle) {
      guard !Task.isCancelled else { return nil }
      var raw = TsDedupGroup()
      guard ts_dedup_report_group(handle, i, &raw), raw.entry_count >= 2,
        (0..<raw.entry_count).contains(raw.recommended_keep_index)
      else { return nil }
      var entries: [CoreDedupEntry] = []
      for j in 0..<raw.entry_count {
        guard !Task.isCancelled else { return nil }
        var e = TsDedupEntry()
        guard ts_dedup_report_entry(handle, i, j, &e), let path = e.path.string else { return nil }
        entries.append(
          .init(
            sharedBlocks: e.shared_blocks, path: path, nodeID: e.node_id, device: e.dev, inode: e.ino,
            logicalSize: e.logical_size, allocSize: e.alloc_size, mtimeSeconds: e.mtime_sec,
            mtimeNanoseconds: e.mtime_nsec))
      }
      groups.append(
        .init(
          digest: withUnsafeBytes(of: raw.digest) { Data($0) }, entries: entries,
          recommendedKeepIndex: raw.recommended_keep_index, reclaimableBytes: raw.reclaimable_bytes)
      )
    }
    self.groups = groups
  }

  func validated(context: TrashService.ValidationContext) -> DedupAuditReport {
    var validated: [DedupAuditReport.Group] = []
    for group in groups {
      guard !Task.isCancelled else { break }
      var entries: [DedupAuditReport.Entry] = []
      var keepIndex = 0  // Core orders entries by Smart Keep, including its remaining alternatives.
      for (i, e) in group.entries.enumerated() {
        guard !Task.isCancelled else { return DedupAuditReport(groups: []) }
        guard let id = TrashService.validate(e.path, context: context),
          UInt64(UInt32(bitPattern: id.device)) == e.device, id.inode == e.inode,
          let st = LibraryScanPaths.metadata(e.path), st.st_mode & S_IFMT == S_IFREG,
          st.st_dev == id.device, st.st_ino == id.inode, st.st_size == e.logicalSize,
          st.st_mtimespec.tv_sec == e.mtimeSeconds, st.st_mtimespec.tv_nsec == e.mtimeNanoseconds
        else { continue }
        if i == group.recommendedKeepIndex { keepIndex = entries.count }
        entries.append(.init(file: e, identity: id))
      }
      guard entries.count >= 2 else { continue }
      let bytes = entries.enumerated().filter { $0.offset != keepIndex }.reduce(UInt64(0)) {
        let (total, overflow) = $0.addingReportingOverflow($1.element.file.reclaimableBytes)
        return overflow ? .max : total
      }
      validated.append(.init(
        digest: group.digest, entries: entries, recommendedKeepIndex: keepIndex,
        reclaimableBytes: bytes))
    }
    return DedupAuditReport(groups: validated)
  }
}

struct DedupAuditReport: Sendable {
  struct Entry: Sendable {
    let file: CoreDedupEntry
    let identity: FileIdentity
  }
  struct Group: Sendable {
    let digest: Data
    let entries: [Entry]
    let recommendedKeepIndex: Int
    let reclaimableBytes: UInt64
  }
  let groups: [Group]
}

/// The Rust worker owns its tree snapshot and synchronizes cancellation and polling.
final class CoreDedupSession: @unchecked Sendable {
  private let handle: OpaquePointer

  init?(
    tree: CoreTree, minFileBytes: UInt64 = 1 << 20, maxGroups: Int = 500,
    excludedPaths: [String] = []
  ) {
    guard !tree.isSynthetic, maxGroups >= 0,
      excludedPaths.allSatisfy({ $0.hasPrefix("/") && !$0.utf8.contains(0) })
    else { return nil }
    let strings = excludedPaths.map { strdup($0) }
    defer { for p in strings { free(p) } }
    guard strings.allSatisfy({ $0 != nil }) else { return nil }
    let pointers: [UnsafePointer<CChar>?] = strings.map { $0.map { UnsafePointer($0) } }
    let session = pointers.withUnsafeBufferPointer { buffer in
      var options = TsDedupOptions(
        min_file_bytes: minFileBytes, max_groups: maxGroups,
        excluded_paths: buffer.baseAddress, excluded_count: buffer.count)
      return tree.withHandle { ts_dedup_start($0, &options) }
    }
    guard let session else { return nil }
    handle = session
  }

  deinit { ts_dedup_free(handle) }

  nonisolated static func verifyDigest(path: String, identity: FileIdentity, logicalSize: UInt64,
    mtimeSeconds: Int64, mtimeNanoseconds: UInt32, digest: Data) -> Bool {
    guard digest.count == 32, !path.utf8.contains(0) else { return false }
    return digest.withUnsafeBytes { bytes in
      ts_dedup_verify_digest(path, UInt64(UInt32(bitPattern: identity.device)), identity.inode,
        logicalSize, mtimeSeconds, mtimeNanoseconds, bytes.bindMemory(to: UInt8.self).baseAddress)
    }
  }

  func cancel() { withExtendedLifetime(self) { ts_dedup_cancel(handle) } }

  var errorMessage: String? {
    withExtendedLifetime(self) {
      let size = ts_dedup_error(handle, nil, 0)
      guard size > 0 else { return nil }
      var bytes = [UInt8](repeating: 0, count: size)
      guard ts_dedup_error(handle, &bytes, size) == size else { return nil }
      return String(decoding: bytes, as: UTF8.self)
    }
  }

  func poll(includeReport: Bool = true) -> (progress: CoreDedupProgress, report: CoreDedupReport?)?
  {
    var progress = TsDedupProgress()
    var report: OpaquePointer?
    let ok = withExtendedLifetime(self) {
      includeReport
        ? ts_dedup_poll(handle, &progress, &report) : ts_dedup_poll(handle, &progress, nil)
    }
    defer { ts_dedup_report_free(report) }
    guard ok else { return nil }
    if let report {
      guard let copied = CoreDedupReport(copying: report) else { return nil }
      return (CoreDedupProgress(progress), copied)
    }
    return (CoreDedupProgress(progress), nil)
  }

  func waitUntilFinished(timeout: Duration = .seconds(60)) async -> (
    progress: CoreDedupProgress, report: CoreDedupReport?
  )? {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while clock.now < deadline {
      if Task.isCancelled {
        cancel()
        return nil
      }
      guard let result = poll() else { return nil }
      if result.progress.state != .running { return result }
      do { try await Task.sleep(for: .milliseconds(20)) } catch {
        cancel()
        return nil
      }
    }
    return nil
  }
}
