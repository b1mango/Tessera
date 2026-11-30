import AppKit
import SwiftUI

/// Review sheet for items marked for deletion in «Space».
/// Defaults to Finder Trash (`NSWorkspace.recycle` so «Put Back» works),
/// and requires an explicit second confirmation step before permanent deletion.
struct SpaceTrashReviewSheet: View {
    let space: SpaceModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            switch space.trashPhase {
            case .finished(let report, let permanent):
                result(report, permanent: permanent)
            case .confirmingPermanent:
                confirmPermanent(running: false)
            case .confirmingStopRunning(let permanent):
                if permanent {
                    confirmPermanent(running: false)
                } else {
                    review(running: false)
                }
            case .running(let permanent):
                if permanent {
                    confirmPermanent(running: true)
                } else {
                    review(running: true)
                }
            case .review, nil:
                review(running: false)
            }
        }
        .frame(width: 620, height: 520)
        .alert(
            stopRunningTitle,
            isPresented: Binding(
                get: {
                    if case .confirmingStopRunning = space.trashPhase { return true }
                    return false
                },
                set: { if !$0 { space.cancelStopRunningConfirmation() } }
            )
        ) {
            Button(L10n.string("action.cancel"), role: .cancel) {
                space.cancelStopRunningConfirmation()
            }
            Button(L10n.string("trash.stopRunning.confirm"), role: .destructive) {
                space.confirmStopRunningAndTrash()
            }
        } message: {
            Text(L10n.string("trash.stopRunning.message"))
        }
    }

    private var stopRunningTitle: String {
        let names = space.runningReviewNames
        if names.count == 1, let first = names.first {
            return L10n.format("trash.stopRunning.titleOne", first)
        }
        return L10n.format("trash.stopRunning.titleMany", Format.count(names.count))
    }

    // MARK: Review (default: Move to Trash)

    private func review(running: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Label(
                    L10n.format(
                        "space.trash.review.title", Format.count(space.reviewItems.count),
                        Format.bytes(space.reviewTotalBytes)),
                    systemImage: "trash"
                )
                .font(.system(size: 15, weight: .semibold))
                .monospacedDigit()
                Text(L10n.string("space.trash.review.explain"))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if space.reviewItems.contains(where: \.mayRequireElevation) {
                    Label(L10n.string("space.trash.review.elevation"), systemImage: "lock.shield")
                        .font(.system(size: 12))
                        .foregroundStyle(.orange)
                }
            }
            .padding(20)
            Divider()
            List(space.reviewItems) { item in
                itemRow(item, removable: !running)
            }
            .listStyle(.inset)
            Divider()
            HStack(spacing: 10) {
                if running {
                    ProgressView().controlSize(.small)
                    Text(L10n.string("trash.review.working"))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                } else {
                    Button(role: .destructive) {
                        space.requestPermanentDeleteConfirmation()
                    } label: {
                        Text(L10n.string("space.trash.permanent.open"))
                    }
                    .buttonStyle(.link)
                    .font(.system(size: 12))
                }
                Spacer()
                Button(L10n.string("action.cancel")) { space.dismissTrashFlow() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(running)
                Button(role: .destructive) {
                    space.confirmTrash(permanent: false)
                } label: {
                    Text(L10n.string("trash.review.confirm"))
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .disabled(running || !space.reviewItems.contains { $0.identity != nil })
            }
            .padding(16)
        }
    }

    // MARK: Second confirmation for permanent deletion

    private func confirmPermanent(running: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                Label(
                    L10n.format(
                        "space.trash.permanent.title", Format.count(space.reviewItems.count),
                        Format.bytes(space.reviewTotalBytes)),
                    systemImage: "exclamationmark.octagon.fill"
                )
                .font(.system(size: 15, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(.red)
                Text(L10n.string("space.trash.permanent.warning"))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(20)
            Divider()
            List(space.reviewItems) { item in
                itemRow(item, removable: false)
            }
            .listStyle(.inset)
            Divider()
            HStack(spacing: 10) {
                if running {
                    ProgressView().controlSize(.small)
                    Text(L10n.string("space.trash.permanent.working"))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(L10n.string("space.trash.permanent.back")) {
                    space.cancelPermanentDeleteConfirmation()
                }
                .keyboardShortcut(.cancelAction)
                .disabled(running)
                Button(role: .destructive) {
                    space.confirmTrash(permanent: true)
                } label: {
                    Text(L10n.string("space.trash.permanent.confirm"))
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .disabled(running || !space.reviewItems.contains { $0.identity != nil })
            }
            .padding(16)
        }
    }

    private func itemRow(_ item: SpaceMarkedItem, removable: Bool) -> some View {
        HStack(spacing: 10) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: item.path))
                .resizable()
                .frame(width: 26, height: 26)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(item.name)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                    Text(item.category.title)
                        .font(.system(size: 10, weight: .medium))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 4))
                        .foregroundStyle(.secondary)
                    if item.mayRequireElevation {
                        Text(L10n.string("space.trash.review.elevationBadge"))
                            .font(.system(size: 10, weight: .medium))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.orange.opacity(0.16), in: RoundedRectangle(cornerRadius: 4))
                            .foregroundStyle(.orange)
                    }
                    if item.identity == nil {
                        Text(L10n.string("trash.review.unverifiedBadge"))
                            .font(.system(size: 10, weight: .medium))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.red.opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
                            .foregroundStyle(.red)
                    }
                }
                Text(item.path)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 8)
            Text(Format.bytes(item.allocSize))
                .font(.system(size: 12))
                .monospacedDigit()
                .foregroundStyle(.secondary)
            if removable {
                Button {
                    space.removeMark(path: item.path)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .help(L10n.string("space.mark.remove"))
            }
        }
        .padding(.vertical, 3)
    }

    // MARK: Result

    private func result(_ report: TrashBatchReport, permanent: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Label(
                    L10n.format(
                        permanent ? "space.trash.permanent.resultTitle" : "trash.result.title",
                        Format.count(report.succeeded.count), Format.bytes(report.freedBytes)),
                    systemImage: report.failed.isEmpty ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                )
                .font(.system(size: 15, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(report.failed.isEmpty ? Color.green : Color.orange)
                Text(
                    L10n.string(
                        permanent
                            ? (report.failed.isEmpty ? "space.trash.permanent.allDone" : "space.trash.permanent.someFailed")
                            : (report.failed.isEmpty ? "trash.result.allDone" : "trash.result.someFailed")
                    )
                )
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                if let logError = report.auditLogError {
                    Label(L10n.format("trash.result.auditLogFailed", logError), systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(20)
            Divider()
            List(report.items) { item in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: item.succeeded ? "checkmark.circle.fill" : "xmark.octagon.fill")
                        .foregroundStyle(item.succeeded ? Color.green : Color.red)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.name).font(.system(size: 13, weight: .medium))
                        Text(item.path)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if let error = item.error {
                            Text(error)
                                .font(.system(size: 11))
                                .foregroundStyle(.red)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer(minLength: 8)
                    Text(Format.bytes(item.bytes))
                        .font(.system(size: 12))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 3)
            }
            .listStyle(.inset)
            Divider()
            HStack {
                Button(L10n.string("trash.result.openLog")) {
                    FinderService.reveal(space.trashService.log.fileURL.path)
                }
                .buttonStyle(.link)
                Spacer()
                Button(L10n.string("trash.result.done")) { space.dismissTrashFlow() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
    }
}
