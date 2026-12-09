import Foundation

struct CleanPreferences: Codable, Equatable, Sendable {
  var buildDormantDays: UInt32 = 14
  var largeFileMinMB: UInt32 = 500
  var duplicateMinMB: UInt32 = 1
  var downloadInstallerMinDays: UInt32 = 7
}

actor CleanExclusionStore {
  struct Snapshot: Codable, Equatable, Sendable {
    var excludedPaths: [String] = []
    var preferences = CleanPreferences()

    func intersects(_ path: String) -> Bool {
      let spelling = LibraryScanPaths.standardized(path)
      return excludedPaths.contains {
        ProtectedLocations.isSameOrInside(spelling, $0)
          || ProtectedLocations.isSameOrInside($0, spelling)
      }
    }
  }
  struct CommittedSnapshot: Sendable {
    let snapshot: Snapshot
    let revision: UInt64
  }

  static let defaultURL = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/com.b1mango.tessera/exclusions.json")
  let fileURL: URL
  private let defaults: Snapshot
  private var commitRevision: UInt64 = 0
  init(fileURL: URL = defaultURL, defaults: Snapshot = Snapshot()) {
    self.fileURL = fileURL
    self.defaults = defaults
  }
  func snapshot() throws -> Snapshot {
    do {
      return try normalized(JSONDecoder().decode(Snapshot.self, from: Data(contentsOf: fileURL)))
    } catch let error as NSError
      where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError
    { return try normalized(defaults) }
  }
  func loadCommitted() throws -> CommittedSnapshot {
    let loaded = try snapshot()
    commitRevision &+= 1
    return CommittedSnapshot(snapshot: loaded, revision: commitRevision)
  }
  private func normalized(_ snapshot: Snapshot) throws -> Snapshot {
    var paths: Set<String> = []
    for path in snapshot.excludedPaths {
      guard path.hasPrefix("/"), !path.utf8.contains(0) else {
        throw CocoaError(.fileReadInvalidFileName)
      }
      paths.insert(LibraryScanPaths.standardized(path))
      if let canonical = CoreTree.strictCanonicalPath(path) { paths.insert(canonical) }
    }
    return Snapshot(excludedPaths: paths.sorted(), preferences: snapshot.preferences)
  }
  func save(_ snapshot: Snapshot) throws {
    let data = try JSONEncoder().encode(normalized(snapshot))
    try FileManager.default.createDirectory(
      at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: fileURL, options: .atomic)
  }

  /// Atomically merges one or more paths into the persisted whitelist in a single
  /// serialized actor turn so concurrent or multi-select additions never overwrite each other.
  func addPaths(_ rawPaths: [String]) throws -> Snapshot {
    var current = try snapshot()
    for path in rawPaths {
      guard path.hasPrefix("/"), !path.utf8.contains(0) else {
        throw CocoaError(.fileReadInvalidFileName)
      }
      let standardized = LibraryScanPaths.standardized(path)
      if !current.excludedPaths.contains(where: { $0.caseInsensitiveCompare(standardized) == .orderedSame }) {
        current.excludedPaths.append(standardized)
      }
    }
    let next = try normalized(current)
    try save(next)
    return next
  }

  func removePath(_ rawPath: String) throws -> Snapshot {
    var current = try snapshot()
    let standardized = LibraryScanPaths.standardized(rawPath)
    let canonical = CoreTree.strictCanonicalPath(rawPath)
    current.excludedPaths.removeAll { existing in
      existing.caseInsensitiveCompare(standardized) == .orderedSame
        || (canonical != nil && existing.caseInsensitiveCompare(canonical!) == .orderedSame)
    }
    let next = try normalized(current)
    try save(next)
    return next
  }

  func updatePreferences(_ transform: @Sendable (inout CleanPreferences) -> Void) throws -> Snapshot {
    var current = try snapshot()
    transform(&current.preferences)
    let next = try normalized(current)
    try save(next)
    return next
  }

  func commitAddPaths(_ rawPaths: [String]) throws -> CommittedSnapshot {
    let saved = try addPaths(rawPaths)
    commitRevision &+= 1
    return CommittedSnapshot(snapshot: saved, revision: commitRevision)
  }

  func commitRemovePath(_ rawPath: String) throws -> CommittedSnapshot {
    let saved = try removePath(rawPath)
    commitRevision &+= 1
    return CommittedSnapshot(snapshot: saved, revision: commitRevision)
  }

  func commitUpdatePreferences(_ transform: @Sendable (inout CleanPreferences) -> Void) throws -> CommittedSnapshot {
    let saved = try updatePreferences(transform)
    commitRevision &+= 1
    return CommittedSnapshot(snapshot: saved, revision: commitRevision)
  }
}
