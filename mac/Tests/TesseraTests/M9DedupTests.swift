import Darwin
import Foundation
import Testing

@testable import Tessera

@Suite("M9 duplicate audit")
struct M9DedupTests {
  private func snapshot(_ temp: TemporaryTree) async throws -> CoreTree {
    let scan = try #require(CoreScanSession(path: temp.canonicalPath, threads: 2))
    let result = try #require(await scan.waitUntilFinished())
    return try #require(result.tree)
  }

  private func audit(_ temp: TemporaryTree, excluding: [String] = []) async throws
    -> CoreDedupReport
  {
    let tree = try await snapshot(temp)
    let session = try #require(
      CoreDedupSession(tree: tree, minFileBytes: 1, excludedPaths: excluding))
    let result = try #require(await session.waitUntilFinished())
    #expect(result.progress.state == .complete)
    #expect(result.progress.stage == .done)
    #expect(session.errorMessage == nil)
    let report = try #require(result.report)
    #expect(result.progress == report.summary)
    return report
  }

  @Test func smartKeepAndFrozenIdentities() async throws {
    let temp = try TemporaryTree()
    let original = try temp.file("Documents/original.bin", bytes: 32000)
    let second = try temp.file("Documents/second.bin", bytes: 32000)
    let download = try temp.file("Downloads/original copy.bin", bytes: 32000)
    try temp.file("excluded/file", bytes: 32000)
    let different = try temp.file("different.bin", bytes: 32000)
    let handle = try FileHandle(forWritingTo: different)
    try handle.seek(toOffset: 16000)
    try handle.write(contentsOf: Data([0]))
    try handle.close()
    try FileManager.default.setAttributes(
      [.modificationDate: Date(timeIntervalSince1970: 12345)], ofItemAtPath: original.path)
    let report = try await audit(temp, excluding: [temp.canonicalPath + "/excluded"])
    #expect(report.summary.bytesTotal == 3 * 32000)
    #expect(report.summary.bytesProcessed == report.summary.bytesTotal)
    #expect(report.groups.count == 1)
    let group = try #require(report.groups.first)
    #expect(group.entries.count == 3)
    #expect(group.entries[group.recommendedKeepIndex].path.hasSuffix("/Documents/original.bin"))
    #expect(group.digest.count == 32)
    let context = await TrashService(home: temp.canonicalPath).validationContext
    let validated = try #require(report.validated(context: context).groups.first)
    #expect(validated.entries.count == 3)
    for e in validated.entries { #expect(e.identity == FileIdentity.capture(atPath: e.file.path)) }
    // A new file at the old winner's path must never inherit its review identity.
    try FileManager.default.moveItem(at: original, to: original.appendingPathExtension("moved"))
    try Data(repeating: 20, count: 32000).write(to: original)
    let remaining = try #require(report.validated(context: context).groups.first)
    #expect(remaining.entries.count == 2)
    #expect(
      remaining.entries[remaining.recommendedKeepIndex].file.path.hasSuffix(
        second.lastPathComponent))
    #expect(remaining.reclaimableBytes == remaining.entries[1].file.allocSize)
    try FileManager.default.removeItem(at: download)
    #expect(report.validated(context: context).groups.isEmpty)
  }

  @Test func hardlinksAndPhysicalClones() async throws {
    let temp = try TemporaryTree()
    let original = try temp.file("original", bytes: 100_000)
    let hardlink = temp.url.appendingPathComponent("original (1)")
    try #require(link(original.path, hardlink.path) == 0)
    let links = try await audit(temp)
    #expect(links.groups.isEmpty)
    #expect(links.summary.ignoredHardlinkCount == 1)
    let clone = temp.url.appendingPathComponent("original copy")
    // Probe support explicitly: cp -c can fall back to an ordinary copy on some volumes.
    let probe = temp.url.appendingPathComponent("probe")
    if clonefile(original.path, probe.path, 0) != 0 {
      let error = errno
      if error == ENOTSUP { return }
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(error))
    }
    try FileManager.default.removeItem(at: probe)
    let cp = Process()
    cp.executableURL = URL(fileURLWithPath: "/bin/cp")
    cp.arguments = ["-c", original.path, clone.path]
    try cp.run()
    cp.waitUntilExit()
    try #require(cp.terminationStatus == 0)
    let clones = try await audit(temp)
    #expect(clones.groups.isEmpty)
    #expect(clones.summary.ignoredCloneCount == 1)
    try temp.file("independent", bytes: 100_000)
    let combined = try await audit(temp)
    #expect(combined.groups.count == 1)
    #expect(combined.groups.first?.entries.count == 2)
    #expect(combined.summary.ignoredCloneCount == 1)
    #expect(combined.summary.ignoredHardlinkCount == 1)
  }

  @Test func cancellationDiscardsReport() async throws {
    let temp = try TemporaryTree()
    for i in 0..<32 { try temp.file("file-\(i)", bytes: 262144) }
    let tree = try await snapshot(temp)
    let session = try #require(CoreDedupSession(tree: tree, minFileBytes: 1))
    session.cancel()
    let result = try #require(await session.waitUntilFinished())
    #expect(result.progress.state == .cancelled)
    #expect(result.report == nil)
  }
}
