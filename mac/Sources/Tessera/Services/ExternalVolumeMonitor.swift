import AppKit
import Foundation

enum ExternalVolumeMonitor {
  static func eligible(path: String, isInternal: Bool?, isLocal: Bool?, isHidden: Bool?) -> Bool {
    path != "/" && isInternal == false && isLocal == true && isHidden == false
  }
  static func mounted() -> [URL] {
    let keys: Set<URLResourceKey> = [
      .volumeIsInternalKey, .volumeIsLocalKey, .volumeIsBrowsableKey, .isHiddenKey,
    ]
    return
      (FileManager.default.mountedVolumeURLs(
        includingResourceValuesForKeys: Array(keys), options: .skipHiddenVolumes) ?? []).filter {
        url in
        guard let v = try? url.resourceValues(forKeys: keys), v.volumeIsBrowsable != false else {
          return false
        }
        return eligible(
          path: url.path, isInternal: v.volumeIsInternal, isLocal: v.volumeIsLocal,
          isHidden: v.isHidden)
      }.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
  }

  /// Retain this subscription for the lifetime of the consumer. Re-enumerate on either event.
  final class Subscription {
    private let center: NotificationCenter
    private let tokens: [NSObjectProtocol]
    @MainActor init(onChange: @escaping @Sendable () -> Void) {
      let center = NSWorkspace.shared.notificationCenter
      self.center = center
      tokens = [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification].map { name in
        center.addObserver(forName: name, object: nil, queue: .main) { _ in onChange() }
      }
    }
    deinit { for token in tokens { center.removeObserver(token) } }
  }
}
