import AppKit
import SwiftUI

/// One-time Full Disk Access guide, shared by «Clean», «Space», and «Permissions».
/// Presents a clear 3-step numbered flow so non-technical users can grant access
/// in seconds; returning to the window re-checks automatically.
struct FullDiskAccessGuideCard: View {
    enum Context {
        case permissions, space, clean
    }

    let system: SystemStatusModel
    var context: Context = .permissions
    var onChooseFolder: (() -> Void)?
    var onShowDemo: (() -> Void)?
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if granted {
                grantedContent
            } else {
                guideContent
            }
        }
        .padding(18)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.08), lineWidth: 0.5)
        )
    }

    private var granted: Bool { system.hasFullDiskAccess == true }

    private var titleKey: String {
        switch context {
        case .permissions: "fda.card.missing"
        case .space: "fda.guide.space.title"
        case .clean: "fda.guide.clean.title"
        }
    }

    private var bodyKey: String {
        switch context {
        case .permissions: "fda.card.missingBody"
        case .space: "fda.guide.space.body"
        case .clean: "fda.guide.clean.body"
        }
    }

    // MARK: Granted

    private var grantedContent: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "checkmark.shield.fill")
                .font(.system(size: 24))
                .foregroundStyle(Color.green)
            VStack(alignment: .leading, spacing: 4) {
                Text(L10n.string("fda.card.granted"))
                    .font(.system(size: 13.5, weight: .semibold))
                Text(L10n.string("fda.card.grantedBody"))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button(L10n.string("fda.recheck")) { system.refresh() }
                .controlSize(.small)
        }
    }

    // MARK: 3-Step Numbered Guide

    private var guideContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 22))
                    .foregroundStyle(Color.orange)
                    .frame(width: 34, height: 34)
                    .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                VStack(alignment: .leading, spacing: 3) {
                    Text(L10n.string(titleKey))
                        .font(.system(size: 14, weight: .semibold))
                    Text(L10n.string(bodyKey))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }

            Divider()

            VStack(alignment: .leading, spacing: 14) {
                stepRow(number: 1, title: L10n.string("fda.guide.step1.title")) {
                    Button {
                        SystemStatusService.openFullDiskAccessSettings()
                    } label: {
                        Label(L10n.string("fda.guide.open"), systemImage: "gearshape")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                }

                stepRow(number: 2, title: L10n.string("fda.guide.step2.title")) {
                    HStack(spacing: 12) {
                        AppDragChip(selection: system.bundleDrag)
                        Button(L10n.string("fda.guide.reveal")) {
                            SystemStatusService.revealApplicationInFinder()
                        }
                        .buttonStyle(.link)
                        .font(.system(size: 11.5))
                    }
                }

                stepRow(number: 3, title: L10n.string("fda.guide.step3.title")) {
                    HStack(spacing: 8) {
                        Button(L10n.string("fda.recheck")) {
                            system.refresh()
                        }
                        .controlSize(.small)
                        if system.hasFullDiskAccess == nil {
                            ProgressView().controlSize(.small)
                        }
                    }
                }
            }

            if onChooseFolder != nil || onShowDemo != nil {
                Divider()
                HStack(spacing: 8) {
                    Text(L10n.string("fda.guide.alternatives"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                    if let onChooseFolder {
                        Button {
                            onChooseFolder()
                        } label: {
                            Label(L10n.string("fda.guide.chooseFolder"), systemImage: "folder")
                        }
                    }
                    if let onShowDemo {
                        Button {
                            onShowDemo()
                        } label: {
                            Label(L10n.string("fda.guide.demo"), systemImage: "square.grid.3x3")
                        }
                    }
                }
                .controlSize(.small)
            }
        }
    }

    private func stepRow<Content: View>(
        number: Int,
        title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text("\(number)")
                .font(.system(size: 11, weight: .bold))
                .monospacedDigit()
                .foregroundStyle(Color.accentColor)
                .frame(width: 20, height: 20)
                .background(Color.accentColor.opacity(0.13), in: Circle())
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 7) {
                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                content()
            }
        }
    }
}

/// Writing public.file-url delegates file access to the receiver. For a copy in a
/// protected location, obtain consent for that single app via the system picker first.
@MainActor
@Observable
final class BundleDragSelection {
    private let bundle: URL
    private(set) var dragURL: URL?

    init(bundle: URL) {
        self.bundle = bundle
        dragURL = ProtectedLocations.contains(bundle.path) ? nil : bundle
    }

    func select(_ selected: URL?) {
        guard let selected, selected.isFileURL, selected.path == bundle.path else { return }
        dragURL = selected
    }

    func chooseBundle() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.applicationBundle]
        panel.directoryURL = bundle.deletingLastPathComponent()
        panel.nameFieldStringValue = bundle.lastPathComponent
        panel.message = L10n.format("fda.guide.selectBundle", bundle.lastPathComponent)
        while panel.runModal() == .OK {
            select(panel.url)
            if dragURL != nil {
                // Put the drop target back in front after the picker closes.
                NSWorkspace.shared.open(SystemStatusService.fullDiskAccessSettingsURL)
                return
            }
            NSSound.beep()
        }
    }
}

/// Tessera's icon and name; drag it into System Settings › Full Disk Access
/// to add the app when it is not listed yet.
struct AppDragChip: View {
    let selection: BundleDragSelection

    var body: some View {
        if let url = selection.dragURL {
            label(ready: true)
                .overlay { BundleDragSource(url: url).accessibilityHidden(true) }
                .help(L10n.string("fda.guide.dragHelp"))
                .accessibilityLabel(L10n.string("fda.guide.dragHelp"))
        } else {
            Button { selection.chooseBundle() } label: { label(ready: false) }
                .buttonStyle(.plain)
        }
    }

    private func label(ready: Bool) -> some View {
        HStack(spacing: 8) {
            Image(nsImage: Self.icon)
                .resizable()
                .interpolation(.high)
                .frame(width: 28, height: 28)
            VStack(alignment: .leading, spacing: 1) {
                Text(L10n.string("app.title"))
                    .font(.system(size: 12, weight: .semibold))
                Text(L10n.string(ready ? "fda.guide.dragHint" : "fda.guide.chooseBundle"))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }
            Image(systemName: ready ? "hand.draw" : "folder")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.15), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
        )
        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    // Supply the original URL eagerly. SwiftUI's file drag can stage a second
    // application bundle under Library/Caches/com.apple.SwiftUI.Drag-*.
    static func pasteboardItem(for url: URL) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setString(url.absoluteString, forType: .fileURL)
        return item
    }

    @MainActor static var icon: NSImage {
        if let appIcon = NSApp?.applicationIconImage { return appIcon }
        if let url = Bundle.main.url(forResource: "AppIcon", withExtension: "png"),
            let img = NSImage(contentsOf: url)
        {
            return img
        }
        return NSImage(systemSymbolName: "app.fill", accessibilityDescription: nil) ?? NSImage()
    }
}

struct BundleDragSource: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> DragView { DragView() }
    func updateNSView(_ nsView: DragView, context: Context) { nsView.url = url }

    final class DragView: NSView, NSDraggingSource {
        var url: URL?
        private var scopedURL: URL?

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
            true
        }

        override func shouldDelayWindowOrdering(for event: NSEvent) -> Bool {
            true
        }

        override func mouseDown(with event: NSEvent) {
            // Keep System Settings pinned in the foreground while the user grabs
            // the drag chip from Tessera in the background.
            NSApp.preventWindowOrdering()
        }

        override func mouseDragged(with event: NSEvent) {
            guard let url else { return }
            if url.startAccessingSecurityScopedResource() { scopedURL = url }
            let item = NSDraggingItem(pasteboardWriter: AppDragChip.pasteboardItem(for: url))
            let point = convert(event.locationInWindow, from: nil)
            let frame = NSRect(x: point.x - 16, y: point.y - 16, width: 32, height: 32)
            item.setDraggingFrame(frame, contents: AppDragChip.icon)
            beginDraggingSession(with: [item], event: event, source: self)
        }

        func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
            scopedURL?.stopAccessingSecurityScopedResource()
            scopedURL = nil
        }

        func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
            .copy
        }
    }
}
