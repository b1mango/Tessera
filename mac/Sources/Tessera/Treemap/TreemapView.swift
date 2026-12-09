import AppKit
import CTesseraCore
import QuartzCore
@preconcurrency import QuickLookUI
import SwiftUI

/// Model values that require the canvas to update. Read in the parent body,
/// so SwiftUI calls `updateNSView` exactly when one of them changes.
struct TreemapViewState: Equatable {
    var treeVersion = 0
    var focus = CoreTree.rootNode
    var maxDepth: UInt16 = 0
    var selected: UInt32?
    var searchText = ""
    var resetZoomRequest = 0
    var visualStyle: TreemapVisualStyle = .glass
}

/// SwiftUI wrapper for the Metal treemap canvas.
struct TreemapView: NSViewRepresentable {
    let model: SpaceModel
    let renderer: Renderer
    let state: TreemapViewState

    func makeNSView(context: Context) -> TreemapNSView {
        TreemapNSView(model: model, renderer: renderer)
    }

    func updateNSView(_ nsView: TreemapNSView, context: Context) {
        nsView.apply(state)
    }
}

/// Layer-backed AppKit canvas: Rust Squarified layout drawn by Metal in one
/// instanced call, Core Graphics labels on top, ⌘+wheel / pinch zoom around
/// the pointer animated by `NSView.displayLink` at up to 120 Hz, and
/// progressive drill-in / pop-out driven by `TreemapZoomController`.
final class TreemapNSView: NSView {
    private let model: SpaceModel
    private let renderer: Renderer
    private let metalLayer = CAMetalLayer()
    private let labels = TreemapLabelsView()
    private let hoverCard = TreemapHoverCard()

    private var state = TreemapViewState()
    private var layoutHandle: CoreLayout?
    private var layoutTree: CoreTree?
    private var layoutTreeVersion = 0
    private var layoutFocus = CoreTree.rootNode
    private var layoutDepth: UInt16 = 0
    private var layoutSize: CGSize = .zero
    private var lastScale: CGFloat = 0
    private var hitGrid: HitGrid?
    private var aggregates: [Int: CoreAggregate] = [:]
    /// Indices of the focus's direct children (depth 1).
    private var topLevel: [Int] = []
    private var labelCache: [UInt32: (name: String, size: String)] = [:]

    private var zoom = TreemapZoomController()
    private var link: CADisplayLink?
    private var lastTimestamp: CFTimeInterval?
    private var hoveredIndex: Int?
    private var mouseLocation: SIMD2<Float>?

    init(model: SpaceModel, renderer: Renderer) {
        self.model = model
        self.renderer = renderer
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        configureLayer()

        labels.frame = bounds
        labels.autoresizingMask = [.width, .height]
        labels.drawHandler = { [unowned self] in self.drawLabels() }
        addSubview(labels)
        hoverCard.isHidden = true
        addSubview(hoverCard)

        addTrackingArea(
            NSTrackingArea(
                rect: .zero,
                options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                owner: self
            ))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func makeBackingLayer() -> CALayer { metalLayer }
    override var isOpaque: Bool { state.visualStyle == .classic }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { !ModalKeyboardGate.isSettingsPresented }

    private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    private var backingScale: CGFloat { window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2 }
    private var viewportSize: SIMD2<Float> { SIMD2(Float(bounds.width), Float(bounds.height)) }

    private func configureLayer() {
        metalLayer.device = renderer.device
        metalLayer.pixelFormat = Renderer.pixelFormat
        metalLayer.framebufferOnly = true
        metalLayer.isOpaque = true
        metalLayer.presentsWithTransaction = true
        metalLayer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        applyTheme()
    }

    // MARK: Lifecycle and geometry

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        refreshGeometry()
    }

    override func layout() {
        super.layout()
        refreshGeometry()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            // CADisplayLink retains its target; release it with the window.
            link?.invalidate()
            link = nil
        } else {
            refreshGeometry(force: true)
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        refreshGeometry(force: true)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTheme()
        render()
    }

    private func refreshGeometry(force: Bool = false) {
        let size = bounds.size
        let scale = backingScale
        guard size.width >= 1, size.height >= 1 else { return }
        guard force || size != layoutSize || scale != lastScale else { return }
        lastScale = scale
        metalLayer.contentsScale = scale
        metalLayer.drawableSize = CGSize(width: size.width * scale, height: size.height * scale)
        // The model may have moved the focus before the view had a size.
        relayout(focus: state.focus)
        zoom.snap(to: .identity)
        render()
    }

    // MARK: Model sync

    func apply(_ new: TreemapViewState) {
        // SwiftUI also calls this for unrelated changes (scan progress).
        guard new != state || layoutHandle == nil else { return }
        let old = state
        state = new
        let tree = model.tree
        let rootChanged = tree?.rootPath != layoutTree?.rootPath || (tree == nil) != (layoutTree == nil)
        let focusChanged = new.focus != layoutFocus

        if new.treeVersion != old.treeVersion || focusChanged || new.maxDepth != layoutDepth || layoutHandle == nil {
            if focusChanged && !rootChanged && tree === layoutTree {
                transition(to: new.focus)
            } else {
                relayout(focus: new.focus)
                if rootChanged || focusChanged { zoom.snap(to: .identity) }
            }
        } else if new.searchText != old.searchText {
            uploadInstances()
        }
        if new.resetZoomRequest != old.resetZoomRequest {
            zoom.reset()
            startAnimating()
        }
        applyTheme()
        updateHover()
        render()
    }

    /// Animated focus change requested by the model (click, key, breadcrumb).
    private func transition(to focus: UInt32) {
        guard let tree = layoutTree else {
            relayout(focus: focus)
            return
        }
        let oldFocus = layoutFocus
        let goingDown = tree.ancestry(of: focus).contains(oldFocus)
        let screenRect = goingDown ? rect(of: focus).map(screenRect(of:)) : nil
        relayout(focus: focus)
        if reduceMotion {
            zoom.snap(to: .identity)
            fade()
            return
        }
        if let screenRect {
            zoom.startTransition(fromScreenRect: screenRect, canPop: focus != CoreTree.rootNode)
        } else if tree.ancestry(of: oldFocus).contains(focus), let childRect = rect(of: oldFocus) {
            zoom.snap(to: .identity)
            zoom.rebaseAfterPop(childRect: childRect, parentCanPop: focus != CoreTree.rootNode)
        } else {
            zoom.snap(to: .identity)
            fade()
            return
        }
        startAnimating()
    }

    private func fade() {
        let fade = CATransition()
        fade.type = .fade
        fade.duration = 0.18
        metalLayer.add(fade, forKey: "fade")
    }

    // MARK: Layout

    private func relayout(focus: UInt32) {
        let size = bounds.size
        guard size.width >= 1, size.height >= 1 else { return }
        let tree = model.tree
        if tree !== layoutTree { labelCache.removeAll(keepingCapacity: true) }
        layoutTree = tree
        layoutTreeVersion = state.treeVersion
        layoutFocus = focus
        layoutDepth = state.maxDepth
        layoutSize = size
        zoom.viewport = viewportSize
        zoom.canPop = focus != CoreTree.rootNode

        let layout = tree?.computeViewLayout(
            root: focus, width: Float(size.width), height: Float(size.height), maxDepth: layoutDepth,
            minSizePt: SpaceModel.minSizePt)
        layoutHandle = layout
        aggregates.removeAll(keepingCapacity: true)
        topLevel.removeAll(keepingCapacity: true)
        hitGrid = nil
        if let layout {
            layout.withRectsBuffer { rects in
                for index in rects.indices {
                    let rect = rects[index]
                    if rect.isAggregate, let aggregate = layout.aggregate(at: index) { aggregates[index] = aggregate }
                    if rect.depth == 1 { topLevel.append(index) }
                }
                hitGrid = HitGrid(
                    rects: rects, bounds: CGRect(origin: .zero, size: size), columns: 96, rows: 64)
            }
        }
        hoveredIndex = nil
        renderer.hoveredNode = Renderer.noHoveredNode
        uploadInstances()
    }

    /// Uploads the layout and marks search hits in the instance flags.
    private func uploadInstances() {
        guard let layoutHandle else {
            renderer.setInstances(nil, count: 0)
            return
        }
        renderer.upload(layoutHandle)
        let query = state.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }
        renderer.updateInstanceFlags { _, rect in
            if rect.depth == 0 { return rect.flags }
            if rect.isAggregate { return rect.flags | TsRect.dimmedFlag }
            let name = labelText(for: rect.node).name
            return name.localizedCaseInsensitiveContains(query)
                ? rect.flags | TsRect.matchFlag : rect.flags | TsRect.dimmedFlag
        }
    }

    private func rect(of node: UInt32) -> CGRect? {
        layoutHandle?.withRectsBuffer { rects in
            rects.first { $0.node == node && !$0.isAggregate }.map(\.cgRect)
        }
    }

    private func screenRect(of rect: CGRect) -> CGRect {
        let camera = zoom.camera
        let origin = camera.toScreen(SIMD2(Float(rect.minX), Float(rect.minY)))
        return CGRect(
            x: CGFloat(origin.x), y: CGFloat(origin.y),
            width: rect.width * CGFloat(camera.zoom), height: rect.height * CGFloat(camera.zoom))
    }

    private func labelText(for node: UInt32) -> (name: String, size: String) {
        if let cached = labelCache[node] { return cached }
        guard let tree = layoutTree else { return ("", "") }
        let name = node == layoutFocus ? model.displayName(of: node, in: tree) : (tree.nodeName(node) ?? "")
        let size = tree.nodeInfo(node).map { Format.bytes($0.allocSize) } ?? ""
        labelCache[node] = (name, size)
        return (name, size)
    }

    // MARK: Rendering

    private func applyTheme() {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let glass = state.visualStyle == .glass
        var theme = Renderer.Theme.make(dark: dark, style: state.visualStyle)
        theme.selectedNode = state.selected ?? Renderer.noHoveredNode
        metalLayer.isOpaque = !glass
        if renderer.theme != theme {
            renderer.theme = theme
            metalLayer.backgroundColor =
                glass
                ? CGColor(red: 0, green: 0, blue: 0, alpha: 0)
                : CGColor(
                    srgbRed: CGFloat(theme.canvas.x), green: CGFloat(theme.canvas.y), blue: CGFloat(theme.canvas.z),
                    alpha: 1)
        }
        labels.updateAppearance(dark: dark, glass: glass)
    }

    private func render() {
        guard layoutSize.width >= 1, layoutSize.height >= 1, lastScale > 0 else { return }
        renderer.camera = zoom.camera
        renderer.draw(in: metalLayer, viewport: layoutSize, scale: lastScale)
        labels.needsDisplay = true
    }

    // MARK: Animation

    private func startAnimating() {
        if link == nil {
            let link = displayLink(target: self, selector: #selector(tick(_:)))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
            link.add(to: .main, forMode: .common)
            self.link = link
        }
        if link?.isPaused ?? true { lastTimestamp = nil }
        link?.isPaused = false
    }

    @objc private func tick(_ link: CADisplayLink) {
        let now = link.targetTimestamp
        let dt = Float(min(max(now - (lastTimestamp ?? link.timestamp), 0), 1.0 / 20))
        lastTimestamp = now
        let moving = zoom.step(dt: dt, reduceMotion: reduceMotion)
        render()
        updateHover()
        if !moving {
            link.isPaused = true
            lastTimestamp = nil
            settle()
        }
    }

    /// After the camera stops: spring back from a partial zoom-out.
    private func settle() {
        if zoom.camera.zoom < 1 {
            zoom.reset()
            startAnimating()
        }
    }

    // MARK: Zoom input

    private func canvasPoint(_ event: NSEvent) -> SIMD2<Float> {
        let point = convert(event.locationInWindow, from: nil)
        return SIMD2(Float(point.x), Float(point.y))
    }

    override func scrollWheel(with event: NSEvent) {
        let point = canvasPoint(event)
        if event.modifierFlags.contains(.command) {
            let delta = Float(event.scrollingDeltaY)
            guard delta != 0 else { return }
            zoom.scroll(
                deltaY: delta, isDirectionInverted: event.isDirectionInvertedFromDevice,
                hasPreciseDeltas: event.hasPreciseScrollingDeltas, at: point)
            applyProgressiveTransition()
            startAnimating()
        } else if zoom.target.zoom > 1 {
            let scale: Float = event.hasPreciseScrollingDeltas ? 1 : 12
            zoom.pan(by: SIMD2(Float(event.scrollingDeltaX), Float(event.scrollingDeltaY)) * scale)
            render()
            updateHover()
        } else {
            super.scrollWheel(with: event)
        }
    }

    override func magnify(with event: NSEvent) {
        zoom.magnify(Float(event.magnification), at: canvasPoint(event))
        applyProgressiveTransition()
        startAnimating()
    }

    override func smartMagnify(with event: NSEvent) {
        if zoom.target.zoom > 1.05 {
            zoom.reset()
        } else {
            zoom.zoom(by: 2, around: canvasPoint(event))
        }
        startAnimating()
    }

    /// Drills into the directory under the pointer, or pops to the parent,
    /// when the zoom target crosses a threshold. The camera is re-based so the
    /// switch is seamless and the new Rust layout keeps zooming smoothly.
    private func applyProgressiveTransition() {
        guard let tree = layoutTree else { return }
        let candidate = drillCandidate(at: zoom.anchor)
        switch zoom.pendingTransition(canDrill: candidate != nil) {
        case .drill:
            guard let candidate else { return }
            model.drill(into: candidate.node)
            guard model.focus == candidate.node else { return }
            relayout(focus: candidate.node)
            zoom.rebaseAfterDrill(childRect: candidate.rect)
        case .pop:
            guard let parent = tree.nodeInfo(layoutFocus)?.parent else { return }
            let old = layoutFocus
            model.goUp()
            guard model.focus == parent else { return }
            relayout(focus: parent)
            if let childRect = rect(of: old) {
                zoom.rebaseAfterPop(childRect: childRect, parentCanPop: parent != CoreTree.rootNode)
            } else {
                zoom.snap(to: .identity)
            }
        case .none:
            return
        }
        state.focus = layoutFocus
        state.selected = model.selected
        applyTheme()
        render()
    }

    /// The focus's direct child directory under a screen point, if it has children.
    private func drillCandidate(at point: SIMD2<Float>) -> (node: UInt32, rect: CGRect)? {
        guard let layoutHandle, let tree = layoutTree else { return nil }
        let layoutPoint = zoom.target.toLayout(point)
        return layoutHandle.withRectsBuffer { rects in
            for index in topLevel where index < rects.count {
                let rect = rects[index]
                guard rect.contains(layoutPoint) else { continue }
                guard rect.isDirectory, !rect.isAggregate, tree.nodeInfo(rect.node)?.hasChildren == true else {
                    return nil
                }
                return (rect.node, rect.cgRect)
            }
            return nil
        }
    }

    // MARK: Pointer and keyboard

    private func hitIndex(at point: SIMD2<Float>) -> Int? {
        guard let hitGrid, let layoutHandle else { return nil }
        return layoutHandle.withRectsBuffer { hitGrid.hitTest(screenPoint: point, camera: zoom.camera, in: $0) }
    }

    private func rectInfo(_ index: Int) -> TsRect? {
        layoutHandle?.withRectsBuffer { rects in rects.indices.contains(index) ? rects[index] : nil }
    }

    /// Node a click refers to: aggregates stand for their parent directory.
    private func node(forIndex index: Int?) -> UInt32? {
        guard let index, let rect = rectInfo(index) else { return nil }
        if rect.isAggregate { return aggregates[index]?.parent }
        return rect.node
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let point = canvasPoint(event)
        let index = hitIndex(at: point)
        guard let node = node(forIndex: index) else {
            model.select(nil)
            return
        }
        if event.clickCount >= 2 {
            if model.canDrill(into: node) {
                model.drill(into: node)
            } else if let candidate = drillCandidate(at: point) {
                model.drill(into: candidate.node)
            }
            return
        }
        model.select(node == layoutFocus ? nil : node)
    }

    override func mouseMoved(with event: NSEvent) {
        mouseLocation = canvasPoint(event)
        updateHover()
    }

    override func mouseExited(with event: NSEvent) {
        mouseLocation = nil
        updateHover()
    }

    override func swipe(with event: NSEvent) {
        if event.deltaX > 0 { model.goUp() } else if event.deltaX < 0 { model.goForward() }
    }

    override func keyDown(with event: NSEvent) {
        if ModalKeyboardGate.isSettingsPresented {
            if event.keyCode == 53 { super.keyDown(with: event) }
            return
        }
        let command = event.modifierFlags.contains(.command)
        let modifiers = event.modifierFlags.intersection([.command, .control, .option])
        switch event.keyCode {
        case 36, 76:  // return, enter
            if let selected = model.selected, model.canDrill(into: selected) { model.drill(into: selected) }
        case 49 where modifiers.isEmpty:  // space: Quick Look
            model.quickLook()
        case 51 where command:  // ⌘⌫: mark or unmark selected item
            model.toggleMarkSelection()
        case 51:  // ⌫: enclosing folder
            model.goUp()
        case 53:  // escape
            if zoom.target.zoom != 1 {
                zoom.reset()
                startAnimating()
            } else {
                model.select(nil)
            }
        case 33 where command:  // ⌘[
            model.goBack()
        case 30 where command:  // ⌘]
            model.goForward()
        case 29 where command:  // ⌘0
            zoom.reset()
            startAnimating()
        case 123: moveSelection(SIMD2(-1, 0))
        case 124: moveSelection(SIMD2(1, 0))
        case 125: moveSelection(SIMD2(0, 1))
        case 126: moveSelection(SIMD2(0, -1))
        default:
            super.keyDown(with: event)
        }
    }

    /// Arrow keys: nearest block at the same depth in that direction.
    private func moveSelection(_ direction: SIMD2<Float>) {
        guard let layoutHandle else { return }
        let next: UInt32? = layoutHandle.withRectsBuffer { rects in
            let current = model.selected.flatMap { selected in rects.firstIndex { $0.node == selected && !$0.isAggregate } }
            guard let current else { return topLevel.first.map { rects[$0].node } }
            let from = rects[current].center
            let depth = rects[current].depth
            var best: (node: UInt32, score: Float)?
            for rect in rects where rect.depth == depth && !rect.isAggregate && rect.node != rects[current].node {
                let offset = rect.center - from
                let along = offset.x * direction.x + offset.y * direction.y
                guard along > 0.5 else { continue }
                let across = abs(offset.x * direction.y - offset.y * direction.x)
                let score = along + across * 2
                if best == nil || score < best!.score { best = (rect.node, score) }
            }
            return best?.node
        }
        if let next { model.select(next) }
    }

    // MARK: Hover card

    private func updateHover() {
        let index = mouseLocation.flatMap(hitIndex(at:))
        if index != hoveredIndex {
            hoveredIndex = index
            let rect = index.flatMap(rectInfo)
            let node = rect.flatMap { $0.isAggregate || $0.depth == 0 ? nil : $0.node } ?? Renderer.noHoveredNode
            if node != renderer.hoveredNode {
                renderer.hoveredNode = node
                if !(link.map { !$0.isPaused } ?? false) { render() }
            }
        }
        updateCard()
    }

    private func updateCard() {
        guard let point = mouseLocation, let index = hoveredIndex, let rect = rectInfo(index),
            let tree = layoutTree
        else {
            hoverCard.isHidden = true
            return
        }
        let focusSize = Double(tree.nodeInfo(layoutFocus)?.allocSize ?? 0)
        let title: String
        let bytes: UInt64
        var note: String
        if rect.isAggregate, let aggregate = aggregates[index] {
            title = L10n.format("treemap.aggregate", Format.count(aggregate.count))
            bytes = aggregate.allocSize
            note = L10n.string("treemap.aggregate.note")
        } else if let info = tree.nodeInfo(rect.node) {
            title = labelText(for: rect.node).name
            bytes = info.allocSize
            var notes = [info.category.title]
            if model.markState(for: rect.node) != .unmarked { notes.append(L10n.string("space.flag.marked")) }
            if info.isCleanable { notes.append(L10n.string("space.flag.cleanable")) }
            if info.isNoPermission { notes.append(L10n.string("space.flag.noPermission")) }
            if info.isDataless { notes.append(L10n.string("space.flag.dataless")) }
            if info.isDirectory { notes.append(L10n.format("space.files", Format.count(info.fileCount))) }
            note = notes.joined(separator: " · ")
        } else {
            hoverCard.isHidden = true
            return
        }
        let share = focusSize > 0 ? Format.percent(Double(bytes) / focusSize) : "—"
        if rect.depth == 0 { note = L10n.string("treemap.focus.note") }
        hoverCard.show(
            title: title, detail: "\(Format.bytes(bytes))  ·  \(share)", note: note,
            near: CGPoint(x: CGFloat(point.x), y: CGFloat(point.y)), in: bounds)
    }

    // MARK: Context menu

    private final class MenuTarget: NSObject {
        let node: UInt32
        let path: String?
        let treeVersion: Int

        init(node: UInt32, path: String?, treeVersion: Int) {
            self.node = node
            self.path = path
            self.treeVersion = treeVersion
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let tree = layoutTree, let node = node(forIndex: hitIndex(at: canvasPoint(event))),
            let info = tree.nodeInfo(node)
        else { return nil }
        let path = tree.nodePath(node)
        let target = MenuTarget(node: node, path: path, treeVersion: layoutTreeVersion)
        if layoutTreeVersion == model.treeVersion, node != layoutFocus { model.select(node) }
        let menu = NSMenu()
        if info.isDirectory && info.hasChildren && node != layoutFocus {
            menu.addItem(item(L10n.string("action.drillIn"), #selector(drillFromMenu(_:)), target))
        }
        if let path {
            menu.addItem(item(L10n.string("action.revealInFinder"), #selector(revealFromMenu(_:)), path))
            menu.addItem(item(L10n.string("action.quickLook"), #selector(quickLookFromMenu(_:)), path))
            menu.addItem(item(L10n.string("action.copyPath"), #selector(copyFromMenu(_:)), path))
            let markState = model.markState(forPath: path)
            if markState == .marked {
                menu.addItem(.separator())
                menu.addItem(item(L10n.string("space.mark.unmark"), #selector(toggleMarkFromMenu(_:)), target))
            } else if markState == .coveredByAncestor {
                menu.addItem(.separator())
                let covered = NSMenuItem(title: L10n.string("space.mark.covered"), action: nil, keyEquivalent: "")
                covered.isEnabled = false
                menu.addItem(covered)
            } else if model.location != .demo,
                model.trashService.rejection(for: URL(fileURLWithPath: path), resolveLinks: false) == nil
            {
                menu.addItem(.separator())
                menu.addItem(item(L10n.string("space.mark.mark"), #selector(toggleMarkFromMenu(_:)), target))
            }
        }
        if model.canGoUp {
            menu.addItem(.separator())
            menu.addItem(item(L10n.string("action.goUp"), #selector(upFromMenu(_:)), nil))
        }
        menu.addItem(.separator())
        menu.addItem(item(L10n.string("action.resetZoom"), #selector(resetFromMenu(_:)), nil))
        return menu
    }

    private func item(_ title: String, _ action: Selector, _ object: Any?) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.representedObject = object
        return item
    }

    @objc private func drillFromMenu(_ sender: NSMenuItem) {
        guard let target = sender.representedObject as? MenuTarget,
            let resolved = model.resolveNode(
                id: target.node, path: target.path, expectedVersion: target.treeVersion)
        else { return }
        model.drill(into: resolved)
    }

    @objc private func revealFromMenu(_ sender: NSMenuItem) {
        if let path = sender.representedObject as? String { FinderService.reveal(path) }
    }

    @objc private func quickLookFromMenu(_ sender: NSMenuItem) {
        window?.makeFirstResponder(self)
        if let path = sender.representedObject as? String { QuickLookService.shared.preview(path: path) }
    }

    @objc private func copyFromMenu(_ sender: NSMenuItem) {
        if let path = sender.representedObject as? String { FinderService.copyPath(path) }
    }

    @objc private func toggleMarkFromMenu(_ sender: NSMenuItem) {
        guard let target = sender.representedObject as? MenuTarget,
            let resolved = model.resolveNode(
                id: target.node, path: target.path, expectedVersion: target.treeVersion)
        else { return }
        model.toggleMark(node: resolved)
    }

    // MARK: Quick Look panel controller

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        true
    }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        guard let panel else { return }
        MainActor.assumeIsolated {
            QuickLookService.shared.beginControl(of: panel)
        }
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        guard let panel else { return }
        MainActor.assumeIsolated {
            QuickLookService.shared.endControl(of: panel)
        }
    }

    @objc private func upFromMenu(_ sender: NSMenuItem) {
        model.goUp()
    }

    @objc private func resetFromMenu(_ sender: NSMenuItem) {
        zoom.reset()
        startAnimating()
    }

    // MARK: Labels

    /// Names in directory title strips and on blocks large enough to read.
    private func drawLabels() {
        guard let layoutHandle else { return }
        let camera = zoom.camera
        let width = Float(bounds.width)
        let height = Float(bounds.height)
        var budget = zoom.isAnimating ? 220 : 480
        let styles = labels.styles
        layoutHandle.withRectsBuffer { rects in
            for index in rects.indices where budget > 0 {
                let rect = rects[index]
                let x = rect.x * camera.zoom + camera.pan.x
                let y = rect.y * camera.zoom + camera.pan.y
                let w = rect.w * camera.zoom
                let h = rect.h * camera.zoom
                guard w >= 36, h >= 12, x < width, y < height, x + w > 0, y + h > 0 else { continue }
                if rect.isDirectory && !rect.isAggregate {
                    let strip = min(18, rect.h * 0.25, rect.w * 0.30) * camera.zoom
                    guard strip >= 11 else { continue }
                    let text = labelText(for: rect.node)
                    let lineY = CGFloat(y + (min(strip, 22) - 14) * 0.5)
                    var available = CGFloat(w) - 10
                    if available > 120 {
                        let sizeWidth = (text.size as NSString).size(withAttributes: styles.secondary).width
                        let sizeRect = CGRect(
                            x: CGFloat(x + w) - 5 - sizeWidth, y: lineY, width: sizeWidth, height: 14)
                        (text.size as NSString).draw(in: sizeRect, withAttributes: styles.secondary)
                        available -= sizeWidth + 8
                    }
                    let nameRect = CGRect(x: CGFloat(x) + 5, y: lineY, width: max(available, 0), height: 14)
                    (text.name as NSString).draw(with: nameRect, options: styles.options, attributes: styles.title)
                } else {
                    guard w >= 46, h >= 22 else { continue }
                    let text: (name: String, size: String)
                    if rect.isAggregate, let aggregate = aggregates[index] {
                        text = (L10n.format("treemap.aggregate", Format.count(aggregate.count)),
                                Format.bytes(aggregate.allocSize))
                    } else {
                        text = labelText(for: rect.node)
                    }
                    let nameRect = CGRect(x: CGFloat(x) + 5, y: CGFloat(y) + 4, width: CGFloat(w) - 10, height: 14)
                    (text.name as NSString).draw(with: nameRect, options: styles.options, attributes: styles.body)
                    if h >= 38 {
                        let sizeRect = CGRect(
                            x: CGFloat(x) + 5, y: CGFloat(y) + 19, width: CGFloat(w) - 10, height: 14)
                        (text.size as NSString).draw(with: sizeRect, options: styles.options, attributes: styles.secondary)
                    }
                }
                budget -= 1
            }
        }
    }
}

extension TsRect {
    var cgRect: CGRect { CGRect(x: CGFloat(x), y: CGFloat(y), width: CGFloat(w), height: CGFloat(h)) }
    var center: SIMD2<Float> { SIMD2(x + w * 0.5, y + h * 0.5) }
}

/// Transparent overlay that draws labels for the canvas below.
final class TreemapLabelsView: NSView {
    struct Styles {
        var title: [NSAttributedString.Key: Any]
        var body: [NSAttributedString.Key: Any]
        var secondary: [NSAttributedString.Key: Any]
        let options: NSString.DrawingOptions = [.usesLineFragmentOrigin, .truncatesLastVisibleLine]
    }

    var drawHandler: (() -> Void)?
    private var isDark = true
    private var isGlass = true
    private(set) var styles = TreemapLabelsView.makeStyles(dark: true, glass: true)

    func updateAppearance(dark: Bool, glass: Bool) {
        if isDark != dark || isGlass != glass {
            isDark = dark
            isGlass = glass
            styles = Self.makeStyles(dark: dark, glass: glass)
        }
    }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        drawHandler?()
    }

    private static func makeStyles(dark: Bool, glass: Bool) -> Styles {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let primary: NSColor
        let secondary: NSColor
        if glass {
            primary =
                dark
                ? NSColor(srgbRed: 0.91, green: 0.94, blue: 0.98, alpha: 0.92)
                : NSColor(srgbRed: 0.09, green: 0.13, blue: 0.19, alpha: 0.88)
            secondary =
                dark
                ? NSColor(srgbRed: 0.72, green: 0.78, blue: 0.88, alpha: 0.62)
                : NSColor(srgbRed: 0.22, green: 0.28, blue: 0.36, alpha: 0.56)
        } else {
            primary = dark ? NSColor(white: 1, alpha: 0.9) : NSColor(white: 0, alpha: 0.82)
            secondary = dark ? NSColor(white: 1, alpha: 0.55) : NSColor(white: 0, alpha: 0.5)
        }
        return Styles(
            title: [
                .font: NSFont.systemFont(ofSize: 11, weight: .semibold), .foregroundColor: primary,
                .paragraphStyle: paragraph,
            ],
            body: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: primary, .paragraphStyle: paragraph],
            secondary: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular),
                .foregroundColor: secondary, .paragraphStyle: paragraph,
            ]
        )
    }
}

/// Floating hover card: name, size and share, category or «N more items».
final class TreemapHoverCard: NSVisualEffectView {
    private let titleLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")
    private let noteLabel = NSTextField(labelWithString: "")
    private let stack: NSStackView

    init() {
        stack = NSStackView(views: [titleLabel, detailLabel, noteLabel])
        super.init(frame: .zero)
        material = .popover
        blendingMode = .withinWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.masksToBounds = true

        titleLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        titleLabel.lineBreakMode = .byTruncatingMiddle
        detailLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        detailLabel.textColor = .secondaryLabelColor
        noteLabel.font = .systemFont(ofSize: 11)
        noteLabel.textColor = .tertiaryLabelColor
        noteLabel.lineBreakMode = .byTruncatingTail
        for label in [titleLabel, detailLabel, noteLabel] {
            label.maximumNumberOfLines = 1
            label.cell?.usesSingleLineMode = true
        }

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 2
        stack.edgeInsets = NSEdgeInsets(top: 7, left: 10, bottom: 7, right: 10)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func show(title: String, detail: String, note: String, near point: CGPoint, in bounds: CGRect) {
        titleLabel.stringValue = title
        detailLabel.stringValue = detail
        noteLabel.stringValue = note
        noteLabel.isHidden = note.isEmpty
        let fitting = stack.fittingSize
        let size = CGSize(width: min(max(fitting.width, 140), 320), height: fitting.height)
        var origin = CGPoint(x: point.x + 16, y: point.y + 18)
        if origin.x + size.width > bounds.maxX - 6 { origin.x = point.x - size.width - 12 }
        if origin.y + size.height > bounds.maxY - 6 { origin.y = point.y - size.height - 12 }
        origin.x = max(6, origin.x)
        origin.y = max(6, origin.y)
        frame = CGRect(origin: origin, size: size)
        isHidden = false
    }
}
