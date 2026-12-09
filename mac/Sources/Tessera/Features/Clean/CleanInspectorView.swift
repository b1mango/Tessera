import AppKit
import SwiftUI

/// Right-hand 300pt evidence inspector for «Clean».
/// Explains *what* an item is, *why* it is safe (or needs confirmation),
/// *what happens* after removal, and *how* to recover or rebuild it.
struct CleanInspectorView: View {
    let model: AppModel

    private var clean: CleanModel { model.clean }

    var body: some View {
        if let item = clean.selectedAuditItem {
            auditDetail(item)
        } else if let dup = clean.selectedDuplicateContext {
            duplicateDetail(group: dup.group, entry: dup.entry, index: dup.index)
        } else {
            ContentUnavailableView(
                L10n.string("clean.inspector.emptyTitle"),
                systemImage: "checkmark.shield",
                description: Text(L10n.string("clean.inspector.emptyBody"))
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func auditDetail(_ item: CleanAuditItem) -> some View {
        let name = (item.path as NSString).lastPathComponent
        return Form {
            Section {
                HStack(spacing: 10) {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: item.path))
                        .resizable()
                        .frame(width: 30, height: 30)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(name)
                            .font(.system(size: 13.5, weight: .semibold))
                            .lineLimit(2)
                        HStack(spacing: 6) {
                            tierBadge(item.tier)
                            Text(item.ruleName)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(.vertical, 2)

                row("clean.inspector.size", Format.bytes(item.bytes))
                if let days = item.dormantDays {
                    row("clean.inspector.dormant", L10n.format("clean.badge.dormantDays", Format.count(days)))
                }
                if let anchor = item.anchorEvidence {
                    row("clean.inspector.anchor", anchor)
                }
                if let installed = item.installedMatchName {
                    row("clean.inspector.installedMatch", installed)
                }
                if let running = item.runningAppName {
                    LabeledContent(L10n.string("clean.inspector.runningState")) {
                        Text(L10n.format("clean.badge.running", running))
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.orange)
                    }
                }
            }

            Section(L10n.string("clean.inspector.evidence")) {
                explanationBlock(title: L10n.string("clean.inspector.why"), body: item.reason)
                explanationBlock(title: L10n.string("clean.inspector.consequence"), body: item.consequence)
                explanationBlock(title: L10n.string("clean.inspector.howToRecover"), body: item.regenerateHow)
            }

            Section(L10n.string("space.detail.path")) {
                Text(item.path)
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                    .lineLimit(6)
                HStack(spacing: 6) {
                    Button(L10n.string("action.quickLook")) { clean.quickLook(path: item.path) }
                    Button(L10n.string("action.revealInFinder")) { FinderService.reveal(item.path) }
                    Button(L10n.string("action.copyPath")) { FinderService.copyPath(item.path) }
                }
                .controlSize(.small)
                HStack(spacing: 6) {
                    Button(L10n.string("clean.action.showInSpace")) { model.showInSpace(path: item.path) }
                    Button(L10n.string("clean.action.excludeForever")) { clean.addExclusion(path: item.path) }
                }
                .controlSize(.small)
            }
        }
        .formStyle(.grouped)
    }

    private func duplicateDetail(group: DedupAuditReport.Group, entry: DedupAuditReport.Entry, index: Int) -> some View {
        let path = entry.file.path
        let name = (path as NSString).lastPathComponent
        let isKeep = index == group.recommendedKeepIndex
        let digestHex = group.digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        return Form {
            Section {
                HStack(spacing: 10) {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: path))
                        .resizable()
                        .frame(width: 30, height: 30)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(name)
                            .font(.system(size: 13.5, weight: .semibold))
                            .lineLimit(2)
                        Text(L10n.string(isKeep ? "clean.dedup.keepOriginal" : "clean.dedup.copyBadge"))
                            .font(.system(size: 10.5, weight: .medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background((isKeep ? Color.green : Color.orange).opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
                            .foregroundStyle(isKeep ? Color.green : Color.orange)
                    }
                }
                .padding(.vertical, 2)

                row("clean.inspector.size", Format.bytes(entry.file.allocSize))
                row("clean.dedup.inspector.copies", Format.count(group.entries.count))
                row("clean.dedup.inspector.groupReclaim", Format.bytes(group.reclaimableBytes))
                row("space.detail.modified", Format.dateTime(Date(timeIntervalSince1970: TimeInterval(entry.file.mtimeSeconds))))
                row("clean.dedup.inspector.hash", digestHex + "…")
            }

            Section(L10n.string("clean.inspector.evidence")) {
                Text(L10n.string("clean.dedup.inspector.explain"))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section(L10n.string("space.detail.path")) {
                Text(path)
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                    .lineLimit(6)
                HStack(spacing: 6) {
                    Button(L10n.string("action.quickLook")) { clean.quickLook(path: path) }
                    Button(L10n.string("action.revealInFinder")) { FinderService.reveal(path) }
                    Button(L10n.string("action.copyPath")) { FinderService.copyPath(path) }
                }
                .controlSize(.small)
                HStack(spacing: 6) {
                    Button(L10n.string("clean.action.showInSpace")) { model.showInSpace(path: path) }
                    Button(L10n.string("clean.action.excludeForever")) { clean.addExclusion(path: path) }
                }
                .controlSize(.small)
            }
        }
        .formStyle(.grouped)
    }

    private func tierBadge(_ tier: CoreCleanTier) -> some View {
        let isSafe = tier == .rebuildable
        return Text(L10n.string(isSafe ? "clean.tier.safe.badge" : "clean.tier.confirm.badge"))
            .font(.system(size: 10, weight: .medium))
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background((isSafe ? Color.green : Color.orange).opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
            .foregroundStyle(isSafe ? Color.green : Color.orange)
    }

    private func explanationBlock(title: String, body: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
            Text(body)
                .font(.system(size: 12))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 2)
    }

    private func row(_ key: String, _ value: String) -> some View {
        LabeledContent(L10n.string(key)) {
            Text(value)
                .font(.system(size: 12))
                .monospacedDigit()
                .textSelection(.enabled)
        }
    }
}
