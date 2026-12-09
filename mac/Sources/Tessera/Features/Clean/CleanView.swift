import AppKit
import SwiftUI

/// Primary «Clean» section: clear reclaimable summary, L1 safe-rebuildable and
/// L2 confirm-required groups, plus on-demand APFS clone-aware duplicate scan.
struct CleanView: View {
    let model: AppModel

    private var clean: CleanModel { model.clean }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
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
        .sheet(
            isPresented: Binding(
                get: { clean.isPresentingReview },
                set: { if !$0 { clean.dismissReview() } }
            )
        ) {
            CleanReviewSheet(clean: clean)
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 10) {
            Picker(
                L10n.string("clean.filter.title"),
                selection: Binding(get: { clean.filter }, set: { clean.filter = $0 })
            ) {
                ForEach(CleanSectionFilter.allCases) { item in
                    Text(item.title).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
            .fixedSize()

            if let root = clean.lastAnalyzedRoot {
                Text(displayRoot(root))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(root)
            }

            Spacer(minLength: 8)

            Button {
                clean.chooseFolder()
            } label: {
                Label(L10n.string("space.location.choose"), systemImage: "folder")
            }
            .buttonStyle(.borderless)
            .controlSize(.small)

            Button {
                clean.rescan()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .disabled(clean.isAnalyzing)
            .help(L10n.string("clean.action.rescan"))

            Button {
                SettingsOpener.open()
            } label: {
                Image(systemName: "gearshape")
            }
            .buttonStyle(.borderless)
            .help(L10n.string("settings.title"))
        }
        .padding(.horizontal, 14)
        .frame(height: 40)
    }

    // MARK: FDA Gate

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
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color.red.opacity(0.10))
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
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(Color.orange.opacity(0.08))
    }

    // MARK: Summary Hero Strip

    private var summaryStrip: some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(Format.bytes(clean.totalCheckedBytes))
                        .font(.system(size: 24, weight: .semibold))
                        .monospacedDigit()
                    Text(L10n.format("clean.summary.selectedCount", Format.count(clean.totalCheckedCount)))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                HStack(spacing: 8) {
                    metricPill(
                        symbol: "checkmark.shield.fill",
                        tint: .green,
                        text: L10n.format("clean.summary.safePill", Format.bytes(clean.l1TotalBytes))
                    )
                    metricPill(
                        symbol: "exclamationmark.circle",
                        tint: .orange,
                        text: L10n.format("clean.summary.confirmPill", Format.bytes(clean.l2TotalBytes))
                    )
                    if let summary = clean.report?.summary, summary.skippedActiveCount > 0 {
                        metricPill(
                            symbol: "lock.shield",
                            tint: .secondary,
                            text: L10n.format(
                                "clean.summary.protectedActive",
                                Format.count(summary.skippedActiveCount),
                                Format.bytes(summary.skippedActiveBytes)
                            )
                        )
                    }
                    if let trash = clean.report?.trash {
                        Button {
                            clean.openTrashInFinder()
                        } label: {
                            metricPill(
                                symbol: "trash",
                                tint: .secondary,
                                text: L10n.format("clean.summary.trashPill", Format.bytes(trash.allocatedBytes))
                            )
                        }
                        .buttonStyle(.plain)
                        .help(L10n.string("clean.trash.openHelp"))
                    }
                }
            }

            Spacer(minLength: 8)

            VStack(alignment: .trailing, spacing: 6) {
                Button {
                    clean.beginReview()
                } label: {
                    Label(L10n.string("clean.action.reviewAndTrash"), systemImage: "trash")
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .controlSize(.large)
                .disabled(!clean.canExecuteCleanup)

                HStack(spacing: 10) {
                    Button(L10n.string("clean.action.selectSafe")) {
                        clean.selectSafeDefaults()
                    }
                    .buttonStyle(.link)
                    .font(.system(size: 11))
                    .disabled(clean.isShowingCachedPreview || clean.exclusionStoreError != nil || (clean.report?.l1.isEmpty ?? true))

                    if clean.totalCheckedCount > 0 {
                        Button(L10n.string("clean.action.clearSelection")) {
                            clean.clearAllChecks()
                        }
                        .buttonStyle(.link)
                        .font(.system(size: 11))
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .background(.bar)
    }

    private func metricPill(symbol: String, tint: Color, text: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: symbol)
                .font(.system(size: 10.5))
                .foregroundStyle(tint)
            Text(text)
                .font(.system(size: 11))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 5))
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
                LazyVStack(alignment: .leading, spacing: 18) {
                    if clean.filter == .all || clean.filter == .safe {
                        tierSection(
                            title: L10n.string("clean.tier.safe.title"),
                            subtitle: L10n.string("clean.tier.safe.subtitle"),
                            symbol: "checkmark.shield.fill",
                            tint: .green,
                            groups: clean.l1Groups,
                            emptyText: L10n.string("clean.tier.safe.empty")
                        )
                    }
                    if clean.filter == .all || clean.filter == .confirm {
                        tierSection(
                            title: L10n.string("clean.tier.confirm.title"),
                            subtitle: L10n.string("clean.tier.confirm.subtitle"),
                            symbol: "exclamationmark.triangle.fill",
                            tint: .orange,
                            groups: clean.l2Groups,
                            emptyText: L10n.string("clean.tier.confirm.empty")
                        )
                    }
                    if clean.filter == .all || clean.filter == .duplicates {
                        duplicatesSection
                    }
                }
                .padding(16)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: Tier Section

    private func tierSection(
        title: String,
        subtitle: String,
        symbol: String,
        tint: Color,
        groups: [CleanRuleGroup],
        emptyText: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .foregroundStyle(tint)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.system(size: 13.5, weight: .semibold))
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(Format.bytes(groups.reduce(0) { $0 &+ $1.totalBytes }))
                    .font(.system(size: 12, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }

            if groups.isEmpty {
                Text(emptyText)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 8))
            } else {
                VStack(spacing: 6) {
                    ForEach(groups) { group in
                        groupCard(group)
                    }
                }
            }
        }
    }

    private func groupCard(_ group: CleanRuleGroup) -> some View {
        let expanded = clean.expandedGroupIDs.contains(group.id)
        let checkedInGroup = group.items.filter { clean.isChecked($0.path) }.count
        return VStack(spacing: 0) {
            HStack(spacing: 10) {
                Toggle(
                    "",
                    isOn: Binding(
                        get: { clean.groupCheckState(group) },
                        set: { _ in clean.toggleGroup(group) }
                    )
                )
                .labelsHidden()
                .toggleStyle(.checkbox)

                Button {
                    clean.toggleGroupExpanded(group.id)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.tertiary)
                            .frame(width: 12)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(group.ruleName)
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(.primary)
                                Text(L10n.format("clean.group.count", Format.count(group.items.count)))
                                    .font(.system(size: 10.5))
                                    .monospacedDigit()
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 4))
                                    .foregroundStyle(.secondary)
                                if checkedInGroup > 0 {
                                    Text(L10n.format("clean.group.checkedCount", Format.count(checkedInGroup)))
                                        .font(.system(size: 10.5))
                                        .monospacedDigit()
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                            Text(group.reason)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 8)
                        Text(Format.bytes(group.totalBytes))
                            .font(.system(size: 12.5, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(.primary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            if expanded {
                Divider()
                VStack(spacing: 0) {
                    ForEach(group.items) { item in
                        auditItemRow(item)
                        if item.id != group.items.last?.id {
                            Divider().padding(.leading, 40)
                        }
                    }
                }
            }
        }
        .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color.primary.opacity(0.08))
        )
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
                        set: { clean.setChecked(item.path, $0) }
                    )
                )
                .labelsHidden()
                .toggleStyle(.checkbox)
            } else {
                Image(systemName: item.isRunningApp ? "lock.fill" : "eye")
                    .font(.system(size: 11))
                    .foregroundStyle(item.isRunningApp ? Color.orange : Color.secondary)
                    .frame(width: 16)
                    .help(
                        item.isRunningApp
                            ? L10n.string("clean.runningCache.lockedHelp")
                            : L10n.string("clean.banner.cachedPreview")
                    )
            }

            Image(nsImage: NSWorkspace.shared.icon(forFile: item.path))
                .resizable()
                .frame(width: 20, height: 20)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(name)
                        .font(.system(size: 12.5, weight: .medium))
                        .lineLimit(1)
                    if let anchor = item.anchorEvidence {
                        badge(anchor, tint: .green)
                    }
                    if let installed = item.installedMatchName {
                        badge(L10n.format("clean.badge.installed", installed), tint: .green)
                    }
                    if let running = item.runningAppName {
                        badge(L10n.format("clean.badge.running", running), tint: .orange)
                    }
                    if let days = item.dormantDays, days > 0 {
                        Text(L10n.format("clean.badge.dormantDays", Format.count(days)))
                            .font(.system(size: 10))
                            .monospacedDigit()
                            .foregroundStyle(.tertiary)
                    }
                }
                Text(abbreviateHome(item.path))
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 8)

            Text(Format.bytes(item.bytes))
                .font(.system(size: 12))
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(isSelected ? Color.accentColor.opacity(0.14) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture {
            clean.selection = .audit(path: item.path)
            model.showsInspector = true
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
            HStack(spacing: 8) {
                Image(systemName: "doc.on.doc.fill")
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 1) {
                    Text(L10n.string("clean.dedup.title"))
                        .font(.system(size: 13.5, weight: .semibold))
                    Text(L10n.string("clean.dedup.subtitle"))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                switch clean.dedupPhase {
                case .idle, .cancelled, .failed:
                    Button(L10n.string("clean.dedup.start")) {
                        clean.startDedupScan()
                    }
                    .controlSize(.small)
                case .running:
                    Button(L10n.string("action.cancel")) {
                        clean.cancelDedupScan(resetReport: false)
                    }
                    .controlSize(.small)
                case .ready:
                    HStack(spacing: 8) {
                        if !(clean.dedupReport?.groups.isEmpty ?? true) {
                            Button(L10n.string("clean.dedup.selectCopies")) {
                                clean.checkRecommendedDuplicates()
                            }
                            .buttonStyle(.link)
                            .font(.system(size: 11.5))
                        }
                        if !clean.checkedDuplicatePaths.isEmpty {
                            Button(L10n.string("clean.dedup.clearCopies")) {
                                clean.clearDuplicateChecks()
                            }
                            .buttonStyle(.link)
                            .font(.system(size: 11.5))
                        }
                        Button(L10n.string("clean.dedup.rescan")) {
                            clean.startDedupScan()
                        }
                        .controlSize(.small)
                    }
                }
            }

            switch clean.dedupPhase {
            case .idle:
                HStack(spacing: 10) {
                    Image(systemName: "shield.lefthalf.filled.badge.checkmark")
                        .foregroundStyle(.secondary)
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
                .padding(14)
                .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 8))
            case .running(let progress):
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(dedupStageText(progress.stage))
                            .font(.system(size: 12, weight: .medium))
                        Spacer()
                        Text(
                            L10n.format(
                                "clean.dedup.progress",
                                Format.count(progress.candidatesProcessed),
                                Format.count(progress.candidatesTotal)
                            )
                        )
                        .font(.system(size: 11))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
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
                        .foregroundStyle(.secondary)
                    }
                }
                .padding(14)
                .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 8))
            case .cancelled:
                Text(L10n.string("clean.dedup.cancelled"))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 8))
            case .failed(let message):
                Text(message)
                    .font(.system(size: 12))
                    .foregroundStyle(.red)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.red.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
            case .ready:
                if let summary = clean.dedupSummary {
                    HStack(spacing: 10) {
                        Text(
                            L10n.format(
                                "clean.dedup.summary",
                                Format.count(clean.filteredDuplicateGroups.count),
                                Format.bytes(clean.duplicateReclaimableBytes)
                            )
                        )
                        .font(.system(size: 11.5, weight: .medium))
                        .monospacedDigit()
                        Spacer()
                        Text(
                            L10n.format(
                                "clean.dedup.ignoredStats",
                                Format.count(summary.ignoredCloneCount),
                                Format.count(summary.ignoredHardlinkCount)
                            )
                        )
                        .font(.system(size: 11))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
                }

                if clean.filteredDuplicateGroups.isEmpty {
                    Text(L10n.string("clean.dedup.empty"))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 8))
                } else {
                    VStack(spacing: 8) {
                        ForEach(Array(clean.filteredDuplicateGroups.enumerated()), id: \.element.digest) { _, group in
                            duplicateGroupCard(group)
                        }
                    }
                }
            }
        }
    }

    private func duplicateGroupCard(_ group: DedupAuditReport.Group) -> some View {
        let firstName = (group.entries.first?.file.path as NSString?)?.lastPathComponent ?? "—"
        let singleSize = group.entries.first?.file.allocSize ?? 0
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(firstName)
                    .font(.system(size: 12.5, weight: .semibold))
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
                .foregroundStyle(.secondary)
                Spacer()
                Text(L10n.format("clean.dedup.reclaimable", Format.bytes(group.reclaimableBytes)))
                    .font(.system(size: 11.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color.primary.opacity(0.03))

            Divider()

            ForEach(Array(group.entries.enumerated()), id: \.element.file.path) { index, entry in
                duplicateEntryRow(entry, index: index, in: group)
                if index < group.entries.count - 1 {
                    Divider().padding(.leading, 40)
                }
            }
        }
        .background(Color.primary.opacity(0.02), in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color.primary.opacity(0.08))
        )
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
                        set: { clean.setDuplicateChecked(path, in: group, $0) }
                    )
                )
                .labelsHidden()
                .toggleStyle(.checkbox)
            } else {
                Image(systemName: "lock.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(width: 16)
                    .help(L10n.string("clean.dedup.keepOneLocked"))
            }

            Image(nsImage: NSWorkspace.shared.icon(forFile: path))
                .resizable()
                .frame(width: 18, height: 18)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text((path as NSString).lastPathComponent)
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                    if isKeep {
                        badge(L10n.string("clean.dedup.keepOriginal"), tint: .green)
                    } else if !canCheck {
                        badge(L10n.string("clean.dedup.lastRemaining"), tint: .secondary)
                    }
                }
                Text(abbreviateHome(path))
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 8)

            Text(Format.dateTime(Date(timeIntervalSince1970: TimeInterval(entry.file.mtimeSeconds))))
                .font(.system(size: 10.5))
                .monospacedDigit()
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(isSelected ? Color.accentColor.opacity(0.14) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture {
            clean.selection = .duplicate(groupDigest: group.digest, path: path)
            model.showsInspector = true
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

    // MARK: Helpers

    private func badge(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .medium))
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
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

    private func displayRoot(_ path: String) -> String {
        if path == SpaceLocation.homePath { return "~" }
        return abbreviateHome(path)
    }
}
