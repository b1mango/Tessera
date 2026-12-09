import CTesseraCore
import Foundation

/// Owns a Rust `TsTree` handle and releases it exactly once.
///
/// Every M2 tree is an immutable snapshot (demo, scan generation, cache load or
/// watcher refresh). Concurrent reads of one snapshot are safe, so the wrapper
/// is `Sendable`; the handle is freed when the last Swift reference goes away.
/// Borrowed strings are copied into Swift `String`s before they leave a call.
final class CoreTree: @unchecked Sendable {
    /// `UINT32_MAX`: an absent node link.
    static let noNode = UInt32.max
    static let rootNode: UInt32 = 0

    private let handle: OpaquePointer
    private let customPaths: [UInt32: String]
    let isSynthetic: Bool

    /// Adopts an owned handle; it is released in `deinit`.
    convenience init(adopting handle: OpaquePointer) {
        self.init(adopting: handle, customPaths: [:], isSynthetic: false)
    }

    init(adopting handle: OpaquePointer, customPaths: [UInt32: String], isSynthetic: Bool = false) {
        self.handle = handle
        self.customPaths = customPaths
        self.isSynthetic = isSynthetic
    }

    deinit {
        ts_tree_free(handle)
    }

    /// The fixed demo tree used by the placeholder and tests.
    static func demo() -> CoreTree? {
        guard let handle = ts_tree_demo_create() else { return nil }
        return CoreTree(adopting: handle)
    }

    /// Loads a snapshot saved by `saveCache(to:)`. Missing, incompatible or
    /// unreadable caches return nil.
    static func loadCache(from url: URL) -> CoreTree? {
        guard let handle = ts_cache_load(url.path) else { return nil }
        return CoreTree(adopting: handle)
    }

    /// Lends the raw handle to another Rust call; the tree stays alive meanwhile.
    func withHandle<R>(_ body: (OpaquePointer) throws -> R) rethrows -> R {
        try withExtendedLifetime(self) { try body(handle) }
    }

    var isNamesLossy: Bool { withHandle { ts_tree_names_lossy($0) } }

    var nodeCount: Int {
        Int(ts_tree_node_count(handle))
    }

    // MARK: Nodes

    func nodeInfo(_ id: UInt32) -> CoreNodeInfo? {
        var raw = TsNodeInfo()
        guard ts_tree_node(handle, id, &raw) else { return nil }
        return CoreNodeInfo(raw)
    }

    func nodeName(_ id: UInt32) -> String? {
        withExtendedLifetime(self) { ts_tree_node_name(handle, id).string }
    }

    /// Canonical root path of the scan, or nil for the demo tree / non-UTF-8 roots.
    var rootPath: String? {
        withExtendedLifetime(self) {
            guard let path = ts_tree_root_path(handle).string, !path.isEmpty else { return nil }
            return path
        }
    }

    /// Absolute path: custom override for synthetic trees (returning nil for
    /// navigation-only synthetic containers), otherwise root joined with names.
    func nodePath(_ id: UInt32) -> String? {
        if let override = customPaths[id] { return override }
        if isSynthetic { return nil }
        guard let root = rootPath, nodeInfo(id) != nil else { return nil }
        var components: [String] = []
        var cursor = id
        var guardCount = 0
        while cursor != Self.rootNode, let info = nodeInfo(cursor), guardCount < 4096 {
            components.append(nodeName(cursor) ?? "")
            guard let parent = info.parent else { break }
            cursor = parent
            guardCount += 1
        }
        guard !components.isEmpty else { return root }
        let relative = components.reversed().joined(separator: "/")
        return root.hasSuffix("/") ? root + relative : root + "/" + relative
    }

    /// Node ids from the root down to `id`, both included.
    func ancestry(of id: UInt32) -> [UInt32] {
        var chain: [UInt32] = []
        var cursor: UInt32? = id
        while let node = cursor, chain.count < 4096 {
            chain.append(node)
            if node == Self.rootNode { break }
            cursor = nodeInfo(node)?.parent
        }
        return chain.reversed()
    }

    /// Direct children, largest first (the core keeps them sorted).
    func children(of id: UInt32) -> [UInt32] {
        var result: [UInt32] = []
        var cursor = nodeInfo(id)?.firstChild
        while let child = cursor {
            result.append(child)
            cursor = nodeInfo(child)?.nextSibling
        }
        return result
    }

    /// `realpath(3)` when the path exists (`/var` → `/private/var`), otherwise
    /// the standardized path. The core reports canonical root paths.
    static func canonicalPath(_ path: String) -> String {
        strictCanonicalPath(path) ?? (path as NSString).standardizingPath
    }

    /// Strict `realpath(3)` resolution that returns `nil` whenever the path cannot
    /// be resolved (never falling back to an unverified lexical spelling).
    static func strictCanonicalPath(_ path: String) -> String? {
        guard !path.isEmpty, !path.utf8.contains(0), let resolved = realpath(path, nil) else {
            return nil
        }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// Finds a node by absolute path (checking custom paths first for synthetic trees).
    func node(atPath path: String) -> UInt32? {
        let targetStandard = (path as NSString).standardizingPath
        if !customPaths.isEmpty {
            if let match = customPaths.first(where: { ($0.value as NSString).standardizingPath == targetStandard }) {
                return match.key
            }
            let targetCanonical = Self.canonicalPath(path)
            if let match = customPaths.first(where: { Self.canonicalPath($0.value) == targetCanonical }) {
                return match.key
            }
        }
        guard let root = rootPath else { return nil }
        let rootStandard = (root as NSString).standardizingPath
        var standardized = targetStandard
        let prefix = rootStandard.hasSuffix("/") ? rootStandard : rootStandard + "/"
        if standardized != rootStandard, !standardized.hasPrefix(prefix) {
            standardized = Self.canonicalPath(path)
        }
        if standardized == rootStandard { return Self.rootNode }
        guard standardized.hasPrefix(prefix) else { return nil }
        var cursor = Self.rootNode
        for component in standardized.dropFirst(prefix.count).split(separator: "/") {
            guard let next = children(of: cursor).first(where: { nodeName($0) == String(component) })
            else { return nil }
            cursor = next
        }
        return cursor
    }

    /// Searches `root`'s subtree for nodes whose names contain every
    /// whitespace-separated token in `query` (Unicode case-insensitive),
    /// sorted by descending allocation size.
    func search(root: UInt32 = CoreTree.rootNode, query: String, limit: Int = 80) -> [UInt32] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, limit > 0 else { return [] }
        return withExtendedLifetime(self) {
            var buffer = [UInt32](repeating: 0, count: limit)
            let count = buffer.withUnsafeMutableBufferPointer { ptr -> Int in
                guard let base = ptr.baseAddress else { return 0 }
                return trimmed.withCString { cQuery in
                    ts_tree_search(handle, root, cQuery, base, ptr.count)
                }
            }
            return Array(buffer.prefix(count))
        }
    }

    // MARK: Suggestions

    func suggestions() -> [CoreSuggestion] {
        withExtendedLifetime(self) {
            let count = ts_tree_suggestion_count(handle)
            var result: [CoreSuggestion] = []
            result.reserveCapacity(count)
            for index in 0..<count {
                var raw = TsSuggestion()
                guard ts_tree_suggestion(handle, index, &raw) else { continue }
                let ids = raw.node_ids.map { Array(UnsafeBufferPointer(start: $0, count: raw.node_count)) } ?? []
                result.append(
                    CoreSuggestion(
                        index: index,
                        ruleID: raw.id.string ?? "",
                        nameZh: raw.name_zh.string ?? "",
                        nameEn: raw.name_en.string ?? "",
                        reasonZh: raw.reason_zh.string ?? "",
                        reasonEn: raw.reason_en.string ?? "",
                        regenerateHowZh: raw.regenerate_how_zh.string ?? "",
                        regenerateHowEn: raw.regenerate_how_en.string ?? "",
                        nodeIDs: ids,
                        allocSize: raw.alloc_size,
                        category: CoreCategory(rawValue: raw.category) ?? .other,
                        cleanable: raw.cleanable,
                        regenerable: raw.regenerable
                    ))
            }
            return result
        }
    }

    // MARK: Layout

    /// Computes an unmerged layout that stays valid after this tree is released.
    func computeLayout(root: UInt32 = 0, width: Float, height: Float) -> CoreLayout? {
        CoreLayout(handle: ts_layout_compute(handle, root, width, height))
    }

    /// Squarified view layout with a depth limit (0 = unlimited) and the
    /// small-block threshold that merges tiny children into one aggregate.
    func computeViewLayout(
        root: UInt32 = 0,
        width: Float,
        height: Float,
        maxDepth: UInt16 = 0,
        minSizePt: Float = 4
    ) -> CoreLayout? {
        CoreLayout(handle: ts_layout_compute_view(handle, root, width, height, maxDepth, minSizePt))
    }

    // MARK: Cache

    /// Saves a complete snapshot; parent directories are created when missing.
    @discardableResult
    func saveCache(to url: URL) -> Bool {
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        return ts_cache_save(handle, url.path)
    }

    /// Counts nodes flagged as unreadable directories. O(n) over the snapshot.
    func noPermissionCount() -> Int {
        var count = 0
        let total = UInt32(clamping: nodeCount)
        var raw = TsNodeInfo()
        let flag = UInt16(TS_RECT_FLAG_NO_PERMISSION)
        for id in 0..<total where ts_tree_node(handle, id, &raw) && raw.flags & flag != 0 {
            count += 1
        }
        return count
    }
}

/// Disk-usage categories, in the core's `Category` order.
enum CoreCategory: UInt8, Sendable, CaseIterable {
    case code, build, cache, toolchain, application, media, document, sync, system, other

    var localizationKey: String { "category.\(self)" }
    var title: String { L10n.string(localizationKey) }
}

/// Swift copy of `TsNodeInfo`, with absent links as nil.
struct CoreNodeInfo: Sendable, Equatable {
    enum Kind: UInt8, Sendable {
        case directory = 0, file, symlink, other
    }

    var allocSize: UInt64
    var logicalSize: UInt64
    var parent: UInt32?
    var firstChild: UInt32?
    var nextSibling: UInt32?
    var fileCount: UInt32
    var modified: Date?
    var flags: UInt16
    var kind: Kind
    var category: CoreCategory

    init(_ raw: TsNodeInfo) {
        func link(_ value: UInt32) -> UInt32? { value == CoreTree.noNode ? nil : value }
        allocSize = raw.alloc_size
        logicalSize = raw.logical_size
        parent = link(raw.parent)
        firstChild = link(raw.first_child)
        nextSibling = link(raw.next_sibling)
        fileCount = raw.file_count
        modified = raw.mtime == 0 ? nil : Date(timeIntervalSince1970: TimeInterval(raw.mtime))
        flags = raw.flags
        kind = Kind(rawValue: raw.kind) ?? .other
        category = CoreCategory(rawValue: raw.category) ?? .other
    }

    var isDirectory: Bool { kind == .directory || flags & UInt16(TS_RECT_FLAG_DIR) != 0 }
    var isCleanable: Bool { flags & UInt16(TS_RECT_FLAG_CLEANABLE) != 0 }
    var isNoPermission: Bool { flags & UInt16(TS_RECT_FLAG_NO_PERMISSION) != 0 }
    var isDataless: Bool { flags & UInt16(TS_RECT_FLAG_DATALESS) != 0 }
    var hasChildren: Bool { firstChild != nil }
}

/// One «worth a look» group from the core's rules.
struct CoreSuggestion: Sendable, Identifiable, Equatable {
    let index: Int
    let ruleID: String
    let nameZh: String
    let nameEn: String
    let reasonZh: String
    let reasonEn: String
    let regenerateHowZh: String
    let regenerateHowEn: String
    let nodeIDs: [UInt32]
    let allocSize: UInt64
    let category: CoreCategory
    let cleanable: Bool
    let regenerable: Bool

    var id: Int { index }

    func name(chinese: Bool) -> String { chinese || nameEn.isEmpty ? nameZh : nameEn }
    func reason(chinese: Bool) -> String { chinese || reasonEn.isEmpty ? reasonZh : reasonEn }
    func regenerateHow(chinese: Bool) -> String {
        chinese || regenerateHowEn.isEmpty ? regenerateHowZh : regenerateHowEn
    }
}

extension TsStr {
    /// Copies the borrowed UTF-8 bytes; `{NULL, 0}` is nil.
    var string: String? {
        guard let data else { return nil }
        return String(decoding: UnsafeBufferPointer(start: data, count: len), as: UTF8.self)
    }
}

/// Builds a custom immutable `CoreTree` via Rust's `ts_tree_builder_*` C API
/// (used by the Space «By App» aggregated view).
final class CoreTreeBuilder {
    private var handle: OpaquePointer?
    private var customPaths: [UInt32: String] = [:]

    init?(rootPath: String, rootName: String) {
        let created = rootPath.withCString { cRoot in
            rootName.withCString { cName in
                ts_tree_builder_new(cRoot, cName)
            }
        }
        guard let created else { return nil }
        self.handle = created
    }

    deinit {
        if let handle {
            ts_tree_builder_free(handle)
        }
    }

    @discardableResult
    func addNode(
        parent: UInt32,
        name: String,
        allocSize: UInt64,
        logicalSize: UInt64? = nil,
        fileCount: UInt32 = 1,
        mtime: UInt32 = 0,
        isDirectory: Bool,
        category: CoreCategory,
        cleanable: Bool = false,
        realPath: String? = nil
    ) -> UInt32? {
        guard let handle else { return nil }
        let id = name.withCString { cName in
            ts_tree_builder_add_node(
                handle,
                parent,
                cName,
                allocSize,
                logicalSize ?? allocSize,
                fileCount,
                mtime,
                isDirectory,
                category.rawValue,
                cleanable
            )
        }
        guard id != CoreTree.noNode else { return nil }
        if let realPath {
            customPaths[id] = realPath
        }
        return id
    }

    func finish() -> CoreTree? {
        guard let raw = handle else { return nil }
        handle = nil
        guard let treeHandle = ts_tree_builder_finish(raw) else { return nil }
        return CoreTree(adopting: treeHandle, customPaths: customPaths, isSynthetic: true)
    }
}
