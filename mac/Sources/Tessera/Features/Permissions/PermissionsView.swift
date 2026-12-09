import AppKit
import SwiftUI

/// «Permissions» section: calm, beginner-safe privacy audit.
/// - ZERO whole-service reset UI buttons (eliminating accidental global revocation & HID freeze risk).
/// - Defaults to installed active apps with a single bright focal card («建议收回») for unused sensitive apps.
/// - Input-control permissions (`Accessibility`, `ListenEvent`, `PostEvent`) are never batch-selected and show an explicit impact warning on single revoke.
/// - Uninstalled orphan records live calmly in a collapsed, strictly read-only section at the bottom.
struct PermissionsView: View {
    let model: AppModel
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var permissions: PermissionsModel { model.permissions }

    private static let primaryFilters: [PermissionsFilter] = [
        .all, .highRiskDormant,
    ]

    var body: some View {
        Group {
            if model.system.hasFullDiskAccess != true || permissions.report.requiresFullDiskAccess {
                fdaGate
            } else {
                auditWorkspace
            }
        }
        .animation(reduceMotion ? nil : TesseraMotion.quick, value: permissions.viewMode)
        .sheet(
            isPresented: Binding(
                get: { permissions.activeSheet != nil },
                set: { if !$0 { permissions.dismissSheet() } }
            )
        ) {
            PermissionsResetSheet(permissions: permissions)
        }
    }

    // MARK: FDA Gate

    private var fdaGate: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.string("permissions.title"))
                        .font(TesseraFont.title)
                    Text(L10n.string("permissions.intro"))
                        .font(TesseraFont.body)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                FullDiskAccessGuideCard(system: model.system, context: .permissions)
            }
            .frame(maxWidth: 620, alignment: .leading)
            .padding(28)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: Audit Workspace

    private var auditWorkspace: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if let dbWarning = databaseWarningText {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(dbWarning)
                        .font(TesseraFont.meta)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Spacer()
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
                .background(Color.orange.opacity(0.08))
                Divider()
            }
            ZStack {
                cardWorkspace
                overlay
            }
            Divider()
            statusBar
        }
    }

    private var databaseWarningText: String? {
        let parts = [
            permissions.report.userDatabaseError.map { L10n.format("permissions.dbError.user", $0) },
            permissions.report.systemDatabaseError.map { L10n.format("permissions.dbError.system", $0) },
        ].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    // MARK: Top Filter, Batch Action & View Mode Bar

    private var header: some View {
        let checkedCount = permissions.checkedRevocableEntries.count
        return HStack(spacing: 12) {
            HStack(spacing: 6) {
                ForEach(Self.primaryFilters) { filter in
                    filterPill(filter)
                }
            }

            Spacer(minLength: 8)

            if checkedCount > 0 {
                Button(L10n.string("clean.action.clearSelection")) {
                    permissions.clearChecked()
                }
                .buttonStyle(.link)
                .font(TesseraFont.meta)

                Button {
                    permissions.requestResetCheckedBatch()
                } label: {
                    Text(L10n.format("permissions.action.batchRevoke", Format.count(checkedCount)))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            } else if !permissions.revocableDormantEntries.isEmpty {
                Button(L10n.string("permissions.action.selectDormant")) {
                    permissions.selectAllRevocableDormant()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            Picker(
                L10n.string("permissions.viewMode.title"),
                selection: Binding(get: { permissions.viewMode }, set: { permissions.viewMode = $0 })
            ) {
                ForEach(PermissionsViewMode.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()

            Button {
                permissions.scan()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 12))
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(TactileButtonStyle(pressedScale: 0.94))
            .disabled(permissions.isScanning)
            .help(L10n.string("permissions.rescan"))
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
    }

    private func filterPill(_ filter: PermissionsFilter) -> some View {
        let selected = permissions.filter == filter
        let count: Int? = switch filter {
        case .all: permissions.activeAppCount
        case .highRiskDormant: permissions.revocableDormantEntries.count
        default: nil
        }

        return Button {
            if reduceMotion {
                permissions.filter = filter
            } else {
                withAnimation(TesseraMotion.snappy) {
                    permissions.filter = filter
                }
            }
        } label: {
            HStack(spacing: 6) {
                Text(filter == .all ? L10n.string("permissions.filter.activeApps") : filter.title)
                    .font(.system(size: 12, weight: selected ? .semibold : .regular))
                if let count, count > 0 {
                    Text(Format.count(count))
                        .font(.system(size: 11, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(selected ? .white.opacity(0.88) : .secondary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous).fill(
                    selected
                        ? Color.accentColor
                        : Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.055)
                )
            )
            .foregroundStyle(selected ? .white : .primary)
        }
        .buttonStyle(TactileButtonStyle(pressedScale: 0.97))
    }

    // MARK: Calm Harmonious Workspace

    private var cardWorkspace: some View {
        let dormant = permissions.revocableDormantEntries
        let orphans = permissions.orphanEntries

        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 20) {
                if permissions.filter == .all && !dormant.isEmpty && permissions.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    recommendedRevokeCard(dormant)
                }

                switch permissions.viewMode {
                case .byApp:
                    ForEach(permissions.activeAppGroups) { group in
                        appSection(group)
                    }
                case .byService:
                    ForEach(permissions.activeServiceGroups) { group in
                        serviceSection(group)
                    }
                }

                if permissions.filter == .all && !orphans.isEmpty {
                    uninstalledHistorySection(orphans)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    /// Single bright focal card when unused sensitive permissions exist.
    private func recommendedRevokeCard(_ entries: [TCCEntry]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(L10n.string("permissions.recommend.title"))
                        .font(TesseraFont.section)
                    Text(L10n.format("permissions.recommend.subtitle", Format.count(entries.count)))
                        .font(TesseraFont.meta)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Button {
                    permissions.selectAllRevocableDormant()
                    permissions.requestResetCheckedBatch()
                } label: {
                    Text(L10n.format("permissions.action.batchRevoke", Format.count(entries.count)))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }

            VStack(spacing: 0) {
                ForEach(Array(entries.prefix(5).enumerated()), id: \.element.id) { idx, entry in
                    HStack(spacing: 10) {
                        Image(nsImage: permissions.cachedAppIcon(forPath: entry.appPath, isOrphan: false))
                            .resizable()
                            .interpolation(.high)
                            .frame(width: 20, height: 20)
                        Text(entry.appName ?? entry.client)
                            .font(.system(size: 13, weight: .medium))
                            .lineLimit(1)
                        TesseraBadge(text: entry.descriptor.title)
                        Spacer(minLength: 8)
                        Text(L10n.string("permissions.badge.unused30d"))
                            .font(TesseraFont.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    if idx < min(entries.count, 5) - 1 {
                        Divider().padding(.leading, 40)
                    }
                }
            }
            .background(Color(nsColor: .windowBackgroundColor).opacity(0.6), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            Text(L10n.string("permissions.recommend.reassure"))
                .font(TesseraFont.caption)
                .foregroundStyle(.secondary)
        }
        .padding(16)
        .background(cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.accentColor.opacity(0.28), lineWidth: 1)
        )
    }

    private func serviceSection(_ group: TCCServiceGroup) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: group.descriptor.symbolName)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .frame(width: 20)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(group.descriptor.title)
                            .font(.system(size: 13, weight: .semibold))
                        Text(L10n.format("permissions.group.appCount", Format.count(group.entries.count)))
                            .font(TesseraFont.caption)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    Text(group.descriptor.plainSummary)
                        .font(TesseraFont.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                Button(L10n.string("permissions.action.openPane")) {
                    TCCAuditService.openPrivacySettings(for: group.descriptor)
                }
                .controlSize(.small)
                .buttonStyle(.link)
            }
            .padding(.horizontal, 2)

            VStack(spacing: 0) {
                ForEach(Array(group.entries.enumerated()), id: \.element.id) { idx, entry in
                    entryRow(entry, showService: false)
                    if idx < group.entries.count - 1 {
                        Divider().padding(.leading, 44)
                    }
                }
            }
            .background(cardBackground)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(cardBorder)
        }
    }

    private func appSection(_ group: TCCAppGroup) -> some View {
        let icon = permissions.cachedAppIcon(
            forPath: group.entries.compactMap(\.appPath).first,
            isOrphan: false
        )
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 22, height: 22)

                Text(group.title)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)

                Text(L10n.format("permissions.group.permCount", Format.count(group.entries.count)))
                    .font(TesseraFont.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)

                if group.isApple {
                    TesseraBadge(text: "Apple")
                } else if group.isTessera {
                    TesseraBadge(text: L10n.string("app.title"), tint: .accentColor)
                }

                Spacer(minLength: 8)
            }
            .padding(.horizontal, 2)

            VStack(spacing: 0) {
                ForEach(Array(group.entries.enumerated()), id: \.element.id) { idx, entry in
                    entryRow(entry, showService: true)
                    if idx < group.entries.count - 1 {
                        Divider().padding(.leading, 44)
                    }
                }
            }
            .background(cardBackground)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(cardBorder)
        }
    }

    private func entryRow(_ entry: TCCEntry, showService: Bool) -> some View {
        let isSelected = permissions.selectedEntryID == entry.id
        let isChecked = permissions.checkedEntryIDs.contains(entry.id)
        let batchable = permissions.canBatchReset(entry)

        return HStack(alignment: .center, spacing: 10) {
            if batchable {
                Toggle(
                    "",
                    isOn: Binding(
                        get: { isChecked },
                        set: { _ in permissions.toggleChecked(entry) }
                    )
                )
                .labelsHidden()
                .toggleStyle(.checkbox)
            } else {
                Color.clear.frame(width: 14, height: 14)
            }

            Button {
                permissions.selectedEntryID = entry.id
            } label: {
                HStack(alignment: .center, spacing: 10) {
                    if showService {
                        Image(systemName: entry.descriptor.symbolName)
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                            .frame(width: 20)
                    } else {
                        Image(nsImage: permissions.cachedAppIcon(forPath: entry.appPath, isOrphan: false))
                            .resizable()
                            .interpolation(.high)
                            .frame(width: 20, height: 20)
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(showService ? entry.descriptor.title : (entry.appName ?? entry.client))
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)

                            TesseraBadge(text: authTitle(entry.authState), tint: authColor(entry.authState))

                            if entry.isHighRiskDormant {
                                Text(L10n.string("permissions.badge.unused30d"))
                                    .font(TesseraFont.caption)
                                    .foregroundStyle(.secondary)
                            }

                            if !showService {
                                if entry.isApple {
                                    TesseraBadge(text: "Apple")
                                } else if entry.isTessera {
                                    TesseraBadge(text: L10n.string("app.title"), tint: .accentColor)
                                }
                            }
                        }

                        if showService {
                            Text(entry.descriptor.plainSummary)
                                .font(TesseraFont.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        } else if let target = entry.indirectObject {
                            Text(L10n.format("permissions.row.controlsTarget", target))
                                .font(TesseraFont.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }

                    Spacer(minLength: 8)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(isSelected ? .isSelected : [])

            rowAction(entry)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            isSelected
                ? Color.accentColor.opacity(colorScheme == .dark ? 0.16 : 0.09)
                : Color.clear
        )
        .contextMenu {
            Button(L10n.string("permissions.action.openPane")) {
                TCCAuditService.openPrivacySettings(for: entry.descriptor)
            }
            if let path = permissions.revealablePath(for: entry) {
                Button(L10n.string("action.revealInFinder")) { FinderService.reveal(path) }
            }
            if entry.canResetClient {
                Divider()
                Button(L10n.string("permissions.action.resetApp")) {
                    permissions.requestResetApp(entry)
                }
            }
        }
    }

    @ViewBuilder
    private func rowAction(_ entry: TCCEntry) -> some View {
        if entry.canResetClient {
            Button(L10n.string("permissions.action.resetShort")) {
                permissions.requestResetApp(entry)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        } else if entry.isApple {
            Text(L10n.string("permissions.row.systemProtected"))
                .font(TesseraFont.caption)
                .foregroundStyle(.tertiary)
        } else if entry.isTessera {
            Text(L10n.string("permissions.row.currentApp"))
                .font(TesseraFont.caption)
                .foregroundStyle(.tertiary)
        }
    }

    /// Calm, strictly read-only collapsed history for uninstalled apps at the bottom.
    private func uninstalledHistorySection(_ orphans: [TCCEntry]) -> some View {
        DisclosureGroup(
            isExpanded: Binding(
                get: { permissions.uninstalledHistoryExpanded },
                set: { permissions.uninstalledHistoryExpanded = $0 }
            )
        ) {
            VStack(alignment: .leading, spacing: 10) {
                Text(L10n.string("permissions.orphan.calmReassure"))
                    .font(TesseraFont.meta)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                VStack(spacing: 0) {
                    ForEach(Array(orphans.enumerated()), id: \.element.id) { idx, entry in
                        Button {
                            permissions.selectedEntryID = entry.id
                        } label: {
                            HStack(spacing: 10) {
                                Text(entry.appName ?? entry.client)
                                    .font(TesseraFont.meta)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                TesseraBadge(text: entry.descriptor.title)
                                Spacer(minLength: 8)
                                TesseraBadge(text: L10n.string("permissions.badge.orphan"))
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        if idx < orphans.count - 1 {
                            Divider().padding(.leading, 12)
                        }
                    }
                }
                .background(cardBackground)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(cardBorder)
            }
            .padding(.top, 8)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "info.circle")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Text(L10n.format("permissions.orphan.collapsedTitle", Format.count(orphans.count)))
                    .font(TesseraFont.meta)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.top, 4)
    }

    private var cardBackground: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(Color(nsColor: .controlBackgroundColor))
    }

    private var cardBorder: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
    }

    @ViewBuilder private var overlay: some View {
        if permissions.isScanning && permissions.report.entries.isEmpty {
            VStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text(L10n.string("permissions.scanning"))
                    .font(TesseraFont.meta)
                    .foregroundStyle(.secondary)
            }
        } else if permissions.hasScanned && permissions.report.entries.isEmpty {
            ContentUnavailableView(
                L10n.string("permissions.empty.title"),
                systemImage: "lock.shield",
                description: Text(L10n.string("permissions.empty.message"))
            )
        } else if !permissions.report.entries.isEmpty && permissions.activeEntries.isEmpty && permissions.orphanEntries.isEmpty {
            ContentUnavailableView(
                L10n.string("permissions.filteredEmpty.title"),
                systemImage: "checkmark.shield",
                description: Text(L10n.string("permissions.filteredEmpty.message"))
            )
        }
    }

    private var statusBar: some View {
        HStack(spacing: 12) {
            Text(
                L10n.format(
                    "permissions.status.activeSummary",
                    Format.count(permissions.activeAppCount),
                    Format.count(permissions.revocableDormantEntries.count)
                )
            )
            Spacer(minLength: 8)
            if permissions.isScanning && !permissions.report.entries.isEmpty {
                ProgressView().controlSize(.mini)
            }
        }
        .font(TesseraFont.caption)
        .monospacedDigit()
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .padding(.horizontal, 16)
        .frame(height: 28)
    }
}

// MARK: - Inspector

struct PermissionsInspectorView: View {
    let model: AppModel

    private var permissions: PermissionsModel { model.permissions }

    var body: some View {
        if let entry = permissions.selectedEntry {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 10) {
                            Image(nsImage: permissions.cachedAppIcon(forPath: entry.appPath, isOrphan: entry.isOrphan))
                                .resizable()
                                .interpolation(.high)
                                .frame(width: 28, height: 28)
                                .opacity(entry.isOrphan ? 0.55 : 1)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(entry.appName ?? entry.client)
                                    .font(TesseraFont.section)
                                    .lineLimit(2)
                                HStack(spacing: 6) {
                                    TesseraBadge(text: authTitle(entry.authState), tint: authColor(entry.authState))
                                    TesseraBadge(text: entry.descriptor.title)
                                }
                            }
                        }
                        Text(entry.descriptor.plainSummary)
                            .font(TesseraFont.meta)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.vertical, 4)
                }

                if entry.isHighRiskDormant && !entry.isOrphan {
                    Section(L10n.string("permissions.inspector.auditTitle")) {
                        Text(L10n.string("permissions.inspector.dormantNotice"))
                            .font(TesseraFont.meta)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                if entry.isOrphan {
                    Section(L10n.string("permissions.inspector.orphanTitle")) {
                        Text(L10n.string("permissions.inspector.orphanExplain"))
                            .font(TesseraFont.meta)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Section(L10n.string("permissions.inspector.actions")) {
                    HStack {
                        if entry.canResetClient {
                            Button {
                                permissions.requestResetApp(entry)
                            } label: {
                                Text(L10n.string("permissions.action.resetShort"))
                            }
                            .buttonStyle(.borderedProminent)
                        }
                        Button(L10n.string("permissions.action.openPane")) {
                            TCCAuditService.openPrivacySettings(for: entry.descriptor)
                        }
                        if let path = permissions.revealablePath(for: entry) {
                            Button(L10n.string("action.revealInFinder")) { FinderService.reveal(path) }
                        }
                    }
                    .controlSize(.small)
                }

                Section(L10n.string("permissions.inspector.details")) {
                    inspectorRow("permissions.inspector.scope", scopeTitle(entry.scope))
                    inspectorRow("permissions.inspector.client", entry.client, mono: true)
                    inspectorRow("permissions.inspector.service", entry.rawService, mono: true)
                    if let target = entry.indirectObject {
                        inspectorRow("permissions.inspector.indirect", target, mono: true)
                    }
                    inspectorRow("permissions.inspector.modified", Format.dateTime(entry.lastModified), mono: true)
                    if entry.appLastUsedDate != nil {
                        inspectorRow("apps.column.lastUsed", Format.dateTime(entry.appLastUsedDate), mono: true)
                    }
                    if let path = permissions.revealablePath(for: entry) {
                        Text(path)
                            .font(TesseraFont.mono)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .lineLimit(4)
                    }
                }
            }
            .formStyle(.grouped)
        } else {
            ContentUnavailableView(
                L10n.string("permissions.inspector"),
                systemImage: "lock.shield",
                description: Text(L10n.string("permissions.inspector.hint"))
            )
        }
    }

    private func inspectorRow(_ key: String, _ value: String, mono: Bool = false) -> some View {
        LabeledContent(L10n.string(key)) {
            Text(value)
                .font(mono ? TesseraFont.mono : TesseraFont.meta)
                .monospacedDigit()
                .textSelection(.enabled)
                .multilineTextAlignment(.trailing)
                .lineLimit(3)
        }
    }
}

// MARK: - Reset Confirmation & Result Sheet (Targeted Single / Batch Only)

struct PermissionsResetSheet: View {
    let permissions: PermissionsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            switch permissions.activeSheet {
            case .confirmResetApp(let entry):
                confirmAppView(entry)
            case .confirmResetBatch(let entries):
                confirmBatchView(entries)
            case .result(let result):
                resultView(result)
            case .batchResult(let batchResult):
                batchResultView(batchResult)
            case .confirmResetWholeService, nil:
                EmptyView()
            }
        }
        .frame(width: 480)
    }

    private func confirmAppView(_ entry: TCCEntry) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L10n.format("permissions.reset.appTitle", entry.appName ?? entry.client, entry.descriptor.title))
                .font(TesseraFont.section)
            Text(L10n.string("permissions.reset.appBody"))
                .font(TesseraFont.meta)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if entry.descriptor.isInputControl {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.system(size: 13))
                        .padding(.top, 1)
                    Text(L10n.string("permissions.reset.inputControlWarning"))
                        .font(TesseraFont.meta)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(10)
                .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            Divider()
            footer(confirmTitle: L10n.string("permissions.reset.confirm"))
        }
        .padding(20)
    }

    private func confirmBatchView(_ entries: [TCCEntry]) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L10n.format("permissions.reset.batchTitle", Format.count(entries.count)))
                .font(TesseraFont.section)
            Text(L10n.string("permissions.reset.appBody"))
                .font(TesseraFont.meta)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(entries.enumerated()), id: \.element.id) { idx, entry in
                        HStack(spacing: 8) {
                            Image(nsImage: permissions.cachedAppIcon(forPath: entry.appPath, isOrphan: false))
                                .resizable()
                                .frame(width: 18, height: 18)
                            Text(entry.appName ?? entry.client)
                                .font(.system(size: 12, weight: .medium))
                                .lineLimit(1)
                            Spacer()
                            TesseraBadge(text: entry.descriptor.title)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        if idx < entries.count - 1 {
                            Divider().padding(.leading, 36)
                        }
                    }
                }
            }
            .frame(maxHeight: 200)
            .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            if permissions.isExecutingReset && permissions.batchProgressTotal > 0 {
                VStack(alignment: .leading, spacing: 6) {
                    OperationProgressBar(
                        fraction: Double(permissions.batchProgressCompleted) / Double(permissions.batchProgressTotal),
                        tint: .accentColor
                    )
                    Text(
                        L10n.format(
                            "permissions.reset.batchProgress",
                            Format.count(permissions.batchProgressCompleted),
                            Format.count(permissions.batchProgressTotal)
                        )
                    )
                    .font(TesseraFont.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                }
            }

            Divider()
            footer(confirmTitle: L10n.format("permissions.action.batchRevoke", Format.count(entries.count)))
        }
        .padding(20)
    }

    private func footer(confirmTitle: String) -> some View {
        HStack {
            if permissions.isExecutingReset {
                ProgressView().controlSize(.small)
                Text(L10n.string("permissions.reset.working"))
                    .font(TesseraFont.meta)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button(L10n.string("action.cancel")) { permissions.dismissSheet() }
                .keyboardShortcut(.cancelAction)
                .disabled(permissions.isExecutingReset)
            Button(confirmTitle) {
                permissions.confirmActiveReset()
            }
            .buttonStyle(.borderedProminent)
            .disabled(permissions.isExecutingReset)
        }
    }

    private func resultView(_ result: CommandActionResult) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(
                L10n.string(result.succeeded ? "permissions.reset.succeeded" : "permissions.reset.failed"),
                systemImage: result.succeeded ? "checkmark.circle.fill" : "xmark.octagon.fill"
            )
            .font(TesseraFont.section)
            .foregroundStyle(result.succeeded ? Color.green : Color.red)

            if let error = result.error {
                Text(error)
                    .font(TesseraFont.meta)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let logError = result.auditLogError {
                Label(L10n.format("trash.result.auditLogFailed", logError), systemImage: "exclamationmark.triangle.fill")
                    .font(TesseraFont.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack {
                Button(L10n.string("trash.result.openLog")) {
                    FinderService.reveal(permissions.resetService.log.fileURL.path)
                }
                .buttonStyle(.link)
                Spacer()
                Button(L10n.string("trash.result.done")) { permissions.dismissSheet() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
    }

    private func batchResultView(_ result: PermissionsBatchResetResult) -> some View {
        let allOK = result.failedMessages.isEmpty
        return VStack(alignment: .leading, spacing: 12) {
            Label(
                L10n.format(
                    "permissions.reset.batchDoneTitle",
                    Format.count(result.succeeded),
                    Format.count(result.total)
                ),
                systemImage: allOK ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
            )
            .font(TesseraFont.section)
            .foregroundStyle(allOK ? Color.green : Color.orange)

            if !result.failedMessages.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(result.failedMessages, id: \.self) { msg in
                            Text("· \(msg)")
                                .font(TesseraFont.caption)
                                .foregroundStyle(.red)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 140)
            }

            if let logError = result.auditLogError {
                Label(L10n.format("trash.result.auditLogFailed", logError), systemImage: "exclamationmark.triangle.fill")
                    .font(TesseraFont.caption)
                    .foregroundStyle(.orange)
            }

            Divider()
            HStack {
                Button(L10n.string("trash.result.openLog")) {
                    FinderService.reveal(permissions.resetService.log.fileURL.path)
                }
                .buttonStyle(.link)
                Spacer()
                Button(L10n.string("trash.result.done")) { permissions.dismissSheet() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
    }
}

// MARK: - Helpers

private func authTitle(_ state: TCCAuthState) -> String {
    L10n.string("permissions.auth.\(state.rawValue)")
}

private func authColor(_ state: TCCAuthState) -> Color {
    switch state {
    case .allowed: .green
    case .limited: .blue
    case .denied: .secondary
    case .unknown: .secondary
    }
}

private func scopeTitle(_ scope: TCCDatabaseScope) -> String {
    L10n.string("permissions.scope.\(scope.rawValue)")
}
