import AppKit
import SwiftUI

/// M5 Complete Uninstall Review Sheet:
/// shows apps + 3-tier confidence associated leftovers (only High checked by default),
/// install-source smart options (bundled uninstaller, Homebrew Cask, `.pkg` receipt forget),
/// running-app stop confirmation, and full per-item + command execution results.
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
        .frame(width: 680, height: 580)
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
            reviewHeader
            Divider()
            if apps.isScanningPlans {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(L10n.string("uninstall.review.scanning"))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
                .background(.bar)
                Divider()
            }
            sourceOptionsBar(running: running)
            List {
                Section(L10n.format("uninstall.review.section.apps", Format.count(apps.trashCandidates.count))) {
                    ForEach(apps.trashCandidates) { record in
                        candidateRow(record)
                    }
                }
                if !apps.isScanningPlans {
                    let high = apps.leftovers(for: .high)
                    let medium = apps.leftovers(for: .medium)
                    let low = apps.leftovers(for: .low)
                    if high.isEmpty && medium.isEmpty && low.isEmpty {
                        Section {
                            Text(L10n.string("uninstall.review.noLeftovers"))
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        if !high.isEmpty {
                            Section(L10n.format("uninstall.review.section.high", Format.count(high.count))) {
                                ForEach(high) { leftoverRow($0, running: running) }
                            }
                        }
                        if !medium.isEmpty {
                            Section(L10n.format("uninstall.review.section.medium", Format.count(medium.count))) {
                                ForEach(medium) { leftoverRow($0, running: running) }
                            }
                        }
                        if !low.isEmpty {
                            Section(L10n.format("uninstall.review.section.low", Format.count(low.count))) {
                                ForEach(low) { leftoverRow($0, running: running) }
                            }
                        }
                    }
                }
            }
            .listStyle(.inset)
            Divider()
            reviewFooter(running: running)
        }
    }

    private var reviewHeader: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(
                L10n.format(
                    "uninstall.review.title",
                    Format.count(apps.trashCandidates.count),
                    Format.bytes(apps.trashCandidatesBytes)
                ),
                systemImage: "trash"
            )
            .font(.system(size: 15, weight: .semibold))
            .monospacedDigit()
            Text(
                L10n.format(
                    "uninstall.review.subtitle",
                    Format.count(apps.selectedLeftovers.count),
                    Format.bytes(apps.selectedLeftoversBytes)
                )
            )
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
            if apps.matchedAnyZapRule {
                Text(L10n.string("uninstall.review.zapAttribution"))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
    }

    @ViewBuilder private func sourceOptionsBar(running: Bool) -> some View {
        let uninstallers = apps.detectedBundledUninstallers
        let casks = apps.detectedHomebrewCasks
        let receipts = apps.detectedPkgReceiptIDs
        let tccCandidates = apps.resettableTCCAppCandidates
        if !uninstallers.isEmpty || !casks.isEmpty || !receipts.isEmpty || !tccCandidates.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(uninstallers, id: \.path) { entry in
                    HStack(spacing: 10) {
                        Image(systemName: "wrench.and.screwdriver.fill")
                            .foregroundStyle(Color.accentColor)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(L10n.format("uninstall.review.bundledBanner", (entry.path as NSString).lastPathComponent))
                                .font(.system(size: 12, weight: .medium))
                            Text(L10n.string("uninstall.review.bundledHint"))
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 8)
                        Button(L10n.string("apps.action.openUninstaller")) {
                            apps.launchBundledUninstaller(at: entry.path, forApp: entry.app)
                        }
                        .controlSize(.small)
                        .disabled(running)
                    }
                }
                if let result = apps.bundledUninstallerResult {
                    if let error = result.error {
                        Text(error)
                            .font(.system(size: 11))
                            .foregroundStyle(.red)
                    }
                    if let logError = result.auditLogError {
                        Label(
                            L10n.format("trash.result.auditLogFailed", logError),
                            systemImage: "exclamationmark.triangle.fill"
                        )
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                    }
                }
                ForEach(casks, id: \.app.path) { entry in
                    VStack(alignment: .leading, spacing: 2) {
                        Toggle(
                            L10n.format("uninstall.review.brewToggle", entry.token),
                            isOn: Binding(
                                get: { apps.isBrewCaskSelected(for: entry.app) },
                                set: { apps.setBrewCaskSelected(for: entry.app, $0) }
                            )
                        )
                        .toggleStyle(.checkbox)
                        .font(.system(size: 12))
                        .disabled(running || apps.isCandidateUnverified(entry.app))
                        if apps.isBrewCaskSelected(for: entry.app) {
                            Text(L10n.string("uninstall.review.brewHint"))
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                                .padding(.leading, 18)
                        }
                    }
                }
                if !receipts.isEmpty {
                    Toggle(
                        L10n.format("uninstall.review.pkgForgetToggle", Format.count(receipts.count)),
                        isOn: Binding(
                            get: { apps.forgetPkgReceipts },
                            set: { apps.forgetPkgReceipts = $0 }
                        )
                    )
                    .toggleStyle(.checkbox)
                    .font(.system(size: 12))
                    .disabled(running)
                }
                if !tccCandidates.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        Toggle(
                            L10n.format("uninstall.review.tccResetToggle", Format.count(tccCandidates.count)),
                            isOn: Binding(
                                get: { apps.resetTCCBeforeUninstall },
                                set: { apps.resetTCCBeforeUninstall = $0 }
                            )
                        )
                        .toggleStyle(.checkbox)
                        .font(.system(size: 12))
                        .disabled(running)
                        if apps.resetTCCBeforeUninstall {
                            Text(L10n.string("uninstall.review.tccResetHint"))
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                                .padding(.leading, 18)
                        }
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
            .background(.bar)
            Divider()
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
                    badge(record.installSource.title, color: .secondary)
                    if apps.runningCandidatePaths.contains(record.path) {
                        badge(L10n.string("trash.review.runningBadge"), color: .orange)
                    }
                    if apps.isCandidateUnverified(record) {
                        badge(L10n.string("trash.review.unverifiedBadge"), color: .red)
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

    private func leftoverRow(_ item: AppLeftoverItem, running: Bool) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Toggle(
                "",
                isOn: Binding(
                    get: { apps.isLeftoverSelected(item) },
                    set: { apps.setLeftoverSelected(item, $0) }
                )
            )
            .labelsHidden()
            .toggleStyle(.checkbox)
            .padding(.top, 2)
            .disabled(running || apps.isLeftoverUnverified(item))

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(item.name)
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                    badge(item.kind.title, color: confidenceColor(item.confidence))
                    if item.requiresAdmin {
                        badge(L10n.string("space.trash.review.elevationBadge"), color: .orange)
                    }
                    if apps.isLeftoverUnverified(item) {
                        badge(L10n.string("trash.review.unverifiedBadge"), color: .red)
                    }
                }
                Text(item.reasonText)
                    .font(.system(size: 11))
                    .foregroundStyle(item.confidence == .low ? .orange : .secondary)
                    .lineLimit(2)
                Text(item.path)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 6)
            Button {
                FinderService.reveal(item.path)
            } label: {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .help(L10n.string("action.revealInFinder"))
            Text(Format.bytes(item.sizeBytes))
                .font(.system(size: 11.5))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(minWidth: 56, alignment: .trailing)
        }
        .padding(.vertical, 2)
    }

    private func reviewFooter(running: Bool) -> some View {
        let totalSelectedCount = apps.trashCandidates.count + apps.selectedLeftovers.count
        return HStack {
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
                Text(L10n.format("uninstall.review.confirm", Format.count(totalSelectedCount)))
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .disabled(running || apps.isScanningPlans || !apps.hasVerifiedTrashCandidates)
        }
        .padding(16)
    }

    private func badge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .medium))
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(color.opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
            .foregroundStyle(color)
    }

    private func confidenceColor(_ confidence: LeftoverConfidence) -> Color {
        switch confidence {
        case .high: .green
        case .medium: .blue
        case .low: .orange
        }
    }

    // MARK: Result

    private func result(_ report: TrashBatchReport) -> some View {
        let commandResults = apps.lastTCCResetResults + apps.lastCaskResults + apps.lastPkgForgetResults
        let hasFailure = !report.failed.isEmpty || commandResults.contains(where: { !$0.succeeded })
        return VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Label(
                    L10n.format(
                        "trash.result.title",
                        Format.count(report.succeeded.count + commandResults.filter(\.succeeded).count),
                        Format.bytes(report.freedBytes)
                    ),
                    systemImage: hasFailure ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"
                )
                .font(.system(size: 15, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(hasFailure ? Color.orange : Color.green)
                Text(L10n.string(hasFailure ? "trash.result.someFailed" : "trash.result.allDone"))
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
            List {
                if !report.items.isEmpty {
                    ForEach(report.items) { item in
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
                }
                if !commandResults.isEmpty {
                    Section(L10n.string("uninstall.result.commandsTitle")) {
                        ForEach(commandResults) { cmd in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Image(systemName: cmd.succeeded ? "checkmark.circle.fill" : "xmark.octagon.fill")
                                    .foregroundStyle(cmd.succeeded ? Color.green : Color.red)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(cmd.title).font(.system(size: 12.5, weight: .medium))
                                    Text(cmd.command)
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                    if let error = cmd.error {
                                        Text(error)
                                            .font(.system(size: 11))
                                            .foregroundStyle(.red)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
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
