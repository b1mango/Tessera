import AppKit
import Foundation
@preconcurrency import QuickLookUI

/// Single-item Quick Look preview controller using macOS's native
/// `QLPreviewPanel`. Triggered by Spacebar in the apps table or treemap, or
/// from context menus, without intercepting typing in search fields.
@MainActor
final class QuickLookService: NSObject, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    static let shared = QuickLookService()

    private var previewURL: URL?

    private override init() {
        super.init()
    }

    /// Toggles Quick Look for `path`. Pressing Space again on the same item
    /// closes the panel, matching Finder.
    func toggle(path: String?) {
        guard let path, !path.isEmpty else {
            close()
            return
        }
        guard FileManager.default.fileExists(atPath: path) else { return }
        let url = URL(fileURLWithPath: path)
        if QLPreviewPanel.sharedPreviewPanelExists(),
            let panel = QLPreviewPanel.shared(),
            panel.isVisible,
            previewURL?.standardizedFileURL == url.standardizedFileURL
        {
            panel.orderOut(nil)
            return
        }
        show(url: url)
    }

    /// Opens or updates Quick Look for `path`.
    func preview(path: String) {
        guard FileManager.default.fileExists(atPath: path) else { return }
        show(url: URL(fileURLWithPath: path))
    }

    /// If the panel is already open, follows selection changes smoothly.
    func updateIfVisible(path: String?) {
        guard QLPreviewPanel.sharedPreviewPanelExists(),
            let panel = QLPreviewPanel.shared(),
            panel.isVisible
        else { return }
        guard let path, !path.isEmpty, FileManager.default.fileExists(atPath: path) else {
            previewURL = nil
            panel.reloadData()
            return
        }
        let url = URL(fileURLWithPath: path)
        if previewURL?.standardizedFileURL != url.standardizedFileURL {
            previewURL = url
            panel.dataSource = self
            panel.delegate = self
            panel.reloadData()
        }
    }

    func close() {
        guard QLPreviewPanel.sharedPreviewPanelExists(),
            let panel = QLPreviewPanel.shared(),
            panel.isVisible
        else { return }
        panel.orderOut(nil)
    }

    private func show(url: URL) {
        previewURL = url
        guard let panel = QLPreviewPanel.shared() else { return }
        panel.dataSource = self
        panel.delegate = self
        panel.reloadData()
        panel.makeKeyAndOrderFront(nil)
    }

    // MARK: QLPreviewPanelDataSource

    nonisolated func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        MainActor.assumeIsolated { previewURL == nil ? 0 : 1 }
    }

    nonisolated func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        MainActor.assumeIsolated { previewURL as NSURL? }
    }
}
