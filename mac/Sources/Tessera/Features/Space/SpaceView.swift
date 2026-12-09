import AppKit
import SwiftUI

/// «Space» section: breadcrumb, depth, location and the Metal treemap.
struct SpaceView: View {
    let model: AppModel

    private var space: SpaceModel { model.space }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if space.visualStyle == .glass && !space.isAwaitingAccess && space.hasTree {
                glassLegendStrip
                Divider()
            }
            ZStack(alignment: .bottom) {
                if space.isAwaitingAccess {
                    accessGate
                } else if case .volumeDisconnected(let path) = space.phase {
                    disconnectedVolumeView(path: path)
                } else {
                    canvas
                    if space.isCurrentFocusEmptyDirectory {
                        emptyDirectoryOverlay
                    }
                    statusOverlay
                }
            }
            .overlay(alignment: .topTrailing) {
                if space.showsSearchResults && !space.isAwaitingAccess {
                    searchResultsOverlay
                }
            }
        }
        .sheet(
            isPresented: Binding(
                get: { space.isPresentingTrashReview },
                set: { if !$0 { space.dismissTrashFlow() } }
            )
        ) {
            SpaceTrashReviewSheet(space: space)
        }
    }

    /// Shown instead of scanning when Full Disk Access is missing, so macOS
    /// never prompts for Desktop, Documents, Downloads… one after another.
    private var accessGate: some View {
        ScrollView {
            VStack(spacing: 0) {
                if space.fullDiskAccess == nil {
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
                        context: .space,
                        onChooseFolder: { space.chooseFolder() },
                        onShowDemo: { space.load(.demo) }
                    )
                    .frame(maxWidth: 600)
                    .padding(28)
                }
            }
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 10) {
            viewModeControl
            if space.viewMode == .folders {
                locationMenu
            }
            navigationButtons
            breadcrumb
            Spacer(minLength: 8)
            styleControl
            depthControl
            Button {
                space.resetZoom()
            } label: {
                Image(systemName: "arrow.up.left.and.down.right.magnifyingglass")
            }
            .buttonStyle(.borderless)
            .help(L10n.string("action.resetZoom"))
            Button {
                space.rescan()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .disabled((space.viewMode == .folders && space.location == .demo) || space.isScanning)
            .help(L10n.string("action.rescan"))
        }
        .padding(.horizontal, 12)
        .frame(height: 40)
    }

    private var viewModeControl: some View {
        Picker(
            L10n.string("space.viewMode.title"),
            selection: Binding(get: { space.viewMode }, set: { space.setViewMode($0) })
        ) {
            ForEach(SpaceViewMode.allCases) { mode in
                Text(mode.title).tag(mode)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .controlSize(.small)
        .frame(width: 112)
        .help(L10n.string("space.viewMode.title"))
    }

    private var locationMenu: some View {
        Menu {
            Button(SpaceLocation.home.title) { space.load(.home) }
            Button(SpaceLocation.startupDisk.title) { space.load(.startupDisk) }
            if SpaceLocation.codeDirectoryExists {
                Button(SpaceLocation.code.title) { space.load(.code) }
            }
            if !space.externalVolumes.isEmpty {
                Divider()
                Section(L10n.string("space.location.externalVolumes")) {
                    ForEach(space.externalVolumes, id: \.path) { url in
                        Button {
                            space.load(.folder(url.path))
                        } label: {
                            Label(FileManager.default.displayName(atPath: url.path), systemImage: "externaldrive")
                        }
                    }
                }
            }
            Divider()
            Button(L10n.string("space.location.choose")) { space.chooseFolder() }
            Divider()
            Button(SpaceLocation.demo.title) { space.load(.demo) }
        } label: {
            Label(space.location.title, systemImage: locationSymbol)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help(L10n.string("space.location.help"))
    }

    private var locationSymbol: String {
        switch space.location {
        case .home: "house"
        case .startupDisk: "internaldrive"
        case .code: "chevron.left.forwardslash.chevron.right"
        case .folder(let path):
            ProtectedLocations.isSameOrInside(path, "/Volumes") ? "externaldrive" : "folder"
        case .demo: "square.grid.3x3"
        }
    }

    private func disconnectedVolumeView(path: String) -> some View {
        ContentUnavailableView {
            Label(L10n.string("space.volume.disconnectedTitle"), systemImage: "externaldrive.badge.xmark")
        } description: {
            Text(L10n.format("space.volume.disconnectedBody", path))
        } actions: {
            Button(L10n.string("space.location.home")) {
                space.load(.home)
            }
            .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyDirectoryOverlay: some View {
        ContentUnavailableView {
            Label(L10n.string("space.emptyDir.title"), systemImage: "folder")
        } description: {
            Text(L10n.string("space.emptyDir.body"))
        } actions: {
            if space.canGoUp {
                Button(L10n.string("action.goUp")) { space.goUp() }
            }
        }
        .padding(24)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var navigationButtons: some View {
        HStack(spacing: 2) {
            Button { space.goBack() } label: { Image(systemName: "chevron.left") }
                .disabled(!space.canGoBack)
                .help(L10n.string("action.back"))
            Button { space.goForward() } label: { Image(systemName: "chevron.right") }
                .disabled(!space.canGoForward)
                .help(L10n.string("action.forward"))
        }
        .buttonStyle(.borderless)
    }

    private var breadcrumb: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 2) {
                ForEach(Array(space.breadcrumb.enumerated()), id: \.element.id) { index, crumb in
                    if index > 0 {
                        Image(systemName: "chevron.compact.right")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                    }
                    Button {
                        space.setFocus(crumb.id)
                    } label: {
                        Text(crumb.name)
                            .font(.system(size: 12, weight: index == space.breadcrumb.count - 1 ? .semibold : .regular))
                            .lineLimit(1)
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(index == space.breadcrumb.count - 1 ? .primary : .secondary)
                }
            }
        }
        .frame(maxWidth: 520)
    }

    private var styleControl: some View {
        Picker(
            L10n.string("space.style.title"),
            selection: Binding(get: { space.visualStyle }, set: { space.visualStyle = $0 })
        ) {
            ForEach(TreemapVisualStyle.allCases) { style in
                Text(style.title).tag(style)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .controlSize(.small)
        .frame(width: 96)
        .help(L10n.string("space.style.help"))
    }

    private var glassLegendStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                if let focus = space.focusDetail {
                    Text("\(Format.bytes(focus.info.allocSize)) · \(L10n.format("space.files", Format.count(focus.info.fileCount)))")
                        .font(.system(size: 11, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    Divider().frame(height: 11)
                }
                ForEach(Self.legendItems, id: \.category) { item in
                    HStack(spacing: 4) {
                        RoundedRectangle(cornerRadius: 2)
                            .fill(item.color)
                            .frame(width: 8, height: 8)
                        Text(item.category.title)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.horizontal, 12)
        }
        .frame(height: 26)
        .background(.bar)
    }

    private static let legendItems: [(category: CoreCategory, color: Color)] = [
        (.code, Color(red: 0.310, green: 0.486, blue: 0.710)),
        (.build, Color(red: 0.620, green: 0.431, blue: 0.302)),
        (.cache, Color(red: 0.573, green: 0.533, blue: 0.306)),
        (.toolchain, Color(red: 0.255, green: 0.537, blue: 0.404)),
        (.application, Color(red: 0.463, green: 0.349, blue: 0.588)),
        (.media, Color(red: 0.569, green: 0.318, blue: 0.392)),
        (.document, Color(red: 0.412, green: 0.455, blue: 0.522)),
        (.sync, Color(red: 0.251, green: 0.506, blue: 0.549)),
    ]

    private var depthControl: some View {
        HStack(spacing: 6) {
            Text(L10n.string("space.depth"))
                .foregroundStyle(.secondary)
            Slider(
                value: Binding(
                    get: { Double(space.depthLimit == 0 ? SpaceModel.maxDepthSetting : space.depthLimit) },
                    set: {
                        let value = Int($0.rounded())
                        space.depthLimit = value >= SpaceModel.maxDepthSetting ? 0 : value
                    }),
                in: 1...Double(SpaceModel.maxDepthSetting),
                step: 1
            )
            .controlSize(.small)
            .frame(width: 110)
            Text(space.depthLimit == 0 ? L10n.string("space.depth.all") : "\(space.depthLimit)")
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 30, alignment: .leading)
        }
        .font(.system(size: 11))
        .help(L10n.string("space.depth.help"))
    }

    // MARK: Canvas

    @ViewBuilder private var canvas: some View {
        if let renderer = model.renderer {
            ZStack {
                if space.visualStyle == .glass {
                    GlassBackdropView()
                }
                TreemapView(
                    model: space,
                    renderer: renderer,
                    state: TreemapViewState(
                        treeVersion: space.treeVersion,
                        focus: space.focus,
                        maxDepth: space.layoutMaxDepth,
                        selected: space.selected,
                        searchText: space.searchText,
                        resetZoomRequest: space.resetZoomRequest,
                        visualStyle: space.visualStyle
                    )
                )
            }
        } else {
            ContentUnavailableView(
                L10n.string("status.noMetal"), systemImage: "exclamationmark.triangle",
                description: Text(L10n.string("status.noMetal.hint")))
        }
    }

    @ViewBuilder private var statusOverlay: some View {
        switch space.phase {
        case .scanning:
            StatusCapsule {
                ProgressView().controlSize(.small)
                Text(scanText)
                Button(L10n.string("action.cancel")) { space.cancelScan() }
                    .buttonStyle(.link)
            }
        case .loadingCache:
            StatusCapsule {
                ProgressView().controlSize(.small)
                Text(L10n.string("space.status.loadingCache"))
            }
        case .failed(let message):
            StatusCapsule {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text(message).lineLimit(2)
                Button(L10n.string("action.retry")) { space.rescan() }
                    .buttonStyle(.link)
            }
        case .ready where space.isFromCache:
            StatusCapsule {
                Image(systemName: "clock.arrow.circlepath").foregroundStyle(.secondary)
                Text(L10n.format("space.status.cached", Format.dateTime(space.cacheDate)))
                Button(L10n.string("action.rescan")) { space.rescan() }
                    .buttonStyle(.link)
            }
        case .ready where (space.check?.noPermissionDirectories ?? 0) > 0:
            StatusCapsule {
                Image(systemName: "lock.fill").foregroundStyle(.orange)
                Text(L10n.format("space.status.noPermission", Format.count(space.check?.noPermissionDirectories ?? 0)))
                Button(L10n.string("space.status.details")) {
                    space.inspectorTab = .check
                    model.showsInspector = true
                }
                .buttonStyle(.link)
            }
        case .idle, .ready, .awaitingAccess, .volumeDisconnected:
            EmptyView()
        }
    }

    private var scanText: String {
        let progress = space.progress
        return L10n.format(
            "space.status.scanning",
            Format.count(progress?.files ?? 0),
            Format.bytes(progress?.allocBytes ?? 0),
            Format.count(Int(space.filesPerSecond))
        )
    }

    // MARK: Full-tree search results overlay

    private var searchResultsOverlay: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                if space.isSearching {
                    ProgressView().controlSize(.small)
                    Text(L10n.string("space.search.searching"))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                } else {
                    Text(L10n.format("space.search.count", Format.count(space.searchResults.count)))
                        .font(.system(size: 11.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Button {
                    space.clearSearch()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(L10n.string("space.search.clear"))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            Divider()

            if space.searchResults.isEmpty && !space.isSearching {
                Text(L10n.string("space.search.empty"))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 20)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(space.searchResults) { hit in
                            Button {
                                space.reveal(searchResult: hit)
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: hit.isDirectory ? "folder.fill" : "doc")
                                        .font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                        .frame(width: 14)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(hit.name)
                                            .font(.system(size: 12, weight: .medium))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        if let path = hit.path {
                                            Text(path)
                                                .font(.system(size: 10.5, design: .monospaced))
                                                .foregroundStyle(.tertiary)
                                                .lineLimit(1)
                                                .truncationMode(.head)
                                        }
                                    }
                                    Spacer(minLength: 8)
                                    Text(Format.bytes(hit.allocSize))
                                        .font(.system(size: 11.5))
                                        .monospacedDigit()
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            Divider().padding(.leading, 34)
                        }
                    }
                }
                .frame(maxHeight: 280)
            }
        }
        .frame(width: 360)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.12)))
        .shadow(color: .black.opacity(0.18), radius: 14, y: 6)
        .padding(.top, 10)
        .padding(.trailing, 12)
    }
}

/// True behind-window macOS frosted glass vibrancy layer sitting underneath the
/// translucent Metal canvas when `.glass` visual style is active.
private struct GlassBackdropView: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        let dark = nsView.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        nsView.material = dark ? .hudWindow : .underWindowBackground
    }
}

/// Quiet floating status line at the bottom of the canvas.
private struct StatusCapsule<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: 8) { content }
            .font(.system(size: 12))
            .monospacedDigit()
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.regularMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08)))
            .padding(.bottom, 14)
    }
}

/// Inspector tabs: details, worth a look, space check.
struct SpaceInspectorView: View {
    let model: AppModel

    private var space: SpaceModel { model.space }

    var body: some View {
        VStack(spacing: 0) {
            Picker(
                L10n.string("space.tab.title"),
                selection: Binding(get: { space.inspectorTab }, set: { space.inspectorTab = $0 })
            ) {
                ForEach(SpaceModel.InspectorTab.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(10)
            Divider()
            switch space.inspectorTab {
            case .details: details
            case .suggestions: suggestions
            case .check: check
            }
            if space.hasMarkedItems {
                Divider()
                pendingTrashBar
            }
        }
    }

    private var pendingTrashBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "trash")
                .font(.system(size: 12))
                .foregroundStyle(.red)
            VStack(alignment: .leading, spacing: 1) {
                Text(
                    L10n.format(
                        "space.mark.barTitle", Format.count(space.markedItems.count),
                        Format.bytes(space.markedTotalBytes))
                )
                .font(.system(size: 11.5, weight: .semibold))
                .monospacedDigit()
                .lineLimit(1)
                Button(L10n.string("space.mark.clear")) { space.clearMarks() }
                    .buttonStyle(.link)
                    .font(.system(size: 10.5))
            }
            Spacer(minLength: 4)
            Button(L10n.string("space.mark.review")) { space.beginTrashReview() }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(.bar)
    }

    // MARK: Details

    @ViewBuilder private var details: some View {
        if !space.isAwaitingAccess, let detail = space.selectedDetail ?? space.focusDetail {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(detail.name)
                            .font(.system(size: 14, weight: .semibold))
                            .lineLimit(3)
                        Text(detail.info.category.title)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                    row("space.detail.alloc", Format.bytes(detail.info.allocSize))
                    row("space.detail.logical", Format.bytes(detail.info.logicalSize))
                    row("space.detail.share", Format.percent(detail.shareOfFocus))
                    if let parent = detail.shareOfParent {
                        row("space.detail.shareOfParent", Format.percent(parent))
                    }
                    if detail.info.isDirectory {
                        row("space.detail.files", Format.count(detail.info.fileCount))
                    }
                    row("space.detail.modified", Format.dateTime(detail.info.modified))
                }
                if !flags(detail.info).isEmpty {
                    Section(L10n.string("space.detail.flags")) {
                        ForEach(flags(detail.info), id: \.self) { Text($0).font(.system(size: 12)) }
                    }
                }
                if let path = detail.path {
                    Section(L10n.string("space.detail.path")) {
                        Text(path)
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                            .lineLimit(5)
                        HStack(spacing: 6) {
                            Button(L10n.string("action.revealInFinder")) { FinderService.reveal(path) }
                            Button(L10n.string("action.quickLook")) { space.quickLook(node: detail.id) }
                            Button(L10n.string("action.copyPath")) { FinderService.copyPath(path) }
                        }
                        .controlSize(.small)
                        HStack(spacing: 6) {
                            if space.canDrill(into: detail.id) {
                                Button(L10n.string("action.drillIn")) { space.drill(into: detail.id) }
                            }
                            markButton(for: detail)
                        }
                        .controlSize(.small)
                    }
                }
            }
            .formStyle(.grouped)
        } else {
            placeholder("space.inspector.empty", symbol: "rectangle.split.3x3")
        }
    }

    @ViewBuilder private func markButton(for detail: SpaceNodeDetail) -> some View {
        let state = space.markState(for: detail.id)
        switch state {
        case .marked:
            Button(L10n.string("space.mark.unmark")) { space.toggleMark(node: detail.id) }
        case .coveredByAncestor:
            Button(L10n.string("space.mark.covered")) {}
                .disabled(true)
        case .unmarked:
            if space.canMark(node: detail.id) {
                Button(role: .destructive) {
                    space.toggleMark(node: detail.id)
                } label: {
                    Text(L10n.string("space.mark.mark"))
                }
            }
        }
    }

    private func flags(_ info: CoreNodeInfo) -> [String] {
        var result: [String] = []
        if info.isCleanable { result.append(L10n.string("space.flag.cleanable")) }
        if info.isNoPermission { result.append(L10n.string("space.flag.noPermission")) }
        if info.isDataless { result.append(L10n.string("space.flag.dataless")) }
        return result
    }

    // MARK: Worth a look

    @ViewBuilder private var suggestions: some View {
        if space.suggestions.isEmpty {
            placeholder(
                space.isScanning ? "space.suggestions.waiting" : "space.suggestions.empty", symbol: "lightbulb")
        } else {
            List {
                Section {
                    ForEach(space.suggestions) { suggestion in
                        SuggestionRow(suggestion: suggestion) {
                            if let node = suggestion.nodeIDs.first { space.reveal(node: node) }
                        }
                    }
                } header: {
                    Text(
                        L10n.format(
                            "space.suggestions.header", Format.count(space.suggestions.count),
                            Format.bytes(space.suggestions.reduce(0) { $0 &+ $1.allocSize })))
                }
            }
            .listStyle(.inset)
        }
    }

    // MARK: Space check

    @ViewBuilder private var check: some View {
        if let check = space.check {
            Form {
                Section(L10n.string("space.check.scan")) {
                    row("space.check.scanned", Format.bytes(check.scannedBytes))
                    row("space.check.logical", Format.bytes(check.logicalBytes))
                    row("space.check.files", Format.count(check.files))
                    row(
                        "space.check.noPermission",
                        check.noPermissionDirectories.map { Format.count($0) } ?? "…")
                }
                if let volume = check.volume {
                    Section(L10n.format("space.check.volume", volume.name)) {
                        row("space.check.total", Format.bytes(volume.totalBytes))
                        row("space.check.used", Format.bytes(volume.usedBytes))
                        row("space.check.available", Format.bytes(volume.availableBytes))
                        row("space.check.purgeable", Format.bytes(volume.purgeableBytes))
                        if let rest = check.unaccountedBytes {
                            row("space.check.unaccounted", Format.bytes(rest))
                        }
                    }
                    Section {
                        Text(L10n.string("space.check.explanation"))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }
                if let snapshots = check.apfsSnapshots {
                    Section(L10n.string("space.check.snapshots")) {
                        row("space.check.snapshotCount", Format.count(snapshots.count))
                        ForEach(snapshots.prefix(8)) { snap in
                            LabeledContent(Format.dateTime(snap.date)) {
                                Text(L10n.string("space.check.snapshotLocal"))
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        if snapshots.count > 8 {
                            Text(L10n.format("space.check.snapshotMore", Format.count(snapshots.count - 8)))
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        Button(L10n.string("space.check.openDiskUtility")) {
                            let url = URL(fileURLWithPath: "/System/Applications/Utilities/Disk Utility.app")
                            NSWorkspace.shared.open(url)
                        }
                        .controlSize(.small)
                        Text(L10n.string("space.check.snapshotsHint"))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                } else if check.apfsSnapshotsFailed {
                    Section(L10n.string("space.check.snapshots")) {
                        Text(L10n.string("space.check.snapshotsUnavailable"))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }
                if (check.noPermissionDirectories ?? 0) > 0 && model.system.hasFullDiskAccess == false {
                    Section {
                        Button(L10n.string("fda.open")) { SystemStatusService.openFullDiskAccessSettings() }
                    } footer: {
                        Text(L10n.string("fda.hint")).font(.system(size: 11))
                    }
                }
            }
            .formStyle(.grouped)
        } else {
            placeholder("space.check.empty", symbol: "checklist")
        }
    }

    // MARK: Helpers

    private func row(_ key: String, _ value: String) -> some View {
        LabeledContent(L10n.string(key)) {
            Text(value)
                .font(.system(size: 12))
                .monospacedDigit()
                .textSelection(.enabled)
        }
    }

    private func placeholder(_ key: String, symbol: String) -> some View {
        ContentUnavailableView(L10n.string(key), systemImage: symbol)
            .frame(maxHeight: .infinity)
    }
}

private struct SuggestionRow: View {
    let suggestion: CoreSuggestion
    let locate: () -> Void

    var body: some View {
        let chinese = L10n.isChinese
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline) {
                Text(suggestion.name(chinese: chinese))
                    .font(.system(size: 12, weight: .semibold))
                Spacer(minLength: 6)
                Text(Format.bytes(suggestion.allocSize))
                    .font(.system(size: 12))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Text(suggestion.reason(chinese: chinese))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 6) {
                Text(L10n.string(suggestion.regenerable ? "space.suggestion.regenerable" : "space.suggestion.notRegenerable"))
                    .font(.system(size: 10, weight: .medium))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        (suggestion.regenerable ? Color.green : Color.orange).opacity(0.14),
                        in: RoundedRectangle(cornerRadius: 4))
                Text(L10n.format("space.suggestion.items", Format.count(suggestion.nodeIDs.count)))
                    .font(.system(size: 10))
                    .monospacedDigit()
                    .foregroundStyle(.tertiary)
                Spacer(minLength: 0)
                Button(L10n.string("action.locate"), action: locate)
                    .buttonStyle(.link)
                    .font(.system(size: 11))
            }
            let how = suggestion.regenerateHow(chinese: chinese)
            if !how.isEmpty {
                Text(how)
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 4)
    }
}
