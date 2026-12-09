import Darwin
import Foundation

struct APFSLocalSnapshot: Identifiable, Equatable, Sendable {
  var id: String { name }
  let name: String
  let date: Date
}

enum APFSSnapshotService {
  enum Failure: Error { case timedOut, commandFailed(Int32), invalidOutput }

  static func parse(_ output: String, timeZone: TimeZone = .current) -> [APFSLocalSnapshot] {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = timeZone
    formatter.dateFormat = "yyyy-MM-dd-HHmmss"
    formatter.isLenient = false
    let prefix = "com.apple.TimeMachine."
    var seen = Set<String>()
    return output.split(whereSeparator: \.isNewline).compactMap { line in
      let name = line.trimmingCharacters(in: .whitespaces)
      guard name.hasPrefix(prefix), seen.insert(name).inserted else { return nil }
      let suffix = name.dropFirst(prefix.count)
      let stamp = String(suffix.hasSuffix(".local") ? suffix.dropLast(6) : suffix)
      guard stamp.count == 17, let date = formatter.date(from: stamp),
        formatter.string(from: date) == stamp
      else { return nil }
      return APFSLocalSnapshot(name: name, date: date)
    }.sorted { $0.date > $1.date }
  }

  /// Run the fixed, unprivileged query off the main actor. Drain stdout while the child runs.
  static func list(timeout: TimeInterval = 5) async throws -> [APFSLocalSnapshot] {
    try await Task.detached(priority: .utility) {
      let process = Process()
      let pipe = Pipe()
      process.executableURL = URL(fileURLWithPath: "/usr/bin/tmutil")
      process.arguments = ["listlocalsnapshots", "/"]
      process.standardOutput = pipe
      process.standardError = FileHandle.nullDevice
      try process.run()
      let reader = Task.detached { try pipe.fileHandleForReading.readToEnd() ?? Data() }
      let clock = ContinuousClock()
      let deadline = clock.now.advanced(by: .seconds(timeout))
      while process.isRunning {
        if clock.now >= deadline {
          process.terminate()
          try await Task.sleep(for: .milliseconds(200))
          if process.isRunning { kill(process.processIdentifier, SIGKILL) }
          throw Failure.timedOut
        }
        try await Task.sleep(for: .milliseconds(25))
      }
      let data = try await reader.value
      guard process.terminationStatus == 0 else {
        throw Failure.commandFailed(process.terminationStatus)
      }
      guard let text = String(data: data, encoding: .utf8) else { throw Failure.invalidOutput }
      return parse(text)
    }.value
  }
}
