import AppKit
import SwiftUI

/// Batch «Move to Trash» review: every checked app with icon, path and size,
/// running state, what will happen, then the per-item result.
struct AppTrashReviewSheet: View {
    let apps: AppsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            switch apps.trashPhase {
            case .finished(let report):
                result(report)
            case .running:
                review(running: true)
            case .review, .confirmingStopRunning, nil:
                review(running: false)
            }
        }
        .frame(width: 600, height: 520)
        .alert(
            stopRunningTitle,
            isPresented: Binding(
                get: { apps.trashPhase == .confirmingStopRunning },
                set: { if !$0 { apps.cancelStopRunningConfirmation() } }
            )
        ) {
            Button(L10n.string("action.cancel"), role: .cancel) {
                apps.cancelStopRunningConfirmation()
            }
            Button(L10n.string("trash.stopRunning.confirm"), role: .destructive) {
                apps.confirmStopRunningAndTrash()
            }
        } message: {
            Text(L10n.string("trash.stopRunning.message"))
        }
    }

    private var stopRunningTitle: String {
        let names = apps.runningCandidateNames
        if names.count == 1, let first = names.first {
            return L10n.format("trash.stopRunning.titleOne", first)
        }
        return L10n.format("trash.stopRunning.titleMany", Format.count(names.count))
    }

    // MARK: Review

    private func review(running: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Label(
                    L10n.format(
                        "trash.review.title", Format.count(apps.trashCandidates.count),
                        Format.bytes(apps.trashCandidatesBytes)),
                    systemImage: "trash"
                )
                .font(.system(size: 15, weight: .semibold))
                .monospacedDigit()
                Text(L10n.string("trash.review.explain"))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if !apps.runningCandidatePaths.isEmpty {
                    Label(
                        L10n.format("trash.review.running", Format.count(apps.runningCandidatePaths.count)),
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .font(.system(size: 12))
                    .foregroundStyle(.orange)
                }
            }
            .padding(20)
            Divider()
            List(apps.trashCandidates) { record in
                candidateRow(record)
            }
            .listStyle(.inset)
            Divider()
            HStack {
                if running {
                    ProgressView().controlSize(.small)
                    Text(L10n.string("trash.review.working"))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(L10n.string("action.cancel")) { apps.dismissTrashFlow() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(running)
                Button(role: .destructive) {
                    apps.confirmTrash()
                } label: {
                    Text(L10n.string("trash.review.confirm"))
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .disabled(running || !apps.hasVerifiedTrashCandidates)
            }
            .padding(16)
        }
    }

    private func candidateRow(_ record: AppRecord) -> some View {
        HStack(spacing: 10) {
            Image(nsImage: apps.icon(for: record))
                .resizable()
                .frame(width: 32, height: 32)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(record.name)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                    if apps.runningCandidatePaths.contains(record.path) {
                        Text(L10n.string("trash.review.runningBadge"))
                            .font(.system(size: 10, weight: .medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Color.orange.opacity(0.16), in: RoundedRectangle(cornerRadius: 4))
                            .foregroundStyle(.orange)
                    }
                    if apps.isCandidateUnverified(record) {
                        Text(L10n.string("trash.review.unverifiedBadge"))
                            .font(.system(size: 10, weight: .medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Color.red.opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
                            .foregroundStyle(.red)
                    }
                }
                Text(record.path)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 8)
            Text(Format.bytes(record.sizeBytes))
                .font(.system(size: 12))
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 3)
    }

    // MARK: Result

    private func result(_ report: TrashBatchReport) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Label(
                    L10n.format(
                        "trash.result.title", Format.count(report.succeeded.count), Format.bytes(report.freedBytes)),
                    systemImage: report.failed.isEmpty ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                )
                .font(.system(size: 15, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(report.failed.isEmpty ? Color.green : Color.orange)
                Text(L10n.string(report.failed.isEmpty ? "trash.result.allDone" : "trash.result.someFailed"))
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
                    FinderService.reveal(apps.trashService.log.fileURL.path)
                }
                .buttonStyle(.link)
                Spacer()
                Button(L10n.string("trash.result.done")) { apps.dismissTrashFlow() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
    }
}
