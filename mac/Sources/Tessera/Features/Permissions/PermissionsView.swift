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
                FullDiskAccessGuideCard(system: model.system)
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
