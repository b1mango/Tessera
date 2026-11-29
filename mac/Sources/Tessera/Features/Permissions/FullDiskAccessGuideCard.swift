import AppKit
import SwiftUI

/// One-time Full Disk Access guide, shared by «Permissions» and the «Space»
/// gate. macOS has no public way to pre-select Tessera's row in System
/// Settings, so the card does what is possible: a read-only probe so `tccd`
/// records the app, a direct link to the pane, and a draggable app icon that
/// can be dropped into the list when Tessera is not listed yet. Returning to
/// the window re-checks automatically (`didBecomeActiveNotification`).
struct FullDiskAccessGuideCard: View {
    enum Context {
        case permissions, space
    }

    let system: SystemStatusModel
    var context: Context = .permissions
    var onChooseFolder: (() -> Void)?
    var onShowDemo: (() -> Void)?

    var body: some View {
        GroupBox {
            if granted {
                grantedContent
            } else {
                guideContent
            }
        }
    }

    private var granted: Bool { system.hasFullDiskAccess == true }

    // MARK: Granted

    private var grantedContent: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: "checkmark.shield")
                .font(.system(size: 26))
                .foregroundStyle(Color.green)
            VStack(alignment: .leading, spacing: 6) {
                Text(L10n.string("fda.card.granted"))
                    .font(.system(size: 13, weight: .semibold))
                Text(L10n.string("fda.card.grantedBody"))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button(L10n.string("fda.recheck")) { system.refresh() }
                    .controlSize(.small)
                    .padding(.top, 2)
            }
            Spacer(minLength: 0)
        }
        .padding(6)
    }

    // MARK: Guide

    private var guideContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: "lock.shield")
                    .font(.system(size: 28))
                    .foregroundStyle(Color.orange)
                VStack(alignment: .leading, spacing: 6) {
                    Text(L10n.string(context == .space ? "fda.guide.space.title" : "fda.card.missing"))
                        .font(.system(size: 15, weight: .semibold))
                    Text(L10n.string(context == .space ? "fda.guide.space.body" : "fda.card.missingBody"))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }

            VStack(alignment: .leading, spacing: 6) {
                ForEach(1...3, id: \.self) { step in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("\(step)")
                            .font(.system(size: 11, weight: .semibold))
                            .monospacedDigit()
                            .frame(width: 18, height: 18)
                            .background(Color.accentColor.opacity(0.15), in: Circle())
                        Text(L10n.string("fda.guide.step\(step)"))
                            .font(.system(size: 12))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            HStack(spacing: 12) {
                AppDragChip()
                Button(L10n.string("fda.guide.reveal")) { SystemStatusService.revealApplicationInFinder() }
                    .buttonStyle(.link)
                    .font(.system(size: 12))
                Spacer(minLength: 0)
            }

            HStack(spacing: 8) {
                Button(L10n.string("fda.guide.open")) { SystemStatusService.openFullDiskAccessSettings() }
                    .buttonStyle(.borderedProminent)
                Button(L10n.string("fda.recheck")) { system.refresh() }
                if system.hasFullDiskAccess == nil {
                    ProgressView().controlSize(.small)
                }
            }
            .controlSize(.regular)

            if onChooseFolder != nil || onShowDemo != nil {
                Divider()
                HStack(spacing: 8) {
                    Text(L10n.string("fda.guide.alternatives"))
                        .font(.system(size: 12))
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

            Text(L10n.string("fda.guide.note"))
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(8)
    }
}

/// Tessera's icon and name; drag it into System Settings › Full Disk Access
/// to add the app when it is not listed yet.
struct AppDragChip: View {
    var body: some View {
        HStack(spacing: 8) {
            Image(nsImage: Self.icon)
                .resizable()
                .frame(width: 30, height: 30)
            VStack(alignment: .leading, spacing: 1) {
                Text(L10n.string("app.title"))
                    .font(.system(size: 12, weight: .semibold))
                Text(L10n.string("fda.guide.dragHint"))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }
            Image(systemName: "hand.draw")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color.primary.opacity(0.15), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
        )
        .contentShape(RoundedRectangle(cornerRadius: 8))
        .onDrag { NSItemProvider(object: SystemStatusService.applicationBundleURL as NSURL) }
        .help(L10n.string("fda.guide.dragHelp"))
        .accessibilityLabel(L10n.string("fda.guide.dragHelp"))
    }

    @MainActor private static var icon: NSImage {
        NSApp?.applicationIconImage ?? NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath)
    }
}
