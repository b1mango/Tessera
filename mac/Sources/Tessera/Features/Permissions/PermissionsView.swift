import AppKit
import SwiftUI

/// «Permissions» section (M7 / v0.3): read-only TCC.db audit matrix with
/// Full Disk Access gating, orphan & high-risk dormant highlighting, and
/// strictly audited `tccutil reset`.
struct PermissionsView: View {
    let model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var permissions: PermissionsModel { model.permissions }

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
                GroupBox {
                    VStack(alignment: .leading, spacing: 8) {
                        Label(L10n.string("permissions.scope.title"), systemImage: "checkmark.shield")
                            .font(.system(size: 13, weight: .semibold))
                        ForEach(["permissions.roadmap.1", "permissions.roadmap.2", "permissions.roadmap.3"], id: \.self) {
                            Text("· " + L10n.string($0))
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(6)
                }
            }
            .frame(maxWidth: 640, alignment: .leading)
            .padding(28)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: Audit Matrix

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
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Color.orange.opacity(0.08))
                Divider()
            }
            ZStack {
                matrixList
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

    private var header: some View {
        HStack(spacing: 10) {
            Picker(
                L10n.string("permissions.viewMode.title"),
                selection: Binding(get: { permissions.viewMode }, set: { permissions.viewMode = $0 })
            ) {
                ForEach(PermissionsViewMode.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()

            Picker(
                L10n.string("permissions.filter.title"),
                selection: Binding(get: { permissions.filter }, set: { permissions.filter = $0 })
            ) {
                ForEach(PermissionsFilter.allCases) { filter in
                    Text(filterLabel(filter)).tag(filter)
                }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .fixedSize()

            Spacer(minLength: 8)

            Button {
                permissions.scan()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .disabled(permissions.isScanning)
            .help(L10n.string("permissions.rescan"))
        }
        .padding(.horizontal, 14)
        .frame(height: 40)
    }

    private func filterLabel(_ filter: PermissionsFilter) -> String {
        switch filter {
        case .all:
            return "\(filter.title) (\(Format.count(permissions.totalCount)))"
        case .highRiskDormant:
            return "\(filter.title) (\(Format.count(permissions.highRiskDormantCount)))"
        case .orphans:
            return "\(filter.title) (\(Format.count(permissions.orphanCount)))"
        case .highRisk, .allowedOnly:
            return filter.title
        }
    }

    private var matrixList: some View {
        List(selection: Binding(get: { permissions.selectedEntryID }, set: { permissions.selectedEntryID = $0 })) {
            switch permissions.viewMode {
            case .byService:
                ForEach(permissions.serviceGroups) { group in
                    Section {
                        ForEach(group.entries) { entry in
                            entryRow(entry, showService: false)
                                .tag(entry.id)
                        }
                    } header: {
                        serviceSectionHeader(group)
                    }
                }
            case .byApp:
                ForEach(permissions.appGroups) { group in
                    Section {
                        ForEach(group.entries) { entry in
                            entryRow(entry, showService: true)
                                .tag(entry.id)
                        }
                    } header: {
                        appSectionHeader(group)
                    }
                }
            }
        }
        .listStyle(.inset)
    }

    private func serviceSectionHeader(_ group: TCCServiceGroup) -> some View {
        HStack(spacing: 6) {
            Text(group.descriptor.title)
                .font(.system(size: 12, weight: .semibold))
            permissionBadge(Format.count(group.entries.count), color: .secondary)
            if group.descriptor.isHighRisk {
                permissionBadge(L10n.string("permissions.badge.highRisk"), color: .orange)
            }
            if group.orphanCount > 0 {
                permissionBadge(L10n.format("permissions.badge.orphanCount", Format.count(group.orphanCount)), color: .orange)
            }
            Spacer(minLength: 8)
            Button(L10n.string("permissions.action.openPane")) {
                TCCAuditService.openPrivacySettings(for: group.descriptor)
            }
            .buttonStyle(.link)
            .font(.system(size: 11))
            if group.orphanCount > 0, group.descriptor.resetName != nil {
                Button(L10n.string("permissions.action.resetServiceShort"), role: .destructive) {
                    permissions.requestResetWholeService(group.descriptor)
                }
                .buttonStyle(.link)
                .font(.system(size: 11))
                .foregroundStyle(.red)
            }
        }
    }

    private func appSectionHeader(_ group: TCCAppGroup) -> some View {
        HStack(spacing: 6) {
            Text(group.title)
                .font(.system(size: 12, weight: .semibold))
            permissionBadge(Format.count(group.entries.count), color: .secondary)
            if group.isOrphan {
                permissionBadge(L10n.string("permissions.badge.orphan"), color: .orange)
            }
            if group.isApple {
                permissionBadge("Apple", color: .secondary)
            } else if group.isTessera {
                permissionBadge(L10n.string("app.title"), color: .blue)
            }
            Spacer(minLength: 8)
            Text(group.subtitle)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    private func entryRow(_ entry: TCCEntry, showService: Bool) -> some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(showService ? entry.descriptor.title : (entry.appName ?? entry.client))
                        .font(.system(size: 12.5, weight: .medium))
                        .lineLimit(1)
                    permissionBadge(authTitle(entry.authState), color: authColor(entry.authState))
                    permissionBadge(scopeTitle(entry.scope), color: .secondary)
                    if entry.isHighRiskDormant {
                        permissionBadge(L10n.string("permissions.badge.dormant"), color: .red)
                    }
                    if entry.isOrphan {
                        permissionBadge(L10n.string("permissions.badge.orphan"), color: .orange)
                    } else if entry.isUnverified {
                        permissionBadge(L10n.string("permissions.badge.unverified"), color: .secondary)
                    }
                    if entry.isApple {
                        permissionBadge("Apple", color: .secondary)
                    } else if entry.isTessera {
                        permissionBadge(L10n.string("app.title"), color: .blue)
                    }
                }
                HStack(spacing: 8) {
                    Text(showService ? entry.rawService : entry.client)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let target = entry.indirectObject {
                        Text("→ \(target)")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
            }
            Spacer(minLength: 8)
            if entry.canResetClient {
                Button(L10n.string("permissions.action.resetShort")) {
                    permissions.requestResetApp(entry)
                }
                .buttonStyle(.borderless)
                .font(.system(size: 11.5))
                .foregroundStyle(.red)
            } else if entry.isOrphan {
                Button(L10n.string("permissions.action.openPane")) {
                    TCCAuditService.openPrivacySettings(for: entry.descriptor)
                }
                .buttonStyle(.borderless)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 3)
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
                L10n.string("apps.empty.title"),
                systemImage: "magnifyingglass",
                description: Text(L10n.string("apps.empty.message"))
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
            Text(L10n.format("permissions.status.orphans", Format.count(permissions.orphanCount)))
                .foregroundStyle(permissions.orphanCount > 0 ? Color.orange : Color.secondary)
            Text(L10n.format("permissions.status.dormant", Format.count(permissions.highRiskDormantCount)))
                .foregroundStyle(permissions.highRiskDormantCount > 0 ? Color.red : Color.secondary)
            Spacer(minLength: 8)
            Text(L10n.string("permissions.status.readonlyNote"))
            if permissions.isScanning && !permissions.report.entries.isEmpty {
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

// MARK: - Inspector

struct PermissionsInspectorView: View {
    let model: AppModel

    private var permissions: PermissionsModel { model.permissions }

    var body: some View {
        if let entry = permissions.selectedEntry {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(entry.appName ?? entry.client)
                            .font(.system(size: 15, weight: .semibold))
                            .lineLimit(2)
                        HStack(spacing: 6) {
                            permissionBadge(authTitle(entry.authState), color: authColor(entry.authState))
                            permissionBadge(entry.descriptor.title, color: entry.descriptor.isHighRisk ? .orange : .secondary)
                        }
                    }
                    .padding(.vertical, 4)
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
                    if let path = permissions.revealablePath(for: entry) {
                        Text(path)
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                            .lineLimit(4)
                    }
                    HStack {
                        Button(L10n.string("permissions.action.openPane")) {
                            TCCAuditService.openPrivacySettings(for: entry.descriptor)
                        }
                        if let path = permissions.revealablePath(for: entry) {
                            Button(L10n.string("action.revealInFinder")) { FinderService.reveal(path) }
                        }
                    }
                    .controlSize(.small)

                    if entry.canResetClient {
                        Button(role: .destructive) {
                            permissions.requestResetApp(entry)
                        } label: {
                            Label(L10n.string("permissions.action.resetApp"), systemImage: "arrow.counterclockwise")
                        }
                        .controlSize(.small)
                    } else if entry.isOrphan, entry.descriptor.resetName != nil {
                        Button(role: .destructive) {
                            permissions.requestResetWholeService(entry.descriptor)
                        } label: {
                            Label(L10n.string("permissions.action.resetService"), systemImage: "exclamationmark.arrow.circlepath")
                        }
                        .controlSize(.small)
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
        .frame(width: 540)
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
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text("/usr/bin/tccutil reset \(serviceName) \(entry.client)")
                .font(.system(size: 11.5, design: .monospaced))
                .textSelection(.enabled)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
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
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            if serviceName == "SystemPolicyAllFiles" {
                Label(L10n.string("permissions.reset.fdaSelfWarning"), systemImage: "lock.shield")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("/usr/bin/tccutil reset \(serviceName)")
                .font(.system(size: 11.5, design: .monospaced))
                .textSelection(.enabled)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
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
        .font(.system(size: 10, weight: .medium))
        .padding(.horizontal, 5)
        .padding(.vertical, 1)
        .background(color.opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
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
