import AppKit
import SwiftUI

/// «Apps» section: the default main view, a native multi-column inventory.
struct AppsView: View {
    let model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var apps: AppsModel { model.apps }

    var body: some View {
        VStack(spacing: 0) {
            tabBar
            Divider()
            Group {
                switch model.maintenance.activeTab {
                case .installed:
                    installedBody
                case .orphans:
                    OrphansTabView(model: model)
                case .startup:
                    StartupItemsTabView(model: model)
                }
            }
            .animation(reduceMotion ? nil : TesseraMotion.quick, value: model.maintenance.activeTab)
        }
        .sheet(
            isPresented: Binding(
                get: { apps.trashPhase != nil },
                set: { if !$0 { apps.dismissTrashFlow() } })
        ) {
            AppTrashReviewSheet(apps: apps)
        }
        .sheet(
            isPresented: Binding(
                get: { model.maintenance.trashPhase != nil },
                set: { if !$0 { model.maintenance.dismissTrashFlow() } })
        ) {
            MaintenanceTrashSheet(maintenance: model.maintenance)
        }
    }

    private var tabBar: some View {
        HStack(spacing: 12) {
            Picker(
                L10n.string("apps.tab.title"),
                selection: Binding(
                    get: { model.maintenance.activeTab },
                    set: { model.maintenance.activateTab($0) }
                )
            ) {
                ForEach(AppsTab.allCases) { tab in
                    Text(tabLabel(tab)).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            Spacer(minLength: 8)
        }
        .padding(.horizontal, 14)
        .frame(height: 36)
    }

    private func tabLabel(_ tab: AppsTab) -> String {
        switch tab {
        case .installed:
            return apps.records.isEmpty
                ? tab.title
                : "\(tab.title) (\(Format.count(apps.records.count)))"
        case .orphans:
            return model.maintenance.hasScannedOrphans
                ? "\(tab.title) (\(Format.count(model.maintenance.orphanReport.items.count)))"
                : tab.title
        case .startup:
            return model.maintenance.hasScannedStartup
                ? "\(tab.title) (\(Format.count(model.maintenance.startupItems.count)))"
                : tab.title
        }
    }

    private var installedBody: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ZStack {
                AppsTableView(
                    model: apps,
                    listVersion: apps.listVersion,
                    columns: apps.columns,
                    sortColumn: apps.query.sortColumn,
                    ascending: apps.query.ascending,
                    selectedID: apps.selectedID,
                    checkedPaths: apps.checkedPaths,
                    onShowInSpace: { model.showInSpace(path: $0.path) }
                )
                overlay
            }
            if !apps.checkedPaths.isEmpty {
                Divider()
                batchBar
            }
            Divider()
            statusBar
        }
    }

    /// Quiet bar shown while rows are checked.
    private var batchBar: some View {
        HStack(spacing: 12) {
            Image(systemName: "checkmark.square.fill")
                .foregroundStyle(Color.accentColor)
            Text(
                L10n.format(
                    "apps.batch.summary", Format.count(apps.checkedPaths.count), Format.bytes(apps.checkedTotalBytes))
            )
            .font(.system(size: 12, weight: .medium))
            .monospacedDigit()
            Spacer(minLength: 8)
            Button(L10n.string("apps.batch.clear")) { apps.uncheckAll() }
                .buttonStyle(.borderless)
            Button(role: .destructive) {
                apps.beginTrashReview()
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

    private var header: some View {
        HStack(spacing: 12) {
            Picker(
                L10n.string("apps.filter.title"),
                selection: Binding(get: { apps.query.source }, set: { apps.query.source = $0 })
            ) {
                ForEach(AppSourceFilter.barCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()

            Toggle(
                L10n.string("apps.includeSystem"),
                isOn: Binding(get: { apps.includeSystemApps }, set: { apps.includeSystemApps = $0 })
            )
            .toggleStyle(.checkbox)
            .controlSize(.small)

            Toggle(
                L10n.string("apps.filter.largeUnused"),
                isOn: Binding(get: { apps.query.largeAndUnusedOnly }, set: { apps.query.largeAndUnusedOnly = $0 })
            )
            .toggleStyle(.checkbox)
            .controlSize(.small)
            .help(L10n.string("apps.filter.largeUnusedHelp"))

            Spacer(minLength: 8)

            Button {
                apps.checkAllVisible()
            } label: {
                Label(L10n.string("apps.check.all"), systemImage: "checklist.checked")
            }
            .buttonStyle(.borderless)
            .disabled(apps.checkableVisibleCount == 0)
            .help(L10n.string("apps.check.help"))
            if !apps.checkedPaths.isEmpty {
                Button(L10n.string("apps.check.none")) { apps.uncheckAll() }
                    .buttonStyle(.borderless)
            }

            Menu {
                ForEach(AppColumn.allCases) { column in
                    Toggle(
                        column.title,
                        isOn: Binding(
                            get: { apps.columns.isVisible(column) },
                            set: { apps.setColumn(column, visible: $0) })
                    )
                    .disabled(!column.isHideable)
                }
                Divider()
                Button(L10n.string("apps.columns.reset")) { apps.resetColumns() }
            } label: {
                Label(L10n.string("apps.columns"), systemImage: "tablecells")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help(L10n.string("apps.columns.help"))

            Button {
                apps.reload()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .disabled(apps.isLoading)
            .help(L10n.string("apps.reload"))
        }
        .padding(.horizontal, 14)
        .frame(height: 40)
    }

    @ViewBuilder private var overlay: some View {
        if apps.records.isEmpty && apps.isLoading {
            VStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                Text(loadingText)
                    .font(.system(size: 12))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        } else if apps.visibleRecords.isEmpty && !apps.records.isEmpty {
            ContentUnavailableView(
                L10n.string("apps.empty.title"),
                systemImage: "magnifyingglass",
                description: Text(L10n.string("apps.empty.message"))
            )
        }
    }

    private var loadingText: String {
        let progress = apps.loadProgress
        return progress.total > 0
            ? L10n.format("apps.loading.progress", Format.count(progress.done), Format.count(progress.total))
            : L10n.string("apps.loading")
    }

    private var statusBar: some View {
        let all = apps.summary
        let shown = apps.visibleSummary
        return HStack(spacing: 14) {
            Text(L10n.format("apps.status.shown", Format.count(shown.count), Format.count(all.count)))
            Text(L10n.format("apps.status.size", Format.bytes(shown.totalBytes)))
            Spacer(minLength: 8)
            Text(L10n.format("apps.status.thirdParty", Format.count(all.thirdParty)))
            if all.unsigned > 0 {
                Text(L10n.format("apps.status.unsigned", Format.count(all.unsigned)))
                    .foregroundStyle(Color.orange)
            }
            if (apps.isLoading || apps.isEnrichingFootprint) && !apps.records.isEmpty {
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

/// Inspector for the selected application.
struct AppInspectorView: View {
    let model: AppModel

    var body: some View {
        switch model.maintenance.activeTab {
        case .installed:
            if let record = model.apps.selectedRecord {
                content(record)
            } else {
                ContentUnavailableView(
                    L10n.string("apps.inspector.empty"),
                    systemImage: "square.grid.2x2",
                    description: Text(L10n.string("apps.inspector.emptyHint"))
                )
            }
        case .orphans:
            OrphanInspectorView(model: model)
        case .startup:
            StartupInspectorView(model: model)
        }
    }

    private func content(_ record: AppRecord) -> some View {
        Form {
            Section {
                HStack(spacing: 12) {
                    Image(nsImage: model.apps.icon(for: record))
                        .resizable()
                        .frame(width: 48, height: 48)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(record.name)
                            .font(.system(size: 15, weight: .semibold))
                            .lineLimit(2)
                        Text(Format.orDash(record.version))
                            .font(.system(size: 12))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
                row("apps.inspector.footprint", Format.bytes(record.totalSizeBytes), mono: true)
                row("apps.inspector.bundleSize", Format.bytes(record.sizeBytes), mono: true)
                if record.associatedCount > 0 {
                    row(
                        "apps.inspector.associatedData",
                        "\(Format.bytes(record.associatedBytes)) · \(L10n.format("apps.inspector.associatedCountValue", Format.count(record.associatedCount)))",
                        mono: true
                    )
                }
                row("apps.column.publisher", Format.orDash(record.publisher))
            }
            Section(L10n.string("apps.inspector.signing")) {
                row("apps.inspector.signingKind", record.signingKind.title)
                row("apps.column.certificate", Format.orDash(record.certificate))
                row("apps.column.teamID", Format.orDash(record.teamID), mono: true)
            }
            Section(L10n.string("apps.inspector.bundle")) {
                row("apps.column.bundleID", Format.orDash(record.bundleID), mono: true)
                row("apps.column.architecture", record.architecture.title)
                row("apps.column.minOS", Format.orDash(record.minOS), mono: true)
                row("apps.column.installSource", record.installSource.title)
                if let token = record.caskToken {
                    row("apps.inspector.caskToken", token, mono: true)
                }
                if !record.pkgReceiptIDs.isEmpty {
                    row("apps.inspector.pkgReceipts", Format.count(record.pkgReceiptIDs.count), mono: true)
                }
                if let uninstaller = record.bundledUninstallerPath {
                    row("apps.inspector.bundledUninstaller", (uninstaller as NSString).lastPathComponent)
                }
            }
            Section(L10n.string("apps.inspector.dates")) {
                row("apps.column.installDate", Format.dateTime(record.installDate), mono: true)
                row("apps.column.modifiedDate", Format.dateTime(record.modifiedDate), mono: true)
                row("apps.column.lastUsed", Format.dateTime(record.lastUsedDate), mono: true)
            }
            Section(L10n.string("apps.column.installPath")) {
                Text(record.path)
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                    .lineLimit(4)
                HStack {
                    Button(L10n.string("action.revealInFinder")) { FinderService.reveal(record.path) }
                    Button(L10n.string("action.showInSpace")) { model.showInSpace(path: record.path) }
                }
                .controlSize(.small)
                if model.apps.canCheck(record) {
                    HStack {
                        Button(role: .destructive) {
                            model.apps.beginUninstall(for: record)
                        } label: {
                            Label(L10n.string("apps.action.uninstall"), systemImage: "trash")
                        }
                        if record.bundledUninstallerPath != nil {
                            Button(L10n.string("apps.action.openUninstaller")) {
                                model.apps.beginUninstall(for: record)
                            }
                        }
                    }
                    .controlSize(.small)
                }
            }
        }
        .formStyle(.grouped)
    }

    private func row(_ key: String, _ value: String, mono: Bool = false) -> some View {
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
}
