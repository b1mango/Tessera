import AppKit
import SwiftUI

/// Minimalist, beginner-friendly Complete Uninstall Review Sheet (`560×520`).
/// Follows `ui-guide` Track A: hero total freed size as the single focal highlight,
/// associated settings/caches collapsed by default with one master switch, plain-language
/// categories, advanced options tucked into a calm disclosure, and recoverable Trash footer.
struct AppTrashReviewSheet: View {
    let apps: AppsModel
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var stageKey: String {
        switch apps.trashPhase {
        case .finished: "finished"
        case .running: "running"
        case .review, .confirmingStopRunning, nil: "review"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            switch apps.trashPhase {
            case .finished(let report):
                result(report)
                    .transition(.opacity)
            case .running:
                runningView
                    .transition(.opacity)
            case .review, .confirmingStopRunning, nil:
                review
                    .transition(.opacity)
            }
        }
        .frame(width: 560, height: 520)
        .animation(reduceMotion ? nil : TesseraMotion.emphasized, value: stageKey)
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

    // MARK: 4-Layer Minimalist Review

    private var review: some View {
        VStack(alignment: .leading, spacing: 0) {
            heroHeader

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if apps.trashCandidates.count > 1 {
                        multiAppCard
                    }

                    leftoversCard

                    if let bundled = apps.detectedBundledUninstallers.first {
                        bundledUninstallerBar(bundled)
                    }

                    if let result = apps.bundledUninstallerResult {
                        bundledUninstallerFeedback(result)
                    }

                    if hasAdvancedOptions {
                        advancedOptionsDisclosure
                    }
                }
                .padding(20)
            }

            Divider()

            reviewFooter(running: false)
        }
    }

    // Layer 1: Hero Summary Header

    private var heroHeader: some View {
        let appBytes = apps.trashCandidates.reduce(UInt64(0)) { $0 &+ $1.sizeBytes }
        let selectedDataBytes = apps.selectedLeftoversBytes
        let totalBytes = appBytes &+ selectedDataBytes

        return HStack(alignment: .top, spacing: 16) {
            if apps.trashCandidates.count == 1, let single = apps.trashCandidates.first {
                Image(nsImage: apps.icon(for: single))
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 56, height: 56)
            } else {
                Image(systemName: "square.stack.3d.up.fill")
                    .font(.system(size: 28))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 56, height: 56)
                    .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(headerTitle)
                    .font(TesseraFont.section)
                    .lineLimit(1)

                Text(Format.bytes(totalBytes))
                    .font(TesseraFont.hero)
                    .monospacedDigit()
                    .contentTransition(reduceMotion ? .identity : .numericText(value: Double(totalBytes)))
                    .animation(reduceMotion ? nil : TesseraMotion.emphasized, value: totalBytes)

                if apps.isScanningPlans {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text(L10n.string("uninstall.review.scanning"))
                            .font(TesseraFont.meta)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text(
                        L10n.format(
                            "uninstall.review.sizeBreakdown",
                            Format.bytes(appBytes),
                            Format.bytes(selectedDataBytes)
                        )
                    )
                    .font(TesseraFont.meta)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                }

                if !apps.runningCandidatePaths.isEmpty {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(Color.orange)
                            .frame(width: 6, height: 6)
                        Text(L10n.string("uninstall.review.runningHint"))
                            .font(TesseraFont.meta)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.top, 2)
                }
            }

            Spacer(minLength: 0)
        }
        .padding(20)
    }

    private var headerTitle: String {
        if apps.trashCandidates.count == 1, let single = apps.trashCandidates.first {
            return L10n.format("uninstall.review.titleSingle", single.name)
        }
        return L10n.format("uninstall.review.titleMulti", Format.count(apps.trashCandidates.count))
    }

    private var multiAppCard: some View {
        VStack(spacing: 0) {
            ForEach(Array(apps.trashCandidates.enumerated()), id: \.element.id) { idx, record in
                HStack(spacing: 10) {
                    Image(nsImage: apps.icon(for: record))
                        .resizable()
                        .frame(width: 20, height: 20)
                    Text(record.name)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                    if apps.runningCandidatePaths.contains(record.path) {
                        Circle().fill(Color.orange).frame(width: 6, height: 6)
                    }
                    if apps.isCandidateUnverified(record) {
                        TesseraBadge(text: L10n.string("trash.review.unverifiedBadge"))
                    }
                    Spacer(minLength: 8)
                    Text(Format.bytes(record.sizeBytes))
                        .font(TesseraFont.meta)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .help(record.path)
                if idx < apps.trashCandidates.count - 1 {
                    Divider().padding(.leading, 40)
                }
            }
        }
        .background(cardSurface)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(cardBorder)
    }

    // Layer 2: Collapsible Associated Data Card (collapsed by default)

    @ViewBuilder
    private var leftoversCard: some View {
        let high = apps.highLeftovers
        let maybeRelated = apps.maybeRelatedLeftovers
        let highBytes = high.reduce(UInt64(0)) { $0 &+ $1.sizeBytes }

        if apps.isScanningPlans {
            EmptyView()
        } else if high.isEmpty && maybeRelated.isEmpty {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle")
                    .foregroundStyle(.secondary)
                Text(L10n.string("uninstall.review.noLeftovers"))
                    .font(TesseraFont.meta)
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(12)
            .background(cardSurface)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(cardBorder)
        } else {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 10) {
                    if !high.isEmpty {
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { apps.allHighLeftoversSelected },
                                set: { apps.setAllHighLeftoversSelected($0) }
                            )
                        )
                        .labelsHidden()
                        .toggleStyle(.checkbox)
                    }

                    Text(L10n.string("uninstall.review.includeDataToggle"))
                        .font(.system(size: 13, weight: .medium))

                    Spacer(minLength: 8)

                    Text(
                        L10n.format(
                            "uninstall.review.dataCountBytes",
                            Format.count(high.count),
                            Format.bytes(highBytes)
                        )
                    )
                    .font(TesseraFont.meta)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)

                    Button {
                        if reduceMotion {
                            apps.leftoverDetailsExpanded.toggle()
                        } else {
                            withAnimation(TesseraMotion.emphasized) {
                                apps.leftoverDetailsExpanded.toggle()
                            }
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Text(
                                L10n.string(
                                    apps.leftoverDetailsExpanded
                                        ? "uninstall.review.hideDetails"
                                        : "uninstall.review.showDetails"
                                )
                            )
                            Image(systemName: "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                                .rotationEffect(.degrees(apps.leftoverDetailsExpanded ? 90 : 0))
                        }
                        .font(TesseraFont.meta)
                        .foregroundStyle(Color.accentColor)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)

                if apps.leftoverDetailsExpanded {
                    if !high.isEmpty {
                        Divider()
                        VStack(spacing: 0) {
                            ForEach(Array(high.enumerated()), id: \.element.id) { idx, item in
                                compactLeftoverRow(item, showReason: false)
                                if idx < high.count - 1 {
                                    Divider().padding(.leading, 36)
                                }
                            }
                        }
                    }

                    if !maybeRelated.isEmpty {
                        Divider()
                        DisclosureGroup(
                            isExpanded: Binding(
                                get: { apps.maybeRelatedExpanded },
                                set: { apps.maybeRelatedExpanded = $0 }
                            )
                        ) {
                            VStack(spacing: 0) {
                                ForEach(Array(maybeRelated.enumerated()), id: \.element.id) { idx, item in
                                    compactLeftoverRow(item, showReason: true)
                                    if idx < maybeRelated.count - 1 {
                                        Divider().padding(.leading, 36)
                                    }
                                }
                            }
                            .padding(.top, 4)
                        } label: {
                            Text(L10n.format("uninstall.review.maybeRelated", Format.count(maybeRelated.count)))
                                .font(TesseraFont.meta)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                    }
                }
            }
            .background(cardSurface)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(cardBorder)
        }
    }

    private func compactLeftoverRow(_ item: AppLeftoverItem, showReason: Bool) -> some View {
        let unverified = apps.isLeftoverUnverified(item)
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Toggle(
                    "",
                    isOn: Binding(
                        get: { apps.isLeftoverSelected(item) },
                        set: { apps.setLeftoverSelected(item, $0) }
                    )
                )
                .labelsHidden()
                .toggleStyle(.checkbox)
                .disabled(unverified)

                Image(systemName: item.kind == .preferences ? "doc.text" : "folder")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(width: 16)

                Text(item.name)
                    .font(TesseraFont.body)
                    .lineLimit(1)
                    .truncationMode(.middle)

                TesseraBadge(text: item.kind.plainCategoryTitle)

                if item.requiresAdmin {
                    TesseraBadge(text: L10n.string("space.trash.review.elevationBadge"))
                }

                Spacer(minLength: 8)

                if unverified {
                    Text(L10n.string("trash.review.unverifiedBadge"))
                        .font(TesseraFont.caption)
                        .foregroundStyle(.tertiary)
                } else {
                    Text(Format.bytes(item.sizeBytes))
                        .font(TesseraFont.meta)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }

            if showReason {
                Text(item.reasonText)
                    .font(TesseraFont.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.leading, 44)
            }
        }
        .opacity(unverified ? 0.55 : 1.0)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .help(item.path)
        .contextMenu {
            Button(L10n.string("action.revealInFinder")) { FinderService.reveal(item.path) }
            Button(L10n.string("action.copyPath")) { FinderService.copyPath(item.path) }
        }
    }

    // Layer 3: Bundled Uninstaller & Collapsed Advanced Options

    private func bundledUninstallerBar(_ entry: (app: AppRecord, path: String)) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "wrench.and.screwdriver")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
            Text(L10n.string("uninstall.review.bundledCompact"))
                .font(TesseraFont.meta)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            Spacer(minLength: 8)
            Button(L10n.string("apps.action.openUninstaller")) {
                apps.launchBundledUninstaller(at: entry.path, forApp: entry.app)
            }
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(cardSurface)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(cardBorder)
    }

    private func bundledUninstallerFeedback(_ result: CommandActionResult) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let error = result.error {
                Text(error).font(TesseraFont.caption).foregroundStyle(.red)
            }
            if let logError = result.auditLogError {
                Label(L10n.format("trash.result.auditLogFailed", logError), systemImage: "exclamationmark.triangle.fill")
                    .font(TesseraFont.caption)
                    .foregroundStyle(.orange)
            }
        }
    }

    private var hasAdvancedOptions: Bool {
        !apps.detectedHomebrewCasks.isEmpty
            || !apps.detectedPkgReceiptIDs.isEmpty
            || !apps.resettableTCCAppCandidates.isEmpty
    }

    private var advancedOptionsDisclosure: some View {
        let casks = apps.detectedHomebrewCasks
        let receipts = apps.detectedPkgReceiptIDs
        let tccCandidates = apps.resettableTCCAppCandidates

        return DisclosureGroup(
            isExpanded: Binding(
                get: { apps.advancedOptionsExpanded },
                set: { apps.advancedOptionsExpanded = $0 }
            )
        ) {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(casks, id: \.app.path) { entry in
                    Toggle(
                        L10n.string("uninstall.review.brewToggleClean"),
                        isOn: Binding(
                            get: { apps.isBrewCaskSelected(for: entry.app) },
                            set: { apps.setBrewCaskSelected(for: entry.app, $0) }
                        )
                    )
                    .toggleStyle(.checkbox)
                    .font(TesseraFont.meta)
                    .disabled(apps.isCandidateUnverified(entry.app))
                    .help("brew uninstall --cask \(entry.token)")
                }

                if !receipts.isEmpty {
                    Toggle(
                        L10n.format("uninstall.review.pkgForgetToggleClean", Format.count(receipts.count)),
                        isOn: Binding(
                            get: { apps.forgetPkgReceipts },
                            set: { apps.forgetPkgReceipts = $0 }
                        )
                    )
                    .toggleStyle(.checkbox)
                    .font(TesseraFont.meta)
                }

                if !tccCandidates.isEmpty {
                    Toggle(
                        L10n.string("uninstall.review.tccResetToggleClean"),
                        isOn: Binding(
                            get: { apps.resetTCCBeforeUninstall },
                            set: { apps.resetTCCBeforeUninstall = $0 }
                        )
                    )
                    .toggleStyle(.checkbox)
                    .font(TesseraFont.meta)
                    .help(L10n.string("uninstall.review.tccResetHintClean"))
                }
            }
            .padding(.top, 8)
            .padding(.leading, 18)
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Text(L10n.string("uninstall.review.moreOptions"))
                .font(TesseraFont.meta)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 4)
    }

    // Layer 4: Calm Footer

    private func reviewFooter(running: Bool) -> some View {
        let appCount = apps.trashCandidates.count
        let confirmLabel = appCount == 1
            ? L10n.string("uninstall.review.confirmSingle")
            : L10n.format("uninstall.review.confirmMulti", Format.count(appCount))

        return HStack(spacing: 12) {
            HStack(spacing: 5) {
                Image(systemName: "arrow.uturn.backward")
                    .font(.system(size: 11))
                Text(L10n.string("trash.footer.recoverable"))
            }
            .font(TesseraFont.meta)
            .foregroundStyle(.secondary)

            Spacer()

            Button(L10n.string("action.cancel")) { apps.dismissTrashFlow() }
                .keyboardShortcut(.cancelAction)
                .disabled(running)

            Button {
                apps.confirmTrash()
            } label: {
                Text(confirmLabel)
            }
            .buttonStyle(.borderedProminent)
            .disabled(running || apps.isScanningPlans || apps.trashCandidates.isEmpty)
        }
        .padding(16)
    }

    // MARK: Running Progress

    private var runningView: some View {
        let totalBytes = apps.trashCandidatesBytes
        let primaryLabel = apps.trashCandidates.count == 1
            ? (apps.trashCandidates.first?.name ?? "")
            : L10n.format("uninstall.review.titleMulti", Format.count(apps.trashCandidates.count))

        return VStack(spacing: 0) {
            OperationProgressView(
                primaryMetric: Format.bytes(totalBytes),
                primaryNumericValue: Double(totalBytes),
                subtitle: primaryLabel,
                statusText: L10n.string("trash.review.working"),
                countText: nil,
                currentItem: "",
                fraction: nil,
                tint: .accentColor
            )
            Divider()
            reviewFooter(running: true)
        }
    }

    // MARK: Result (Failures expanded first, successes collapsed)

    private func result(_ report: TrashBatchReport) -> some View {
        let failures = report.failed
        let successes = report.succeeded
        let commandResults = apps.lastTCCResetResults + apps.lastCaskResults + apps.lastPkgForgetResults
        let failedCommands = commandResults.filter { !$0.succeeded }
        let hasFailure = !failures.isEmpty || !failedCommands.isEmpty

        return VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                Label(
                    L10n.format("trash.result.title", Format.count(successes.count), Format.bytes(report.freedBytes)),
                    systemImage: hasFailure ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"
                )
                .font(TesseraFont.section)
                .monospacedDigit()
                .foregroundStyle(hasFailure ? Color.orange : Color.green)

                Text(L10n.string(hasFailure ? "trash.result.someFailed" : "trash.result.allDone"))
                    .font(TesseraFont.meta)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if let logError = report.auditLogError {
                    Label(L10n.format("trash.result.auditLogFailed", logError), systemImage: "exclamationmark.triangle.fill")
                        .font(TesseraFont.meta)
                        .foregroundStyle(.orange)
                }
            }
            .padding(20)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if !failures.isEmpty || !failedCommands.isEmpty {
                        VStack(spacing: 0) {
                            ForEach(Array(failures.enumerated()), id: \.element.id) { idx, item in
                                resultRow(title: item.name, subtitle: item.error ?? item.path, bytes: item.bytes, succeeded: false)
                                if idx < failures.count - 1 || !failedCommands.isEmpty {
                                    Divider().padding(.leading, 32)
                                }
                            }
                            ForEach(Array(failedCommands.enumerated()), id: \.element.id) { idx, cmd in
                                resultRow(title: cmd.title, subtitle: cmd.error ?? cmd.command, bytes: nil, succeeded: false)
                                if idx < failedCommands.count - 1 {
                                    Divider().padding(.leading, 32)
                                }
                            }
                        }
                        .background(cardSurface)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(cardBorder)
                    }

                    let succeededTotal = successes.count + commandResults.filter(\.succeeded).count
                    if succeededTotal > 0 {
                        DisclosureGroup(
                            isExpanded: Binding(
                                get: { apps.resultDetailsExpanded },
                                set: { apps.resultDetailsExpanded = $0 }
                            )
                        ) {
                            VStack(spacing: 0) {
                                ForEach(Array(successes.enumerated()), id: \.element.id) { idx, item in
                                    resultRow(title: item.name, subtitle: item.path, bytes: item.bytes, succeeded: true)
                                    if idx < successes.count - 1 || !commandResults.filter(\.succeeded).isEmpty {
                                        Divider().padding(.leading, 32)
                                    }
                                }
                                let okCmds = commandResults.filter(\.succeeded)
                                ForEach(Array(okCmds.enumerated()), id: \.element.id) { idx, cmd in
                                    resultRow(title: cmd.title, subtitle: cmd.command, bytes: nil, succeeded: true)
                                    if idx < okCmds.count - 1 {
                                        Divider().padding(.leading, 32)
                                    }
                                }
                            }
                            .background(cardSurface)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(cardBorder)
                            .padding(.top, 6)
                        } label: {
                            Text(L10n.format("trash.result.succeededToggle", Format.count(succeededTotal)))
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
                    FinderService.reveal(apps.trashService.log.fileURL.path)
                }
                .buttonStyle(.link)
                Spacer()
                Button(L10n.string("trash.result.done")) { apps.dismissTrashFlow() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
            .padding(16)
        }
    }

    private func resultRow(title: String, subtitle: String, bytes: UInt64?, succeeded: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: succeeded ? "checkmark.circle.fill" : "xmark.octagon.fill")
                .font(.system(size: 12))
                .foregroundStyle(succeeded ? Color.green : Color.red)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                Text(subtitle)
                    .font(succeeded ? TesseraFont.mono : TesseraFont.caption)
                    .foregroundStyle(succeeded ? Color.secondary : Color.red)
                    .lineLimit(2)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 8)
            if let bytes {
                Text(Format.bytes(bytes))
                    .font(TesseraFont.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    // MARK: Styling

    private var cardSurface: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(Color(nsColor: .controlBackgroundColor))
    }

    private var cardBorder: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.08), lineWidth: 0.5)
    }
}
