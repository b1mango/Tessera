import AppKit
import SwiftUI

/// «Permissions» section: read-only TCC.db privacy audit with clear category cards,
/// plain-language explanations, beginner-safe single-app revocation, and full
/// technical details in the Inspector.
struct PermissionsView: View {
    let model: AppModel
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var permissions: PermissionsModel { model.permissions }

    private static let primaryFilters: [PermissionsFilter] = [
        .all, .highRiskDormant, .orphans, .allowedOnly,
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
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(L10n.string("permissions.title"))
                        .font(.system(size: 20, weight: .semibold))
                    Text(L10n.string("permissions.intro"))
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                FullDiskAccessGuideCard(system: model.system, context: .permissions)
            }
            .frame(maxWidth: 640, alignment: .leading)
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
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Spacer()
                }
                .padding(.horizontal, 18)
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

    // MARK: Top Filter & View Mode Bar

    private var header: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                ForEach(Self.primaryFilters) { filter in
                    filterPill(filter)
                }
            }

            Spacer(minLength: 10)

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
            .buttonStyle(TactileButtonStyle(pressedScale: 0.92))
            .disabled(permissions.isScanning)
            .help(L10n.string("permissions.rescan"))
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func filterPill(_ filter: PermissionsFilter) -> some View {
        let selected = permissions.filter == filter
        let badgeCount = pillCount(for: filter)
        let accent: Color = switch filter {
        case .highRiskDormant: .red
        case .orphans: .orange
        default: .accentColor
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
            HStack(spacing: 5) {
                Text(filter.title)
                    .font(.system(size: 12, weight: selected ? .semibold : .regular))
                if let count = badgeCount, count > 0 {
                    Text(Format.count(count))
                        .font(.system(size: 10.5, weight: .semibold))
                        .monospacedDigit()
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(
                            Capsule().fill(
                                selected
                                    ? Color.white.opacity(0.22)
                                    : accent.opacity(0.14)
                            )
                        )
                        .foregroundStyle(selected ? .white : accent)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                Capsule().fill(
                    selected
                        ? accent
                        : Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.055)
                )
            )
            .foregroundStyle(selected ? .white : .primary)
        }
        .buttonStyle(TactileButtonStyle(pressedScale: 0.97))
    }

    private func pillCount(for filter: PermissionsFilter) -> Int? {
        switch filter {
        case .all: permissions.totalCount
        case .highRiskDormant: permissions.highRiskDormantCount
        case .orphans: permissions.orphanCount
        case .allowedOnly: permissions.allowedCount
        case .highRisk: nil
        }
    }

    // MARK: Grouped Cards Workspace

    private var cardWorkspace: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                switch permissions.viewMode {
                case .byService:
                    ForEach(permissions.serviceGroups) { group in
                        serviceCard(group)
                    }
                case .byApp:
                    ForEach(permissions.appGroups) { group in
                        appCard(group)
                    }
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 16)
        }
        .background(Color(nsColor: .underPageBackgroundColor).opacity(colorScheme == .dark ? 0.35 : 0.65))
    }

    private func serviceCard(_ group: TCCServiceGroup) -> some View {
        let iconTint: Color = group.descriptor.isHighRisk ? .orange : .accentColor
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: group.descriptor.symbolName)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(iconTint)
                    .frame(width: 28, height: 28)
                    .background(iconTint.opacity(0.12), in: RoundedRectangle(cornerRadius: 7, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(group.descriptor.title)
                            .font(.system(size: 13.5, weight: .semibold))
                        Text(L10n.format("permissions.group.appCount", Format.count(group.entries.count)))
                            .font(.system(size: 11.5))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                        if group.descriptor.isHighRisk {
                            permissionBadge(L10n.string("permissions.badge.highRisk"), color: .orange)
                        }
                    }
                    Text(group.descriptor.plainSummary)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                Button(L10n.string("permissions.action.openPane")) {
                    TCCAuditService.openPrivacySettings(for: group.descriptor)
                }
                .controlSize(.small)
                .buttonStyle(.bordered)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)

            Divider()

            ForEach(Array(group.entries.enumerated()), id: \.element.id) { idx, entry in
                entryRow(entry, showService: false)
                if idx < group.entries.count - 1 {
                    Divider().padding(.leading, 48)
                }
            }
        }
        .background(cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(cardBorder)
    }

    private func appCard(_ group: TCCAppGroup) -> some View {
        let icon = appIcon(forPath: group.entries.compactMap(\.appPath).first, isOrphan: group.isOrphan)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 10) {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 26, height: 26)
                    .opacity(group.isOrphan ? 0.55 : 1)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(group.title)
                            .font(.system(size: 13.5, weight: .semibold))
                            .lineLimit(1)
                        Text(L10n.format("permissions.group.permCount", Format.count(group.entries.count)))
                            .font(.system(size: 11.5))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                        if group.isOrphan {
                            permissionBadge(L10n.string("permissions.badge.orphan"), color: .orange)
                        } else if group.isApple {
                            permissionBadge("Apple", color: .secondary)
                        } else if group.isTessera {
                            permissionBadge(L10n.string("app.title"), color: .blue)
                        }
                    }
                }
                Spacer(minLength: 8)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            Divider()

            ForEach(Array(group.entries.enumerated()), id: \.element.id) { idx, entry in
                entryRow(entry, showService: true)
                if idx < group.entries.count - 1 {
                    Divider().padding(.leading, 48)
                }
            }
        }
        .background(cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(cardBorder)
    }

    private func entryRow(_ entry: TCCEntry, showService: Bool) -> some View {
        let isSelected = permissions.selectedEntryID == entry.id
        return HStack(alignment: .center, spacing: 10) {
            if showService {
                let tint: Color = entry.descriptor.isHighRisk ? .orange : .secondary
                Image(systemName: entry.descriptor.symbolName)
                    .font(.system(size: 12))
                    .foregroundStyle(tint)
                    .frame(width: 24, height: 24)
                    .background(tint.opacity(0.10), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            } else {
                Image(nsImage: appIcon(forPath: entry.appPath, isOrphan: entry.isOrphan))
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 24, height: 24)
                    .opacity(entry.isOrphan ? 0.55 : 1)
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(showService ? entry.descriptor.title : (entry.appName ?? entry.client))
                        .font(.system(size: 12.5, weight: .medium))
                        .lineLimit(1)

                    if entry.isHighRiskDormant {
                        permissionBadge(L10n.string("permissions.badge.dormant"), color: .red)
                    } else if entry.isOrphan {
                        permissionBadge(L10n.string("permissions.badge.orphan"), color: .orange)
                    } else {
                        permissionBadge(authTitle(entry.authState), color: authColor(entry.authState))
                    }

                    if !showService {
                        if entry.isApple {
                            permissionBadge("Apple", color: .secondary)
                        } else if entry.isTessera {
                            permissionBadge(L10n.string("app.title"), color: .blue)
                        }
                    }
                }

                if showService {
                    Text(entry.descriptor.plainSummary)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else if let target = entry.indirectObject {
                    Text(L10n.format("permissions.row.controlsTarget", target))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            Spacer(minLength: 10)

            rowAction(entry)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(
            isSelected
                ? Color.accentColor.opacity(colorScheme == .dark ? 0.18 : 0.10)
                : Color.clear
        )
        .contentShape(Rectangle())
        .onTapGesture {
            permissions.selectedEntryID = entry.id
        }
        .contextMenu {
            Button(L10n.string("permissions.action.openPane")) {
                TCCAuditService.openPrivacySettings(for: entry.descriptor)
            }
            if let path = permissions.revealablePath(for: entry) {
                Button(L10n.string("action.revealInFinder")) { FinderService.reveal(path) }
            }
            if entry.canResetClient {
                Divider()
                Button(L10n.string("permissions.action.resetApp"), role: .destructive) {
                    permissions.requestResetApp(entry)
                }
            } else if entry.isOrphan, entry.descriptor.resetName != nil {
                Divider()
                Button(L10n.string("permissions.action.resetService"), role: .destructive) {
                    permissions.requestResetWholeService(entry.descriptor)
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
            .tint(entry.isHighRiskDormant ? .red : nil)
        } else if entry.isOrphan {
            Button(L10n.string("permissions.action.removeInSettings")) {
                TCCAuditService.openPrivacySettings(for: entry.descriptor)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        } else if entry.isApple {
            Text(L10n.string("permissions.row.systemProtected"))
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
        } else if entry.isTessera {
            Text(L10n.string("permissions.row.currentApp"))
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
        }
    }

    private var cardBackground: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(Color(nsColor: .controlBackgroundColor))
    }

    private var cardBorder: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.07), lineWidth: 0.5)
    }

    private func appIcon(forPath path: String?, isOrphan: Bool) -> NSImage {
        if let path, !isOrphan {
            return model.clean.cachedIcon(forPath: path, isDirectory: true)
        }
        return Self.genericAppIcon
    }

    private static let genericAppIcon: NSImage = {
        let icon = NSWorkspace.shared.icon(for: .applicationBundle)
        icon.size = NSSize(width: 24, height: 24)
        return icon
    }()

    @ViewBuilder private var overlay: some View {
        if permissions.isScanning && permissions.report.entries.isEmpty {
            VStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text(L10n.string("permissions.scanning"))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
        } else if permissions.hasScanned && permissions.report.entries.isEmpty {
            ContentUnavailableView(
                L10n.string("permissions.empty.title"),
                systemImage: "lock.shield",
                description: Text(L10n.string("permissions.empty.message"))
            )
        } else if !permissions.report.entries.isEmpty && permissions.visibleEntries.isEmpty {
            ContentUnavailableView(
                L10n.string("permissions.filteredEmpty.title"),
                systemImage: "checkmark.shield",
                description: Text(L10n.string("permissions.filteredEmpty.message"))
            )
        }
    }

    private var statusBar: some View {
        HStack(spacing: 14) {
            Text(
                L10n.format(
                    "permissions.status.shown",
                    Format.count(permissions.visibleEntries.count),
                    Format.count(permissions.totalCount)
                )
            )
            if permissions.highRiskDormantCount > 0 {
                Text(L10n.format("permissions.status.dormant", Format.count(permissions.highRiskDormantCount)))
                    .foregroundStyle(.red)
            }
            if permissions.orphanCount > 0 {
                Text(L10n.format("permissions.status.orphans", Format.count(permissions.orphanCount)))
                    .foregroundStyle(.orange)
            }
            Spacer(minLength: 8)
            if permissions.isScanning && !permissions.report.entries.isEmpty {
                ProgressView().controlSize(.mini)
            }
        }
        .font(.system(size: 11))
        .monospacedDigit()
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .padding(.horizontal, 16)
        .frame(height: 26)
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
                    VStack(alignment: .leading, spacing: 6) {
                        Text(entry.appName ?? entry.client)
                            .font(.system(size: 15, weight: .semibold))
                            .lineLimit(2)
                        HStack(spacing: 6) {
                            permissionBadge(authTitle(entry.authState), color: authColor(entry.authState))
                            permissionBadge(entry.descriptor.title, color: entry.descriptor.isHighRisk ? .orange : .secondary)
                        }
                        Text(entry.descriptor.plainSummary)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.vertical, 4)
                }

                if entry.isHighRiskDormant {
                    Section(L10n.string("permissions.inspector.auditTitle")) {
                        Label(L10n.string("permissions.inspector.dormantNotice"), systemImage: "exclamationmark.triangle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                if entry.isOrphan {
                    Section(L10n.string("permissions.inspector.orphanTitle")) {
                        Text(L10n.string("permissions.inspector.orphanExplain"))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Section(L10n.string("permissions.inspector.actions")) {
                    HStack {
                        if entry.canResetClient {
                            Button(role: .destructive) {
                                permissions.requestResetApp(entry)
                            } label: {
                                Label(L10n.string("permissions.action.resetApp"), systemImage: "arrow.counterclockwise")
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.red)
                        }
                        Button(L10n.string("permissions.action.openPane")) {
                            TCCAuditService.openPrivacySettings(for: entry.descriptor)
                        }
                        if let path = permissions.revealablePath(for: entry) {
                            Button(L10n.string("action.revealInFinder")) { FinderService.reveal(path) }
                        }
                    }
                    .controlSize(.small)

                    if entry.isOrphan, entry.descriptor.resetName != nil {
                        Button(role: .destructive) {
                            permissions.requestResetWholeService(entry.descriptor)
                        } label: {
                            Label(L10n.string("permissions.action.resetService"), systemImage: "exclamationmark.arrow.circlepath")
                        }
                        .controlSize(.small)
                    }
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
                            .font(.system(size: 11, design: .monospaced))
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
                .font(.system(size: 12))
                .monospacedDigit()
                .fontDesign(mono ? .monospaced : .default)
                .textSelection(.enabled)
                .multilineTextAlignment(.trailing)
                .lineLimit(3)
        }
    }
}

// MARK: - Reset Confirmation & Result Sheet

struct PermissionsResetSheet: View {
    let permissions: PermissionsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            switch permissions.activeSheet {
            case .confirmResetApp(let entry):
                confirmAppView(entry)
            case .confirmResetWholeService(let descriptor, let orphanCount, let affectedCount):
                confirmWholeServiceView(descriptor, orphanCount: orphanCount, affectedCount: affectedCount)
            case .result(let result):
                resultView(result)
            case nil:
                EmptyView()
            }
        }
        .frame(width: 520)
    }

    private func confirmAppView(_ entry: TCCEntry) -> some View {
        let serviceName = entry.descriptor.resetName ?? ""
        return VStack(alignment: .leading, spacing: 14) {
            Label(
                L10n.format("permissions.reset.appTitle", entry.appName ?? entry.client, entry.descriptor.title),
                systemImage: "arrow.counterclockwise"
            )
            .font(.system(size: 15, weight: .semibold))
            Text(L10n.string("permissions.reset.appBody"))
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text("/usr/bin/tccutil reset \(serviceName) \(entry.client)")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.tertiary)
                .textSelection(.enabled)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
            Divider()
            footer(confirmTitle: L10n.string("permissions.reset.confirm"))
        }
        .padding(20)
    }

    private func confirmWholeServiceView(
        _ descriptor: TCCServiceDescriptor,
        orphanCount: Int,
        affectedCount: Int
    ) -> some View {
        let serviceName = descriptor.resetName ?? ""
        return VStack(alignment: .leading, spacing: 14) {
            Label(
                L10n.format("permissions.reset.serviceTitle", descriptor.title),
                systemImage: "exclamationmark.triangle.fill"
            )
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(.orange)
            Text(
                L10n.format(
                    "permissions.reset.serviceBody",
                    descriptor.title,
                    Format.count(affectedCount),
                    Format.count(orphanCount)
                )
            )
            .font(.system(size: 12.5))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            if serviceName == "SystemPolicyAllFiles" {
                Label(L10n.string("permissions.reset.fdaSelfWarning"), systemImage: "lock.shield")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("/usr/bin/tccutil reset \(serviceName)")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.tertiary)
                .textSelection(.enabled)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
            Divider()
            footer(confirmTitle: L10n.string("permissions.reset.serviceConfirm"))
        }
        .padding(20)
    }

    private func footer(confirmTitle: String) -> some View {
        HStack {
            if permissions.isExecutingReset {
                ProgressView().controlSize(.small)
                Text(L10n.string("permissions.reset.working"))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button(L10n.string("action.cancel")) { permissions.dismissSheet() }
                .keyboardShortcut(.cancelAction)
                .disabled(permissions.isExecutingReset)
            Button(confirmTitle, role: .destructive) {
                permissions.confirmActiveReset()
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .disabled(permissions.isExecutingReset)
        }
    }

    private func resultView(_ result: CommandActionResult) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(
                L10n.string(result.succeeded ? "permissions.reset.succeeded" : "permissions.reset.failed"),
                systemImage: result.succeeded ? "checkmark.circle.fill" : "xmark.octagon.fill"
            )
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(result.succeeded ? Color.green : Color.red)

            Text(result.command)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)

            if let error = result.error {
                Text(error)
                    .font(.system(size: 12))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let logError = result.auditLogError {
                Label(L10n.format("trash.result.auditLogFailed", logError), systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11.5))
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
            }
        }
        .padding(20)
    }
}

// MARK: - Helpers

private func permissionBadge(_ text: String, color: Color) -> some View {
    Text(text)
        .font(.system(size: 10.5, weight: .medium))
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(color.opacity(0.13), in: Capsule())
        .foregroundStyle(color)
}

private func authTitle(_ state: TCCAuthState) -> String {
    L10n.string("permissions.auth.\(state.rawValue)")
}

private func authColor(_ state: TCCAuthState) -> Color {
    switch state {
    case .allowed: .green
    case .limited: .blue
    case .denied: .secondary
    case .unknown: .orange
    }
}

private func scopeTitle(_ scope: TCCDatabaseScope) -> String {
    L10n.string("permissions.scope.\(scope.rawValue)")
}
