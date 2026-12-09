import AppKit
import SwiftUI

/// Unified review and execution sheet for «Clean».
/// Defaults strictly to Finder Trash (`NSWorkspace.recycle` so «Put Back» works),
/// keeps permanent deletion behind a secondary confirmation step, and surfaces
/// the current Trash total with a direct «Open Trash» button upon completion.
struct CleanReviewSheet: View {
    let clean: CleanModel
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            switch clean.reviewPhase {
            case .finished(let report, let permanent, let trashSummary):
                result(report, permanent: permanent, trashSummary: trashSummary)
            case .confirmingPermanent:
                confirmPermanent(running: false)
            case .confirmingStopRunning(let permanent):
                if permanent {
                    confirmPermanent(running: false)
                } else {
                    review(running: false)
                }
            case .running(let permanent):
                runningProgressView(permanent: permanent)
            case .review, nil:
                review(running: false)
            }
        }
        .frame(width: 640, height: 540)
        .animation(reduceMotion ? nil : TesseraMotion.smooth, value: clean.reviewPhase != nil)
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

    private func review(running: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Label(
                    L10n.format(
                        "space.trash.review.title",
                        Format.count(clean.reviewItems.count),
                        Format.bytes(clean.reviewTotalBytes)
                    ),
                    systemImage: "trash"
                )
                .font(.system(size: 15, weight: .semibold))
                .monospacedDigit()
                Text(L10n.string("space.trash.review.explain"))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if clean.reviewItems.contains(where: \.mayRequireElevation) {
                    Label(L10n.string("space.trash.review.elevation"), systemImage: "lock.shield")
                        .font(.system(size: 12))
                        .foregroundStyle(.orange)
                }
            }
            .padding(20)
            Divider()
            List(clean.reviewItems) { item in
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
                        clean.requestPermanentDeleteConfirmation()
                    } label: {
                        Text(L10n.string("space.trash.permanent.open"))
                    }
                    .buttonStyle(.link)
                    .font(.system(size: 12))
                }
                Spacer()
                Button(L10n.string("action.cancel")) { clean.dismissReview() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(running)
                Button(role: .destructive) {
                    clean.confirmTrash(permanent: false)
                } label: {
                    Text(L10n.string("trash.review.confirm"))
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .disabled(running || clean.reviewItems.isEmpty)
            }
            .padding(16)
        }
    }

    // MARK: Permanent Delete Confirmation

    private func confirmPermanent(running: Bool) -> some View {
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
            List(clean.reviewItems) { item in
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
                    clean.cancelPermanentDeleteConfirmation()
                }
                .keyboardShortcut(.cancelAction)
                .disabled(running)
                Button(role: .destructive) {
                    clean.confirmTrash(permanent: true)
                } label: {
                    Text(L10n.string("space.trash.permanent.confirm"))
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .disabled(running || clean.reviewItems.isEmpty)
            }
            .padding(16)
        }
    }

    private func itemRow(_ item: CleanReviewItem, removable: Bool) -> some View {
        let isSafe = item.tier == .rebuildable && !item.isDuplicate
        return HStack(spacing: 10) {
            Image(nsImage: clean.cachedIcon(forPath: item.path, isDirectory: item.identity.isDirectory))
                .resizable()
                .frame(width: 24, height: 24)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(item.name)
                        .font(.system(size: 12.5, weight: .medium))
                        .lineLimit(1)
                    Text(item.ruleName)
                        .font(.system(size: 10, weight: .medium))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background((isSafe ? Color.green : Color.orange).opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
                        .foregroundStyle(isSafe ? Color.green : Color.orange)
                    if item.mayRequireElevation {
                        Text(L10n.string("space.trash.review.elevationBadge"))
                            .font(.system(size: 10, weight: .medium))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.orange.opacity(0.16), in: RoundedRectangle(cornerRadius: 4))
                            .foregroundStyle(.orange)
                    }
                }
                Text(item.path)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 8)
            Text(Format.bytes(item.bytes))
                .font(.system(size: 12))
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

    // MARK: Fluid Running Progress View

    private func runningProgressView(permanent: Bool) -> some View {
        let progress = clean.trashProgress
        let total = max(1, progress?.total ?? clean.reviewItems.count)
        let completed = min(progress?.completed ?? 0, total)
        let freedBytes = progress?.freedBytes ?? 0
        let currentName = progress?.currentName ?? ""
        let fraction = Double(completed) / Double(total)
        let tint: Color = permanent ? .red : .accentColor

        return VStack(spacing: 0) {
            Spacer()

            VStack(spacing: 22) {
                CleaningPulseEmblem(symbol: permanent ? "flame.fill" : "trash.fill", tint: tint)

                VStack(spacing: 6) {
                    Text(
                        L10n.string(
                            permanent ? "space.trash.permanent.working" : "trash.review.working"
                        )
                    )
                    .font(.system(size: 16, weight: .semibold))

                    HStack(spacing: 12) {
                        Text(
                            L10n.format(
                                "clean.running.progressCount",
                                Format.count(completed),
                                Format.count(total)
                            )
                        )
                        .contentTransition(.numericText())
                        if freedBytes > 0 {
                            Text("·")
                                .foregroundStyle(.quaternary)
                            Text(L10n.format("clean.running.freedSoFar", Format.bytes(freedBytes)))
                                .foregroundStyle(tint)
                                .fontWeight(.medium)
                                .contentTransition(.numericText())
                        }
                    }
                    .font(.system(size: 12.5))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .animation(reduceMotion ? nil : TesseraMotion.snappy, value: completed)
                }

                VStack(spacing: 8) {
                    GeometryReader { proxy in
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.08))
                            Capsule()
                                .fill(
                                    LinearGradient(
                                        colors: [tint.opacity(0.85), tint],
                                        startPoint: .leading,
                                        endPoint: .trailing
                                    )
                                )
                                .frame(
                                    width: max(
                                        completed == 0 ? proxy.size.width * 0.08 : 10,
                                        proxy.size.width * fraction
                                    )
                                )
                                .animation(reduceMotion ? nil : TesseraMotion.smooth, value: fraction)
                        }
                    }
                    .frame(width: 360, height: 7)

                    Text(currentName.isEmpty ? " " : currentName)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: 380)
                }
            }
            .padding(.horizontal, 36)

            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Result

    private func result(_ report: TrashBatchReport, permanent: Bool, trashSummary: TrashSummary?) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Label(
                    L10n.format(
                        permanent ? "space.trash.permanent.resultTitle" : "trash.result.title",
                        Format.count(report.succeeded.count),
                        Format.bytes(report.freedBytes)
                    ),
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
                        .font(.system(size: 12))
                        .monospacedDigit()
                        Spacer()
                        Button(L10n.string("clean.result.openTrash")) {
                            clean.openTrashInFinder()
                        }
                        .controlSize(.small)
                    }
                    .padding(10)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
                    .padding(.top, 4)
                }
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
                        Text(item.name).font(.system(size: 12.5, weight: .medium))
                        Text(item.path)
                            .font(.system(size: 10.5, design: .monospaced))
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
                    FinderService.reveal(clean.trashService.log.fileURL.path)
                }
                .buttonStyle(.link)
                Spacer()
                Button(L10n.string("trash.result.done")) { clean.dismissReview() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
    }
}

/// Fluid breathing halo + orbiting progress ring shown while items are being
/// moved to Trash or permanently removed. Driven by `TimelineView` so it uses
/// zero `@State` macros (CLT toolchain compatible) and pauses under Reduce Motion.
private struct CleaningPulseEmblem: View {
    let symbol: String
    let tint: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: reduceMotion)) { context in
            let t = reduceMotion ? 0 : context.date.timeIntervalSinceReferenceDate
            let pulse = (sin(t * 2.6) + 1) * 0.5
            let angle = Angle.radians(t * 2.2)

            ZStack {
                Circle()
                    .fill(tint.opacity(0.08 + pulse * 0.08))
                    .frame(width: 78 + pulse * 10, height: 78 + pulse * 10)

                Circle()
                    .stroke(tint.opacity(0.16), lineWidth: 2)
                    .frame(width: 62, height: 62)

                Circle()
                    .trim(from: 0, to: 0.32)
                    .stroke(
                        AngularGradient(
                            colors: [tint.opacity(0.0), tint],
                            center: .center,
                            startAngle: .degrees(0),
                            endAngle: .degrees(120)
                        ),
                        style: StrokeStyle(lineWidth: 2.5, lineCap: .round)
                    )
                    .frame(width: 62, height: 62)
                    .rotationEffect(angle)

                Image(systemName: symbol)
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(tint)
                    .scaleEffect(0.96 + pulse * 0.06)
            }
            .frame(width: 92, height: 92)
        }
    }
}
