import AppKit
import Foundation
@preconcurrency import QuickLookUI

/// Single-item Quick Look preview controller cooperating with AppKit's
/// `QLPreviewPanelController` responder chain. Only mutates the shared panel's
/// `dataSource`/`delegate` while an owning view (`TreemapNSView` or
/// `AppsNSTableView`) holds panel control via `beginPreviewPanelControl` /
/// `endPreviewPanelControl`.
@MainActor
final class QuickLookService: NSObject, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    static let shared = QuickLookService()

    private var previewURL: URL?
    private weak var activePanel: QLPreviewPanel?

    private override init() {
        super.init()
    }

    /// Called by responder-chain views in `beginPreviewPanelControl(_:)`.
    func beginControl(of panel: QLPreviewPanel) {
        activePanel = panel
        panel.dataSource = self
        panel.delegate = self
        panel.reloadData()
    }

    /// Called by responder-chain views in `endPreviewPanelControl(_:)`.
    func endControl(of panel: QLPreviewPanel) {
        if activePanel === panel {
            if panel.dataSource === self { panel.dataSource = nil }
            if panel.delegate === self { panel.delegate = nil }
            activePanel = nil
        }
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

    /// If this controller owns a visible panel, follows selection/navigation changes.
    func updateIfVisible(path: String?) {
        guard let panel = activePanel, panel.isVisible else { return }
        guard let path, !path.isEmpty, FileManager.default.fileExists(atPath: path) else {
            previewURL = nil
            panel.reloadData()
            return
        }
        let url = URL(fileURLWithPath: path)
        if previewURL?.standardizedFileURL != url.standardizedFileURL {
            previewURL = url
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
        if activePanel === panel {
            panel.reloadData()
        }
        panel.makeKeyAndOrderFront(nil)
        // Ask AppKit to negotiate control with the current key window responder chain.
        panel.updateController()
        if activePanel === panel {
            panel.reloadData()
        }
    }

    // MARK: QLPreviewPanelDataSource

    nonisolated func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        MainActor.assumeIsolated { previewURL == nil ? 0 : 1 }
    }

    nonisolated func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        MainActor.assumeIsolated { previewURL as NSURL? }
    }
}
