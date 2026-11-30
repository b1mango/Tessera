import AppKit
import SwiftUI

// MARK: - Orphans Tab

struct OrphansTabView: View {
    let model: AppModel

    private var maintenance: AppsMaintenanceModel { model.maintenance }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if maintenance.orphanReport.skippedProtectedLocations {
                fdaBanner
                Divider()
            }
            ZStack {
                contentList
                overlay
            }
            if !maintenance.checkedOrphanPaths.isEmpty {
                Divider()
                batchBar
            }
            Divider()
            statusBar
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Picker(
                L10n.string("orphans.sort.title"),
                selection: Binding(get: { maintenance.orphanSort }, set: { maintenance.orphanSort = $0 })
            ) {
                ForEach(OrphanSort.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()

            Spacer(minLength: 8)

            Button {
                maintenance.checkAllVisibleOrphans()
            } label: {
                Label(L10n.string("apps.check.all"), systemImage: "checklist.checked")
            }
            .buttonStyle(.borderless)
            .disabled(maintenance.trashableVisibleOrphanCount == 0)

            if !maintenance.checkedOrphanPaths.isEmpty {
                Button(L10n.string("apps.check.none")) { maintenance.uncheckAllOrphans() }
                    .buttonStyle(.borderless)
            }

            Button {
                maintenance.scanOrphans()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .disabled(maintenance.isScanningOrphans)
            .help(L10n.string("orphans.rescan"))
        }
        .padding(.horizontal, 14)
        .frame(height: 40)
    }

    private var fdaBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "lock.shield")
                .foregroundStyle(.orange)
            Text(L10n.string("orphans.fdaBanner"))
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .lineLimit(2)
            Spacer(minLength: 8)
            Button(L10n.string("fda.open")) {
                SystemStatusService.openFullDiskAccessSettings()
            }
            .buttonStyle(.link)
            .font(.system(size: 11.5))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.08))
    }

    private var contentList: some View {
        List(
            maintenance.visibleOrphans,
            selection: Binding(get: { maintenance.selectedOrphanID }, set: { maintenance.selectedOrphanID = $0 })
        ) { item in
            orphanRow(item)
                .tag(item.id)
        }
        .listStyle(.inset)
    }

    private func orphanRow(_ item: OrphanItem) -> some View {
        HStack(alignment: .center, spacing: 10) {
            if maintenance.canCheckOrphan(item) {
                Toggle(
                    "",
                    isOn: Binding(
                        get: { maintenance.isOrphanChecked(item) },
                        set: { maintenance.setOrphanChecked(item, $0) }
                    )
                )
                .labelsHidden()
                .toggleStyle(.checkbox)
            } else {
                Image(systemName: "eye")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .frame(width: 16)
                    .help(L10n.string("orphans.readonlyHelp"))
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(item.name)
                        .font(.system(size: 12.5, weight: .medium))
                        .lineLimit(1)
                    maintenanceBadge(item.kind.title, color: .secondary)
                    if !maintenance.canCheckOrphan(item) {
                        maintenanceBadge(L10n.string("orphans.readonlyBadge"), color: .blue)
                    } else if item.requiresAdmin {
                        maintenanceBadge(L10n.string("space.trash.review.elevationBadge"), color: .orange)
                    }
                }
                Text(item.reasonText)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text(item.path)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 8)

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
                .font(.system(size: 12))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(minWidth: 64, alignment: .trailing)
        }
        .padding(.vertical, 3)
        .contextMenu {
            Button(L10n.string("action.revealInFinder")) { FinderService.reveal(item.path) }
            Button(L10n.string("action.showInSpace")) { model.showInSpace(path: item.path) }
            if maintenance.canCheckOrphan(item) {
                Divider()
                Button(L10n.string("apps.batch.trash"), role: .destructive) {
                    maintenance.beginOrphanTrashReview(for: [item])
                }
            }
        }
    }

    @ViewBuilder private var overlay: some View {
        if maintenance.isScanningOrphans && maintenance.orphanReport.items.isEmpty {
            VStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text(L10n.string("orphans.scanning"))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
        } else if maintenance.hasScannedOrphans && maintenance.orphanReport.items.isEmpty {
            ContentUnavailableView(
                L10n.string("orphans.empty.title"),
                systemImage: "checkmark.seal",
                description: Text(L10n.string("orphans.empty.message"))
            )
        } else if !maintenance.orphanReport.items.isEmpty && maintenance.visibleOrphans.isEmpty {
            ContentUnavailableView(
                L10n.string("apps.empty.title"),
                systemImage: "magnifyingglass",
                description: Text(L10n.string("apps.empty.message"))
            )
        }
    }

    private var batchBar: some View {
        HStack(spacing: 12) {
            Image(systemName: "checkmark.square.fill")
                .foregroundStyle(Color.accentColor)
            Text(
                L10n.format(
                    "apps.batch.summary",
                    Format.count(maintenance.checkedOrphanPaths.count),
                    Format.bytes(maintenance.checkedOrphansBytes)
                )
            )
            .font(.system(size: 12, weight: .medium))
            .monospacedDigit()
            Spacer(minLength: 8)
            Button(L10n.string("apps.batch.clear")) { maintenance.uncheckAllOrphans() }
                .buttonStyle(.borderless)
            Button(role: .destructive) {
                maintenance.beginOrphanTrashReview()
            } label: {
                Label(L10n.string("apps.batch.trash"), systemImage: "trash")
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
        }
        .controlSize(.small)
        .padding(.horizontal, 14)
        .frame(height: 38)
        .background(Color.accentColor.opacity(0.06))
    }

    private var statusBar: some View {
        let shown = maintenance.visibleOrphans
        let shownBytes = shown.reduce(0) { $0 &+ $1.sizeBytes }
        return HStack(spacing: 14) {
            Text(
                L10n.format(
                    "orphans.status.shown",
                    Format.count(shown.count),
                    Format.count(maintenance.orphanReport.items.count)
                )
            )
            Text(L10n.format("apps.status.size", Format.bytes(shownBytes)))
            Spacer(minLength: 8)
            Text(L10n.string("orphans.status.defaultUnchecked"))
            if maintenance.isScanningOrphans && !maintenance.orphanReport.items.isEmpty {
                ProgressView().controlSize(.mini)
            }
        }
        .font(.system(size: 11))
        .monospacedDigit()
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .padding(.horizontal, 14)
        .frame(height: 26)
    }
}

// MARK: - Startup Items Tab

struct StartupItemsTabView: View {
    let model: AppModel

    private var maintenance: AppsMaintenanceModel { model.maintenance }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ZStack {
                contentList
                overlay
            }
            if !maintenance.checkedStartupIDs.isEmpty {
                Divider()
                batchBar
            }
            Divider()
            statusBar
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Picker(
                L10n.string("startup.filter.title"),
                selection: Binding(
                    get: { maintenance.startupCategoryFilter },
                    set: { maintenance.startupCategoryFilter = $0 }
                )
            ) {
                ForEach(StartupCategoryFilter.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .fixedSize()

            Toggle(
                L10n.string("startup.filter.brokenOnly"),
                isOn: Binding(get: { maintenance.startupBrokenOnly }, set: { maintenance.startupBrokenOnly = $0 })
            )
            .toggleStyle(.checkbox)
            .controlSize(.small)

            Spacer(minLength: 8)

            if maintenance.trashableVisibleBrokenStartupCount > 0 {
                Button {
                    maintenance.checkAllVisibleBrokenStartup()
                } label: {
                    Label(L10n.string("startup.check.broken"), systemImage: "checklist.checked")
                }
                .buttonStyle(.borderless)
            }
            if !maintenance.checkedStartupIDs.isEmpty {
                Button(L10n.string("apps.check.none")) { maintenance.uncheckAllStartup() }
                    .buttonStyle(.borderless)
            }

            Button {
                StartupItemsService.openLoginItemsSettings()
            } label: {
                Label(L10n.string("startup.action.openSettings"), systemImage: "gearshape")
            }
            .buttonStyle(.borderless)
            .help(L10n.string("startup.action.openSettingsHelp"))

            Button {
                maintenance.scanStartupItems()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .disabled(maintenance.isScanningStartup)
            .help(L10n.string("startup.rescan"))
        }
        .padding(.horizontal, 14)
        .frame(height: 40)
    }

    private var contentList: some View {
        List(
            maintenance.visibleStartupItems,
            selection: Binding(get: { maintenance.selectedStartupID }, set: { maintenance.selectedStartupID = $0 })
        ) { item in
            startupRow(item)
                .tag(item.id)
        }
        .listStyle(.inset)
    }

    private func startupRow(_ item: StartupItem) -> some View {
        HStack(alignment: .center, spacing: 10) {
            if maintenance.canCheckStartup(item) {
                Toggle(
                    "",
                    isOn: Binding(
                        get: { maintenance.isStartupChecked(item) },
                        set: { maintenance.setStartupChecked(item, $0) }
                    )
                )
                .labelsHidden()
                .toggleStyle(.checkbox)
            } else {
                Image(systemName: item.category == .systemExtension || item.category == .loginItem ? "gearshape" : "lock.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .frame(width: 16)
                    .help(L10n.string("startup.readonlyHelp"))
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(item.name)
                        .font(.system(size: 12.5, weight: .medium))
                        .lineLimit(1)
                    maintenanceBadge(item.health.title, color: startupHealthColor(item.health))
                    maintenanceBadge(item.category.title, color: .secondary)
                    if item.isApple {
                        maintenanceBadge("Apple", color: .secondary)
                    } else if item.requiresAdmin && item.canTrash {
                        maintenanceBadge(L10n.string("space.trash.review.elevationBadge"), color: .orange)
                    }
                }
                Text(item.reasonText)
                    .font(.system(size: 11))
                    .foregroundStyle(item.health == .broken ? .orange : .secondary)
                    .lineLimit(1)
                Text(item.executablePath ?? item.path)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 8)

            if let revealPath = maintenance.revealablePath(for: item) {
                Button {
                    FinderService.reveal(revealPath)
                } label: {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help(L10n.string("action.revealInFinder"))
            }

            if item.sizeBytes > 0 {
                Text(Format.bytes(item.sizeBytes))
                    .font(.system(size: 11.5))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 56, alignment: .trailing)
            }
        }
        .padding(.vertical, 3)
        .contextMenu {
            if let revealPath = maintenance.revealablePath(for: item) {
                Button(L10n.string("action.revealInFinder")) { FinderService.reveal(revealPath) }
            }
            if item.category == .loginItem || item.category == .systemExtension {
                Button(L10n.string("startup.action.openSettingsFull")) {
                    StartupItemsService.openLoginItemsSettings()
                }
            }
            if maintenance.canCheckStartup(item) {
                Divider()
                Button(L10n.string("apps.batch.trash"), role: .destructive) {
                    maintenance.beginStartupTrashReview(for: [item])
                }
            }
        }
    }

    @ViewBuilder private var overlay: some View {
        if maintenance.isScanningStartup && maintenance.startupItems.isEmpty {
            VStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text(L10n.string("startup.scanning"))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
        } else if maintenance.hasScannedStartup && maintenance.startupItems.isEmpty {
            ContentUnavailableView(
                L10n.string("startup.empty.title"),
                systemImage: "bolt.slash",
                description: Text(L10n.string("startup.empty.message"))
            )
        } else if !maintenance.startupItems.isEmpty && maintenance.visibleStartupItems.isEmpty {
            ContentUnavailableView(
                L10n.string("apps.empty.title"),
                systemImage: "magnifyingglass",
                description: Text(L10n.string("apps.empty.message"))
            )
        }
    }

    private var batchBar: some View {
        HStack(spacing: 12) {
            Image(systemName: "checkmark.square.fill")
                .foregroundStyle(Color.accentColor)
            Text(
                L10n.format(
                    "apps.batch.summary",
                    Format.count(maintenance.checkedStartupIDs.count),
                    Format.bytes(maintenance.checkedStartupBytes)
                )
            )
            .font(.system(size: 12, weight: .medium))
            .monospacedDigit()
            Spacer(minLength: 8)
            Button(L10n.string("apps.batch.clear")) { maintenance.uncheckAllStartup() }
                .buttonStyle(.borderless)
            Button(role: .destructive) {
                maintenance.beginStartupTrashReview()
            } label: {
                Label(L10n.string("apps.batch.trash"), systemImage: "trash")
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
        }
        .controlSize(.small)
        .padding(.horizontal, 14)
        .frame(height: 38)
        .background(Color.accentColor.opacity(0.06))
    }

    private var statusBar: some View {
        let broken = maintenance.brokenStartupCount
        return HStack(spacing: 14) {
            Text(
                L10n.format(
                    "startup.status.shown",
                    Format.count(maintenance.visibleStartupItems.count),
                    Format.count(maintenance.startupItems.count)
                )
            )
            Text(L10n.format("startup.status.broken", Format.count(broken)))
                .foregroundStyle(broken > 0 ? Color.orange : Color.secondary)
            Spacer(minLength: 8)
            if maintenance.isScanningStartup && !maintenance.startupItems.isEmpty {
                ProgressView().controlSize(.mini)
            }
        }
        .font(.system(size: 11))
        .monospacedDigit()
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .padding(.horizontal, 14)
        .frame(height: 26)
    }
}

// MARK: - Inspectors

struct OrphanInspectorView: View {
    let model: AppModel

    var body: some View {
        if let item = model.maintenance.selectedOrphan {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.name)
                            .font(.system(size: 15, weight: .semibold))
                            .lineLimit(2)
                        Text(item.kind.title)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                    inspectorRow("orphans.inspector.size", Format.bytes(item.sizeBytes), mono: true)
                    inspectorRow("orphans.inspector.identifier", item.identifier, mono: true)
                    inspectorRow("apps.column.modifiedDate", Format.dateTime(item.modifiedDate), mono: true)
                    if item.requiresAdmin {
                        inspectorRow("orphans.inspector.permission", L10n.string("space.trash.review.elevationBadge"))
                    }
                }
                Section(L10n.string("orphans.inspector.reason")) {
                    Text(item.reasonText)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Section(L10n.string("orphans.inspector.location")) {
                    Text(item.path)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                        .lineLimit(5)
                    HStack {
                        Button(L10n.string("action.revealInFinder")) { FinderService.reveal(item.path) }
                        Button(L10n.string("action.showInSpace")) { model.showInSpace(path: item.path) }
                    }
                    .controlSize(.small)
                    if model.maintenance.canCheckOrphan(item) {
                        Button(role: .destructive) {
                            model.maintenance.beginOrphanTrashReview(for: [item])
                        } label: {
                            Label(L10n.string("apps.batch.trash"), systemImage: "trash")
                        }
                        .controlSize(.small)
                    }
                }
            }
            .formStyle(.grouped)
        } else {
            ContentUnavailableView(
                L10n.string("orphans.inspector.empty"),
                systemImage: "doc.badge.ellipsis",
                description: Text(L10n.string("orphans.inspector.emptyHint"))
            )
        }
    }
}

struct StartupInspectorView: View {
    let model: AppModel

    var body: some View {
        if let item = model.maintenance.selectedStartupItem {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.name)
                            .font(.system(size: 15, weight: .semibold))
                            .lineLimit(2)
                        HStack(spacing: 6) {
                            maintenanceBadge(item.health.title, color: startupHealthColor(item.health))
                            maintenanceBadge(item.category.title, color: .secondary)
                        }
                    }
                    .padding(.vertical, 4)
                    inspectorRow("startup.inspector.label", item.label, mono: true)
                    if let owner = item.owningAppName {
                        inspectorRow("startup.inspector.owningApp", owner)
                    }
                    if item.category == .userLaunchAgent || item.category == .systemLaunchAgent
                        || item.category == .systemLaunchDaemon
                    {
                        inspectorRow("startup.inspector.runAtLoad", L10n.string(item.runAtLoad ? "common.yes" : "common.no"))
                        inspectorRow("startup.inspector.keepAlive", L10n.string(item.keepAlive ? "common.yes" : "common.no"))
                    }
                    if item.sizeBytes > 0 {
                        inspectorRow("orphans.inspector.size", Format.bytes(item.sizeBytes), mono: true)
                    }
                }
                Section(L10n.string("startup.inspector.diagnosis")) {
                    Text(item.reasonText)
                        .font(.system(size: 12))
                        .foregroundStyle(item.health == .broken ? .orange : .secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let executable = item.executablePath {
                    Section(L10n.string("startup.inspector.executable")) {
                        Text(executable)
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                            .lineLimit(4)
                    }
                }
                if !item.programArguments.isEmpty {
                    Section(L10n.string("startup.inspector.arguments")) {
                        Text(item.programArguments.joined(separator: " "))
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                            .lineLimit(6)
                    }
                }
                Section(L10n.string("startup.inspector.configPath")) {
                    Text(item.path)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                        .lineLimit(5)
                    HStack {
                        if let revealPath = model.maintenance.revealablePath(for: item) {
                            Button(L10n.string("action.revealInFinder")) { FinderService.reveal(revealPath) }
                        }
                        if item.category == .loginItem || item.category == .systemExtension {
                            Button(L10n.string("startup.action.openSettingsFull")) {
                                StartupItemsService.openLoginItemsSettings()
                            }
                        }
                    }
                    .controlSize(.small)
                    if model.maintenance.canCheckStartup(item) {
                        Button(role: .destructive) {
                            model.maintenance.beginStartupTrashReview(for: [item])
                        } label: {
                            Label(L10n.string("apps.batch.trash"), systemImage: "trash")
                        }
                        .controlSize(.small)
                    }
                }
            }
            .formStyle(.grouped)
        } else {
            ContentUnavailableView(
                L10n.string("startup.inspector.empty"),
                systemImage: "bolt.circle",
                description: Text(L10n.string("startup.inspector.emptyHint"))
            )
        }
    }
}

// MARK: - Maintenance Trash Review & Result Sheet

struct MaintenanceTrashSheet: View {
    let maintenance: AppsMaintenanceModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            switch maintenance.trashPhase {
            case .finished(let report):
                resultView(report)
            case .running:
                reviewView(running: true)
            case .review, nil:
                reviewView(running: false)
            }
        }
        .frame(width: 620, height: 500)
    }

    private func reviewView(running: Bool) -> some View {
        let isStartup = maintenance.trashKind == .startupItems
        return VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Label(
                    L10n.format(
                        isStartup ? "startup.trash.review.title" : "orphans.trash.review.title",
                        Format.count(maintenance.trashCandidates.count),
                        Format.bytes(maintenance.trashCandidatesBytes)
                    ),
                    systemImage: "trash"
                )
                .font(.system(size: 15, weight: .semibold))
                .monospacedDigit()
                Text(L10n.string(isStartup ? "startup.trash.review.explain" : "orphans.trash.review.explain"))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if maintenance.trashCandidatesRequireAdmin {
                    Label(L10n.string("space.trash.review.elevation"), systemImage: "lock.shield")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.orange)
                }
            }
            .padding(20)
            Divider()
            List(maintenance.trashCandidates) { candidate in
                HStack(alignment: .top, spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(candidate.name)
                                .font(.system(size: 12.5, weight: .medium))
                                .lineLimit(1)
                            maintenanceBadge(candidate.badge, color: .secondary)
                            if candidate.requiresAdmin {
                                maintenanceBadge(L10n.string("space.trash.review.elevationBadge"), color: .orange)
                            }
                            if !candidate.isVerified {
                                maintenanceBadge(L10n.string("trash.review.unverifiedBadge"), color: .red)
                            }
                        }
                        Text(candidate.rejectionMessage ?? candidate.subtitle)
                            .font(.system(size: 11))
                            .foregroundStyle(candidate.rejectionMessage != nil ? .red : .secondary)
                            .lineLimit(2)
                        Text(candidate.path)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                    }
                    Spacer(minLength: 8)
                    Text(Format.bytes(candidate.sizeBytes))
                        .font(.system(size: 12))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 3)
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
                Button(L10n.string("action.cancel")) { maintenance.dismissTrashFlow() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(running)
                Button(role: .destructive) {
                    maintenance.confirmTrash()
                } label: {
                    Text(L10n.format("trash.review.confirm", Format.count(maintenance.trashCandidates.filter(\.isVerified).count)))
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .disabled(running || !maintenance.canConfirmTrash)
            }
            .padding(16)
        }
    }

    private func resultView(_ report: TrashBatchReport) -> some View {
        let hasFailure = !report.failed.isEmpty
        return VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Label(
                    L10n.format(
                        "trash.result.title",
                        Format.count(report.succeeded.count),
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
                    FinderService.reveal(maintenance.trashService.log.fileURL.path)
                }
                .buttonStyle(.link)
                Spacer()
                Button(L10n.string("trash.result.done")) { maintenance.dismissTrashFlow() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
    }
}

// MARK: - Shared Helpers

private func maintenanceBadge(_ text: String, color: Color) -> some View {
    Text(text)
        .font(.system(size: 10, weight: .medium))
        .padding(.horizontal, 5)
        .padding(.vertical, 1)
        .background(color.opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
        .foregroundStyle(color)
}

private func startupHealthColor(_ health: StartupItemHealth) -> Color {
    switch health {
    case .broken: .red
    case .disabled: .secondary
    case .active: .green
    case .systemManaged: .blue
    }
}

private func inspectorRow(_ key: String, _ value: String, mono: Bool = false) -> some View {
    LabeledContent(L10n.string(key)) {
        Text(value)
            .font(.system(size: 12))
            .monospacedDigit()
            .fontDesign(mono ? .monospaced : .default)
            .textSelection(.enabled)
            .multilineTextAlignment(.trailing)
            .lineLimit(3)
    }
}
