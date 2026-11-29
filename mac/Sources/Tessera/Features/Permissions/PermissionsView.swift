import SwiftUI

/// «Permissions» section: v0.3 placeholder with the Full Disk Access check.
struct PermissionsView: View {
    let model: AppModel

    var body: some View {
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
                FullDiskAccessCard(system: model.system)
                GroupBox {
                    VStack(alignment: .leading, spacing: 8) {
                        Label(L10n.string("permissions.roadmap.title"), systemImage: "calendar")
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
}

/// Full Disk Access status and guidance. Detection is a read-only probe.
struct FullDiskAccessCard: View {
    let system: SystemStatusModel

    var body: some View {
        GroupBox {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: granted ? "checkmark.shield" : "exclamationmark.shield")
                    .font(.system(size: 26))
                    .foregroundStyle(granted ? Color.green : Color.orange)
                VStack(alignment: .leading, spacing: 6) {
                    Text(L10n.string(granted ? "fda.card.granted" : "fda.card.missing"))
                        .font(.system(size: 13, weight: .semibold))
                    Text(L10n.string(granted ? "fda.card.grantedBody" : "fda.card.missingBody"))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        if !granted {
                            Button(L10n.string("fda.open")) { SystemStatusService.openFullDiskAccessSettings() }
                                .buttonStyle(.borderedProminent)
                        }
                        Button(L10n.string("fda.recheck")) { system.refresh() }
                    }
                    .controlSize(.small)
                    .padding(.top, 2)
                }
                Spacer(minLength: 0)
            }
            .padding(6)
        }
    }

    private var granted: Bool { system.hasFullDiskAccess == true }
}

struct PermissionsInspectorView: View {
    let model: AppModel

    var body: some View {
        ContentUnavailableView(
            L10n.string("permissions.inspector"),
            systemImage: "lock.shield",
            description: Text(L10n.string("permissions.inspector.hint"))
        )
    }
}
