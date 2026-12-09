import AppKit
import SwiftUI

/// Unified review and execution sheet for «Clean».
/// Defaults strictly to Finder Trash (`NSWorkspace.recycle` so «Put Back» works),
/// reserves red styling exclusively for irreversible permanent deletion, uses
/// the shared minimalist `OperationProgressView`, and collapses succeeded items
/// on the result screen while expanding failures first.
struct CleanReviewSheet: View {
    let clean: CleanModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var stageKey: String {
        switch clean.reviewPhase {
        case .finished: "finished"
        case .confirmingPermanent: "confirmPermanent"
        case .confirmingStopRunning: "confirmStop"
        case .running(let permanent): permanent ? "runningPermanent" : "runningTrash"
        case .review, nil: "review"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            switch clean.reviewPhase {
            case .finished(let report, let permanent, let trashSummary):
                result(report, permanent: permanent, trashSummary: trashSummary)
                    .transition(.opacity)
            case .confirmingPermanent:
                confirmPermanent
                    .transition(.opacity)
            case .confirmingStopRunning(let permanent):
                if permanent {
                    confirmPermanent
                } else {
                    review
                }
            case .running(let permanent):
                runningView(permanent: permanent)
                    .transition(.opacity)
            case .review, nil:
                review
                    .transition(.opacity)
            }
        }
        .frame(width: 600, height: 520)
        .animation(reduceMotion ? nil : TesseraMotion.emphasized, value: stageKey)
        .alert(
            stopRunningTitle,
            isPresented: Binding(
                get: {
                    if case .confirmingStopRunning = clean.reviewPhase { return true }
                    return false
                },
                set: { if !$0 { clean.cancelStopRunningConfirmation() } }
            )
        ) {
            Button(L10n.string("action.cancel"), role: .cancel) {
                clean.cancelStopRunningConfirmation()
            }
            Button(L10n.string("trash.stopRunning.confirm"), role: .destructive) {
                clean.confirmStopRunningAndTrash()
            }
        } message: {
            Text(L10n.string("trash.stopRunning.message"))
        }
    }

    private var stopRunningTitle: String {
        let names = clean.runningReviewNames
        if names.count == 1, let first = names.first {
            return L10n.format("trash.stopRunning.titleOne", first)
        }
        return L10n.format("trash.stopRunning.titleMany", Format.count(names.count))
    }

    // MARK: Review

    private var review: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(
                    L10n.format(
                        "space.trash.review.title",
                        Format.count(clean.reviewItems.count),
                        Format.bytes(clean.reviewTotalBytes)
                    )
                )
                .font(TesseraFont.section)
                .monospacedDigit()
                if clean.reviewItems.contains(where: \.mayRequireElevation) {
                    HStack(spacing: 6) {
                        Circle().fill(Color.orange).frame(width: 6, height: 6)
                        Text(L10n.string("space.trash.review.elevation"))
                            .font(TesseraFont.meta)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.top, 2)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)

            Divider()

            List(clean.reviewItems) { item in
                itemRow(item, removable: true)
            }
            .listStyle(.inset)

            Divider()

            HStack(spacing: 12) {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.system(size: 11))
                    Text(L10n.string("trash.footer.recoverable"))
                }
                .font(TesseraFont.meta)
                .foregroundStyle(.secondary)

                Spacer()

                Button(role: .destructive) {
                    clean.requestPermanentDeleteConfirmation()
                } label: {
                    Text(L10n.string("space.trash.permanent.open"))
                }
                .buttonStyle(.link)
                .font(TesseraFont.meta)

                Button(L10n.string("action.cancel")) { clean.dismissReview() }
                    .keyboardShortcut(.cancelAction)

                Button {
                    clean.confirmTrash(permanent: false)
                } label: {
                    Text(L10n.string("trash.review.confirm"))
                }
                .buttonStyle(.borderedProminent)
                .disabled(clean.reviewItems.isEmpty)
            }
            .padding(16)
        }
    }

    // MARK: Permanent Delete Confirmation

    private var confirmPermanent: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                Label(
                    L10n.format(
                        "space.trash.permanent.title",
                        Format.count(clean.reviewItems.count),
                        Format.bytes(clean.reviewTotalBytes)
                    ),
                    systemImage: "exclamationmark.octagon.fill"
                )
                .font(TesseraFont.section)
                .monospacedDigit()
                .foregroundStyle(.red)
                Text(L10n.string("space.trash.permanent.warning"))
                    .font(TesseraFont.meta)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(20)

            Divider()

            List(clean.reviewItems) { item in
                itemRow(item, removable: false)
            }
            .listStyle(.inset)

            Divider()

            HStack(spacing: 12) {
                Spacer()
                Button(L10n.string("space.trash.permanent.back")) {
                    clean.cancelPermanentDeleteConfirmation()
                }
                .keyboardShortcut(.cancelAction)
                Button(role: .destructive) {
                    clean.confirmTrash(permanent: true)
                } label: {
                    Text(L10n.string("space.trash.permanent.confirm"))
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .disabled(clean.reviewItems.isEmpty)
            }
            .padding(16)
        }
    }

    private func itemRow(_ item: CleanReviewItem, removable: Bool) -> some View {
        HStack(spacing: 10) {
            Image(nsImage: clean.cachedIcon(forPath: item.path, isDirectory: item.identity.isDirectory))
                .resizable()
                .frame(width: 20, height: 20)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(item.name)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                    TesseraBadge(text: item.ruleName)
                    if item.mayRequireElevation {
                        TesseraBadge(text: L10n.string("space.trash.review.elevationBadge"))
                    }
                }
                Text(item.path)
                    .font(TesseraFont.mono)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 8)
            Text(Format.bytes(item.bytes))
                .font(TesseraFont.meta)
                .monospacedDigit()
                .foregroundStyle(.secondary)
            if removable {
                Button {
                    clean.removeReviewItem(path: item.path)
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

    // MARK: Modern Minimalist Progress View

    private func runningView(permanent: Bool) -> some View {
        let progress = clean.trashProgress
        let total = max(1, progress?.total ?? clean.reviewItems.count)
        let completed = min(progress?.completed ?? 0, total)
        let freedBytes = progress?.freedBytes ?? 0
        let totalBytes = clean.reviewTotalBytes
        let fraction: Double? = completed > 0 ? Double(completed) / Double(total) : nil
        let tint: Color = permanent ? .red : .accentColor

        return VStack(spacing: 0) {
            OperationProgressView(
                primaryMetric: Format.bytes(freedBytes),
                primaryNumericValue: Double(freedBytes),
                subtitle: L10n.format("clean.running.totalSubtitle", Format.bytes(totalBytes)),
                statusText: L10n.string(permanent ? "space.trash.permanent.working" : "trash.review.working"),
                countText: "\(Format.count(completed)) / \(Format.count(total))",
                currentItem: progress?.currentName ?? "",
                fraction: fraction,
                tint: tint
            )

            Divider()

            HStack(spacing: 12) {
                if !permanent {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.uturn.backward")
                            .font(.system(size: 11))
                        Text(L10n.string("trash.footer.recoverable"))
                    }
                    .font(TesseraFont.meta)
                    .foregroundStyle(.secondary)
                }
                Spacer()
                Button(L10n.string("action.cancel")) {}
                    .disabled(true)
                Button(L10n.string(permanent ? "space.trash.permanent.confirm" : "trash.review.confirm")) {}
                    .buttonStyle(.borderedProminent)
                    .tint(permanent ? .red : .accentColor)
                    .disabled(true)
            }
            .padding(16)
        }
    }

    // MARK: Result (Failures expanded first, successes collapsed)

    private func result(_ report: TrashBatchReport, permanent: Bool, trashSummary: TrashSummary?) -> some View {
        let failures = report.failed
        let successes = report.succeeded

        return VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                Label(
                    L10n.format(
                        permanent ? "space.trash.permanent.resultTitle" : "trash.result.title",
                        Format.count(successes.count),
                        Format.bytes(report.freedBytes)
                    ),
                    systemImage: failures.isEmpty ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                )
                .font(TesseraFont.section)
                .monospacedDigit()
                .foregroundStyle(failures.isEmpty ? Color.green : Color.orange)

                Text(
                    L10n.string(
                        permanent
                            ? (failures.isEmpty ? "space.trash.permanent.allDone" : "space.trash.permanent.someFailed")
                            : (failures.isEmpty ? "trash.result.allDone" : "trash.result.someFailed")
                    )
                )
                .font(TesseraFont.meta)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

                if !permanent, let trashSummary {
                    HStack(spacing: 8) {
                        Image(systemName: "trash")
                            .foregroundStyle(.secondary)
                        Text(
                            L10n.format(
                                "clean.result.trashSummary",
                                Format.count(trashSummary.itemCount),
                                Format.bytes(trashSummary.allocatedBytes)
                            )
                        )
                        .font(TesseraFont.meta)
                        .monospacedDigit()
                        Spacer()
                        Button(L10n.string("clean.result.openTrash")) {
                            clean.openTrashInFinder()
                        }
                        .controlSize(.small)
                    }
                    .padding(10)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }

                if let logError = report.auditLogError {
                    Label(L10n.format("trash.result.auditLogFailed", logError), systemImage: "exclamationmark.triangle.fill")
                        .font(TesseraFont.meta)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(20)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if !failures.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(L10n.format("trash.result.failedSection", Format.count(failures.count)))
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.red)
                            VStack(spacing: 0) {
                                ForEach(Array(failures.enumerated()), id: \.element.id) { idx, item in
                                    resultRow(item)
                                    if idx < failures.count - 1 {
                                        Divider().padding(.leading, 32)
                                    }
                                }
                            }
                            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                            )
                        }
                    }

                    if !successes.isEmpty {
                        DisclosureGroup(
                            isExpanded: Binding(
                                get: { clean.resultDetailsExpanded },
                                set: { clean.resultDetailsExpanded = $0 }
                            )
                        ) {
                            LazyVStack(spacing: 0) {
                                ForEach(Array(successes.enumerated()), id: \.element.id) { idx, item in
                                    resultRow(item)
                                    if idx < successes.count - 1 {
                                        Divider().padding(.leading, 32)
                                    }
                                }
                            }
                            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                            )
                            .padding(.top, 6)
                        } label: {
                            Text(L10n.format("trash.result.succeededToggle", Format.count(successes.count)))
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(16)
            }

            Divider()

            HStack {
                Button(L10n.string("trash.result.openLog")) {
                    FinderService.reveal(clean.trashService.log.fileURL.path)
                }
                .buttonStyle(.link)
                Spacer()
                Button(L10n.string("trash.result.done")) { clean.dismissReview() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
            .padding(16)
        }
    }

    private func resultRow(_ item: TrashItemResult) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: item.succeeded ? "checkmark.circle.fill" : "xmark.octagon.fill")
                .font(.system(size: 12))
                .foregroundStyle(item.succeeded ? Color.green : Color.red)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                Text(item.path)
                    .font(TesseraFont.mono)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let error = item.error {
                    Text(error)
                        .font(TesseraFont.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            Text(Format.bytes(item.bytes))
                .font(TesseraFont.caption)
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}
