import AppKit
import SwiftUI

/// Primary «Clean» section: direct single-page overview without redundant top tabs,
/// calm visual hierarchy, native grouped containers, progressive disclosure, and
/// smooth tactile micro-interactions.
struct CleanView: View {
    let model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var clean: CleanModel { model.clean }

    var body: some View {
        VStack(spacing: 0) {
            if clean.phase == .awaitingAccess {
                accessGate
            } else {
                if let storeError = clean.exclusionStoreError {
                    exclusionErrorBanner(storeError)
                    Divider()
                } else if clean.isShowingCachedPreview {
                    cachedPreviewBanner
                    Divider()
                }
                summaryStrip
                Divider()
                mainContent
            }
        }
        .animation(reduceMotion ? nil : TesseraMotion.snappy, value: clean.phase)
        .animation(reduceMotion ? nil : TesseraMotion.quick, value: clean.isShowingCachedPreview)
        .sheet(
            isPresented: Binding(
                get: { clean.isPresentingReview },
                set: { if !$0 { clean.dismissReview() } }
            )
        ) {
            CleanReviewSheet(clean: clean)
        }
    }

    // MARK: FDA Gate & Banners

    private var accessGate: some View {
        ScrollView {
            VStack(spacing: 0) {
                if clean.fullDiskAccess == nil {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(L10n.string("fda.checking"))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.top, 60)
                } else {
                    FullDiskAccessGuideCard(
                        system: model.system,
                        context: .clean,
                        onChooseFolder: { clean.chooseFolder() }
                    )
                    .frame(maxWidth: 600)
                    .padding(28)
                }
            }
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func exclusionErrorBanner(_ error: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.octagon.fill")
                .foregroundStyle(.red)
            Text(L10n.format("clean.banner.exclusionError", error))
                .font(.system(size: 11.5))
                .foregroundStyle(.primary)
                .lineLimit(2)
            Spacer(minLength: 8)
            Button(L10n.string("action.retry")) {
                Task { await clean.loadExclusionsIfNeeded(forceReload: true) }
            }
            .controlSize(.small)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color.red.opacity(0.08))
    }

    private var cachedPreviewBanner: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(L10n.string("clean.banner.cachedPreview"))
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Button(L10n.string("action.rescan")) {
                clean.rescan()
            }
            .buttonStyle(.link)
            .font(.system(size: 11.5))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
        .background(Color.orange.opacity(0.07))
    }

    // MARK: Calm Summary Strip (Single Focal Point + Lightweight Actions)

    private var summaryStrip: some View {
        let protectedCount = clean.report?.summary.skippedActiveCount ?? 0
        let protectedBytes = clean.report?.summary.skippedActiveBytes ?? 0
        let trashBytes = clean.report?.trash?.allocatedBytes ?? 0
        let hasSafeItems = !(clean.report?.l1.isEmpty ?? true)

        return HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(Format.bytes(clean.totalCheckedBytes))
                        .font(.system(size: 26, weight: .semibold))
                        .monospacedDigit()
                        .contentTransition(.numericText())
                        .animation(reduceMotion ? nil : TesseraMotion.snappy, value: clean.totalCheckedBytes)

                    Text(L10n.format("clean.summary.selectedCount", Format.count(clean.totalCheckedCount)))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .contentTransition(.numericText())
                        .animation(reduceMotion ? nil : TesseraMotion.snappy, value: clean.totalCheckedCount)
                }

                if protectedCount > 0 || trashBytes > 0 {
                    HStack(spacing: 6) {
                        if protectedCount > 0 {
                            Label(
                                L10n.format(
                                    "clean.summary.protectedActive",
                                    Format.count(protectedCount),
                                    Format.bytes(protectedBytes)
                                ),
                                systemImage: "lock.shield"
                            )
                            .font(.system(size: 11.5))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                        }
                        if protectedCount > 0 && trashBytes > 0 {
                            Text("·")
                                .font(.system(size: 11.5))
                                .foregroundStyle(.tertiary)
                        }
                        if trashBytes > 0 {
                            Button {
                                clean.openTrashInFinder()
                            } label: {
                                Text(L10n.format("clean.summary.trashPill", Format.bytes(trashBytes)))
                                    .font(.system(size: 11.5))
                                    .monospacedDigit()
                            }
                            .buttonStyle(.link)
                            .help(L10n.string("clean.trash.openHelp"))
                        }
                    }
                }
            }

            Spacer(minLength: 12)

            VStack(alignment: .trailing, spacing: 6) {
                HStack(spacing: 8) {
                    Button {
                        clean.chooseFolder()
                    } label: {
                        Image(systemName: "folder")
                            .font(.system(size: 12.5))
                            .foregroundStyle(.secondary)
                            .frame(width: 28, height: 28)
                            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }
                    .buttonStyle(TactileButtonStyle(pressedScale: 0.93))
                    .help(L10n.string("space.location.choose"))

                    Button {
                        clean.rescan()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 12.5))
                            .foregroundStyle(.secondary)
                            .frame(width: 28, height: 28)
                            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }
                    .buttonStyle(TactileButtonStyle(pressedScale: 0.93))
                    .disabled(clean.isAnalyzing)
                    .help(L10n.string("clean.action.rescan"))

                    Button {
                        clean.beginReview()
                    } label: {
                        Label(L10n.string("clean.action.reviewAndTrash"), systemImage: "trash")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .controlSize(.large)
                    .disabled(!clean.canExecuteCleanup)
                }

                if (hasSafeItems && clean.isPolicyReadyForSelection) || clean.totalCheckedCount > 0 {
                    HStack(spacing: 8) {
                        if hasSafeItems && clean.isPolicyReadyForSelection {
                            Button(L10n.string("clean.action.selectSafe")) {
                                animate { clean.selectSafeDefaults() }
                            }
                            .buttonStyle(TactileButtonStyle(pressedScale: 0.96))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        }
                        if hasSafeItems && clean.isPolicyReadyForSelection && clean.totalCheckedCount > 0 {
                            Text("·")
                                .font(.system(size: 11))
                                .foregroundStyle(.quaternary)
                        }
                        if clean.totalCheckedCount > 0 {
                            Button(L10n.string("clean.action.clearSelection")) {
                                animate { clean.clearAllChecks() }
                            }
                            .buttonStyle(TactileButtonStyle(pressedScale: 0.96))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .background(.bar)
    }

    // MARK: Main Content

    @ViewBuilder private var mainContent: some View {
        switch clean.phase {
        case .idle, .waitingForTree, .analyzing:
            VStack(spacing: 10) {
                ProgressView()
                Text(L10n.string(clean.phase == .waitingForTree ? "clean.status.scanningDisk" : "clean.status.analyzing"))
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                if let progress = model.space.progress, model.space.isScanning {
                    Text(
                        L10n.format(
                            "space.status.scanning",
                            Format.count(progress.files),
                            Format.bytes(progress.allocBytes),
                            Format.count(Int(model.space.filesPerSecond))
                        )
                    )
                    .font(.system(size: 11.5))
                    .monospacedDigit()
                    .foregroundStyle(.tertiary)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let message):
            ContentUnavailableView {
                Label(L10n.string("clean.error.title"), systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            } actions: {
                Button(L10n.string("action.retry")) { clean.rescan() }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .ready, .awaitingAccess:
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 22) {
                    tierSection(
                        title: L10n.string("clean.tier.safe.title"),
                        symbol: "checkmark.shield.fill",
                        tint: .green,
                        groups: clean.l1Groups,
                        emptyText: L10n.string("clean.tier.safe.empty")
                    )

                    tierSection(
                        title: L10n.string("clean.tier.confirm.title"),
                        symbol: "exclamationmark.triangle.fill",
                        tint: .orange,
                        groups: clean.l2Groups,
                        emptyText: L10n.string("clean.tier.confirm.empty")
                    )

                    duplicatesSection
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 18)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: Grouped Tier Section

    private func tierSection(
        title: String,
        symbol: String,
        tint: Color,
        groups: [CleanRuleGroup],
        emptyText: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.system(size: 12))
                    .foregroundStyle(tint)
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.primary)
                Spacer()
                if !groups.isEmpty {
                    Text(Format.bytes(groups.reduce(0) { $0 &+ $1.totalBytes }))
                        .font(.system(size: 12, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 4)

            if groups.isEmpty {
                Text(emptyText)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(groupedContainerBackground)
                    .overlay(groupedContainerBorder)
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(groups) { group in
                        groupRow(group)
                        if group.id != groups.last?.id {
                            Divider().padding(.leading, 40)
                        }
                    }
                }
                .background(groupedContainerBackground)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(groupedContainerBorder)
            }
        }
    }

    private func groupRow(_ group: CleanRuleGroup) -> some View {
        let expanded = clean.expandedGroupIDs.contains(group.id)
        let checkedInGroup = group.items.reduce(0) { $0 + (clean.isChecked($1.path) ? 1 : 0) }
        let metaText: String = {
            if checkedInGroup > 0 && checkedInGroup < group.items.count {
                return L10n.format(
                    "clean.group.checkedOfTotal",
                    Format.count(checkedInGroup),
                    Format.count(group.items.count)
                )
            }
            return L10n.format("clean.group.count", Format.count(group.items.count))
        }()

        return VStack(spacing: 0) {
            HStack(spacing: 10) {
                Toggle(
                    "",
                    isOn: Binding(
                        get: { clean.groupCheckState(group) },
                        set: { _ in animate { clean.toggleGroup(group) } }
                    )
                )
                .labelsHidden()
                .toggleStyle(.checkbox)

                Button {
                    animate { clean.toggleGroupExpanded(group.id) }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.tertiary)
                            .frame(width: 12)
                            .rotationEffect(.degrees(expanded ? 90 : 0))
                            .animation(reduceMotion ? nil : TesseraMotion.snappy, value: expanded)

                        Text(group.ruleName)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        Text(metaText)
                            .font(.system(size: 11.5))
                            .monospacedDigit()
                            .foregroundStyle(checkedInGroup > 0 && checkedInGroup < group.items.count ? Color.accentColor : Color.secondary)
                            .lineLimit(1)

                        Spacer(minLength: 12)

                        Text(Format.bytes(group.totalBytes))
                            .font(.system(size: 13, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(.primary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(TactileButtonStyle(pressedScale: 0.992, pressedOpacity: 0.78))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            if expanded {
                let limit = clean.visibleItemLimit(for: group.id)
                let visibleItems = group.items.prefix(limit)
                let remainingCount = max(0, group.items.count - visibleItems.count)

                Divider().padding(.leading, 14)
                LazyVStack(spacing: 0) {
                    ForEach(visibleItems) { item in
                        auditItemRow(item)
                        if item.id != visibleItems.last?.id || remainingCount > 0 {
                            Divider().padding(.leading, 52)
                        }
                    }
                    if remainingCount > 0 {
                        Button {
                            animate { clean.showMoreItems(for: group.id) }
                        } label: {
                            HStack {
                                Text(L10n.format("clean.group.showMore", Format.count(remainingCount)))
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(Color.accentColor)
                                Spacer()
                            }
                            .padding(.leading, 52)
                            .padding(.trailing, 14)
                            .padding(.vertical, 8)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(TactileButtonStyle(pressedScale: 0.99))
                    }
                }
                .background(Color.primary.opacity(0.018))
                .transition(.opacity)
            }
        }
    }

    private func auditItemRow(_ item: CleanAuditItem) -> some View {
        let isSelected = clean.selection == .audit(path: item.path)
        let name = (item.path as NSString).lastPathComponent
        return HStack(spacing: 10) {
            if clean.canCheck(item) {
                Toggle(
                    "",
                    isOn: Binding(
                        get: { clean.isChecked(item.path) },
                        set: { value in animate { clean.setChecked(item.path, value) } }
                    )
                )
                .labelsHidden()
                .toggleStyle(.checkbox)
            } else {
                Image(systemName: item.isRunningApp ? "lock.fill" : "eye")
                    .font(.system(size: 10.5))
                    .foregroundStyle(item.isRunningApp ? Color.orange : Color.secondary)
                    .frame(width: 14)
                    .help(
                        item.isRunningApp
                            ? L10n.string("clean.runningCache.lockedHelp")
                            : L10n.string("clean.banner.cachedPreview")
                    )
            }

            Image(nsImage: clean.cachedIcon(forPath: item.path, isDirectory: item.fileIdentity.isDirectory))
                .resizable()
                .frame(width: 16, height: 16)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(name)
                        .font(.system(size: 12.5))
                        .lineLimit(1)
                    if let running = item.runningAppName {
                        badge(L10n.format("clean.badge.running", running), tint: .orange)
                    } else if let anchor = item.anchorEvidence {
                        badge(anchor, tint: .green)
                    } else if let installed = item.installedMatchName {
                        badge(L10n.format("clean.badge.installed", installed), tint: .green)
                    }
                    if let days = item.dormantDays, days > 0 {
                        Text(L10n.format("clean.badge.dormantDays", Format.count(days)))
                            .font(.system(size: 10.5))
                            .monospacedDigit()
                            .foregroundStyle(.tertiary)
                    }
                }
                Text(abbreviateHome(item.path))
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 12)

            Text(Format.bytes(item.bytes))
                .font(.system(size: 12))
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .padding(.leading, 26)
        .padding(.trailing, 14)
        .padding(.vertical, 7)
        .background(isSelected ? Color.accentColor.opacity(0.12) : Color.clear)
        .animation(reduceMotion ? nil : TesseraMotion.quick, value: isSelected)
        .contentShape(Rectangle())
        .onTapGesture {
            animate {
                clean.selection = .audit(path: item.path)
                model.showsInspector = true
            }
        }
        .contextMenu {
            Button(L10n.string("action.quickLook")) { clean.quickLook(path: item.path) }
            Button(L10n.string("action.revealInFinder")) { FinderService.reveal(item.path) }
            Button(L10n.string("clean.action.showInSpace")) { model.showInSpace(path: item.path) }
            Button(L10n.string("action.copyPath")) { FinderService.copyPath(item.path) }
            Divider()
            Button(L10n.string("clean.action.excludeForever")) { clean.addExclusion(path: item.path) }
        }
    }

    // MARK: APFS Duplicate Section

    private var duplicatesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "doc.on.doc")
                    .font(.system(size: 12))
                    .foregroundStyle(Color.accentColor)
                Text(L10n.string("clean.dedup.title"))
                    .font(.system(size: 12.5, weight: .semibold))
                Spacer()
                switch clean.dedupPhase {
                case .idle, .cancelled, .failed:
                    Button(L10n.string("clean.dedup.start")) {
                        animate { clean.startDedupScan() }
                    }
                    .controlSize(.small)
                case .running:
                    Button(L10n.string("action.cancel")) {
                        animate { clean.cancelDedupScan(resetReport: false) }
                    }
                    .controlSize(.small)
                case .ready:
                    HStack(spacing: 10) {
                        if !(clean.dedupReport?.groups.isEmpty ?? true) {
                            Button(L10n.string("clean.dedup.selectCopies")) {
                                animate { clean.checkRecommendedDuplicates() }
                            }
                            .buttonStyle(TactileButtonStyle(pressedScale: 0.96))
                            .font(.system(size: 11.5))
                            .foregroundStyle(Color.accentColor)
                        }
                        if !clean.checkedDuplicatePaths.isEmpty {
                            Button(L10n.string("clean.dedup.clearCopies")) {
                                animate { clean.clearDuplicateChecks() }
                            }
                            .buttonStyle(TactileButtonStyle(pressedScale: 0.96))
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                        }
                        Button(L10n.string("clean.dedup.rescan")) {
                            animate { clean.startDedupScan() }
                        }
                        .controlSize(.small)
                    }
                }
            }
            .padding(.horizontal, 4)

            switch clean.dedupPhase {
            case .idle:
                HStack(spacing: 10) {
                    Text(
                        L10n.format(
                            "clean.dedup.idleHint",
                            Format.count(clean.exclusions.preferences.duplicateMinMB)
                        )
                    )
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .background(groupedContainerBackground)
                .overlay(groupedContainerBorder)

            case .running(let progress):
                dedupRunningCard(progress)

            case .cancelled:
                Text(L10n.string("clean.dedup.cancelled"))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(groupedContainerBackground)
                    .overlay(groupedContainerBorder)

            case .failed(let message):
                Text(message)
                    .font(.system(size: 12))
                    .foregroundStyle(.red)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.red.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Color.red.opacity(0.2))
                    )

            case .ready:
                let duplicateGroups = clean.filteredDuplicateGroups
                if duplicateGroups.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(L10n.string("clean.dedup.empty"))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                        if let summary = clean.dedupSummary,
                            summary.ignoredCloneCount > 0 || summary.ignoredHardlinkCount > 0
                        {
                            Text(
                                L10n.format(
                                    "clean.dedup.ignoredStats",
                                    Format.count(summary.ignoredCloneCount),
                                    Format.count(summary.ignoredHardlinkCount)
                                )
                            )
                            .font(.system(size: 11))
                            .monospacedDigit()
                            .foregroundStyle(.tertiary)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(groupedContainerBackground)
                    .overlay(groupedContainerBorder)
                } else {
                    VStack(spacing: 0) {
                        if let summary = clean.dedupSummary {
                            HStack(spacing: 10) {
                                Text(
                                    L10n.format(
                                        "clean.dedup.summary",
                                        Format.count(duplicateGroups.count),
                                        Format.bytes(clean.duplicateReclaimableBytes)
                                    )
                                )
                                .font(.system(size: 11.5, weight: .medium))
                                .monospacedDigit()
                                Spacer()
                                if summary.ignoredCloneCount > 0 || summary.ignoredHardlinkCount > 0 {
                                    Text(
                                        L10n.format(
                                            "clean.dedup.ignoredStats",
                                            Format.count(summary.ignoredCloneCount),
                                            Format.count(summary.ignoredHardlinkCount)
                                        )
                                    )
                                    .font(.system(size: 11))
                                    .monospacedDigit()
                                    .foregroundStyle(.tertiary)
                                }
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 9)
                            .background(Color.primary.opacity(0.02))
                            Divider()
                        }

                        LazyVStack(spacing: 0) {
                            ForEach(Array(duplicateGroups.enumerated()), id: \.element.digest) { idx, group in
                                duplicateGroupSection(group)
                                if idx < duplicateGroups.count - 1 {
                                    Divider()
                                }
                            }
                        }
                    }
                    .background(groupedContainerBackground)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(groupedContainerBorder)
                }
            }
        }
    }

    private func dedupRunningCard(_ progress: CoreDedupProgress) -> some View {
        let fraction: Double? = {
            if progress.stage == .hashing && progress.bytesTotal > 0 {
                return min(1.0, max(0.0, Double(progress.bytesProcessed) / Double(progress.bytesTotal)))
            }
            if progress.candidatesTotal > 0 {
                return min(1.0, max(0.0, Double(progress.candidatesProcessed) / Double(progress.candidatesTotal)))
            }
            return nil
        }()

        let progressLabel: String = {
            if progress.stage == .hashing && progress.bytesTotal > 0 {
                return L10n.format(
                    "clean.dedup.progressBytes",
                    Format.bytes(progress.bytesProcessed),
                    Format.bytes(progress.bytesTotal),
                    Format.count(progress.candidatesProcessed),
                    Format.count(progress.candidatesTotal)
                )
            }
            if progress.candidatesTotal > 0 {
                return L10n.format(
                    "clean.dedup.progress",
                    Format.count(progress.candidatesProcessed),
                    Format.count(progress.candidatesTotal)
                )
            }
            return ""
        }()

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(dedupStageText(progress.stage))
                    .font(.system(size: 12, weight: .medium))
                Spacer(minLength: 8)
                if !progressLabel.isEmpty {
                    Text(progressLabel)
                        .font(.system(size: 11.5))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }

            if let fraction {
                ProgressView(value: fraction)
                    .progressViewStyle(.linear)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: fraction)
            } else {
                ProgressView()
                    .progressViewStyle(.linear)
            }

            if progress.ignoredCloneCount > 0 || progress.ignoredHardlinkCount > 0 {
                Text(
                    L10n.format(
                        "clean.dedup.ignoredStats",
                        Format.count(progress.ignoredCloneCount),
                        Format.count(progress.ignoredHardlinkCount)
                    )
                )
                .font(.system(size: 11))
                .monospacedDigit()
                .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(groupedContainerBackground)
        .overlay(groupedContainerBorder)
    }

    private func duplicateGroupSection(_ group: DedupAuditReport.Group) -> some View {
        let firstName = (group.entries.first?.file.path as NSString?)?.lastPathComponent ?? "—"
        let singleSize = group.entries.first?.file.allocSize ?? 0
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(firstName)
                    .font(.system(size: 12.5, weight: .medium))
                    .lineLimit(1)
                Text(
                    L10n.format(
                        "clean.dedup.groupMeta",
                        Format.count(group.entries.count),
                        Format.bytes(singleSize)
                    )
                )
                .font(.system(size: 11))
                .monospacedDigit()
                .foregroundStyle(.tertiary)
                Spacer()
                Text(L10n.format("clean.dedup.reclaimable", Format.bytes(group.reclaimableBytes)))
                    .font(.system(size: 11.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Color.primary.opacity(0.018))

            Divider().padding(.leading, 14)

            ForEach(Array(group.entries.enumerated()), id: \.element.file.path) { index, entry in
                duplicateEntryRow(entry, index: index, in: group)
                if index < group.entries.count - 1 {
                    Divider().padding(.leading, 44)
                }
            }
        }
    }

    private func duplicateEntryRow(_ entry: DedupAuditReport.Entry, index: Int, in group: DedupAuditReport.Group) -> some View {
        let path = entry.file.path
        let isKeep = index == group.recommendedKeepIndex
        let canCheck = clean.canCheckDuplicate(path: path, in: group)
        let isChecked = clean.isDuplicateChecked(path)
        let isSelected = clean.selection == .duplicate(groupDigest: group.digest, path: path)

        return HStack(spacing: 10) {
            if canCheck {
                Toggle(
                    "",
                    isOn: Binding(
                        get: { isChecked },
                        set: { value in animate { clean.setDuplicateChecked(path, in: group, value) } }
                    )
                )
                .labelsHidden()
                .toggleStyle(.checkbox)
            } else {
                Image(systemName: "lock.fill")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
                    .frame(width: 14)
                    .help(L10n.string("clean.dedup.keepOneLocked"))
            }

            Image(nsImage: clean.cachedIcon(forPath: path, isDirectory: false))
                .resizable()
                .frame(width: 16, height: 16)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text((path as NSString).lastPathComponent)
                        .font(.system(size: 12))
                        .lineLimit(1)
                    if isKeep {
                        badge(L10n.string("clean.dedup.keepOriginal"), tint: .green)
                    } else if !canCheck {
                        badge(L10n.string("clean.dedup.lastRemaining"), tint: .secondary)
                    }
                }
                Text(abbreviateHome(path))
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 12)

            Text(Format.dateTime(Date(timeIntervalSince1970: TimeInterval(entry.file.mtimeSeconds))))
                .font(.system(size: 10.5))
                .monospacedDigit()
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(isSelected ? Color.accentColor.opacity(0.12) : Color.clear)
        .animation(reduceMotion ? nil : TesseraMotion.quick, value: isSelected)
        .contentShape(Rectangle())
        .onTapGesture {
            animate {
                clean.selection = .duplicate(groupDigest: group.digest, path: path)
                model.showsInspector = true
            }
        }
        .contextMenu {
            Button(L10n.string("action.quickLook")) { clean.quickLook(path: path) }
            Button(L10n.string("action.revealInFinder")) { FinderService.reveal(path) }
            Button(L10n.string("clean.action.showInSpace")) { model.showInSpace(path: path) }
            Button(L10n.string("action.copyPath")) { FinderService.copyPath(path) }
            Divider()
            Button(L10n.string("clean.action.excludeForever")) { clean.addExclusion(path: path) }
        }
    }

    // MARK: Styling & Helpers

    private func animate(_ body: () -> Void) {
        if reduceMotion {
            body()
        } else {
            withAnimation(TesseraMotion.snappy, body)
        }
    }

    private var groupedContainerBackground: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(Color(nsColor: .controlBackgroundColor))
    }

    private var groupedContainerBorder: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
    }

    private func badge(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .medium))
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(tint.opacity(0.13), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            .foregroundStyle(tint)
    }

    private func dedupStageText(_ stage: CoreDedupProgress.Stage) -> String {
        switch stage {
        case .filtering: L10n.string("clean.dedup.stage.filtering")
        case .grouping: L10n.string("clean.dedup.stage.grouping")
        case .cloneCheck: L10n.string("clean.dedup.stage.cloneCheck")
        case .sampling: L10n.string("clean.dedup.stage.sampling")
        case .hashing: L10n.string("clean.dedup.stage.hashing")
        case .done: L10n.string("clean.dedup.stage.done")
        }
    }

    private func abbreviateHome(_ path: String) -> String {
        let home = SpaceLocation.homePath
        if path == home { return "~" }
        if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
        return path
    }
}
