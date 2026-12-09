use std::{
    ffi::{CStr, c_char},
    path::Path,
    ptr,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
    },
};

use crate::{
    Layout, LayoutOptions, NodeKind, Tree, TreeBuilder, cache,
    scan::{self, ScanOptions, ScanSession},
    watch::{ChangeSet, Watcher},
};

pub const TS_ABI_VERSION: u32 = 2;
pub const TS_RECT_FLAG_DIR: u8 = 1 << 0;
pub const TS_RECT_FLAG_CLEANABLE: u8 = 1 << 1;
pub const TS_RECT_FLAG_SELECTED: u8 = 1 << 2;
pub const TS_RECT_FLAG_AGGREGATE: u8 = 1 << 3;
pub const TS_RECT_FLAG_NO_PERMISSION: u8 = 1 << 4;
pub const TS_RECT_FLAG_DATALESS: u8 = 1 << 5;

#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct TsRect {
    pub x: f32,
    pub y: f32,
    pub w: f32,
    pub h: f32,
    pub node: u32,
    pub depth: u16,
    pub color: u8,
    pub flags: u8,
}

const _: () = assert!(std::mem::size_of::<TsRect>() == 24);
const _: () = assert!(std::mem::align_of::<TsRect>() == 4);

#[derive(PartialEq, Eq)]
struct ViewKey(u32, u32, u32, u16, u32);

pub struct TsTree(Arc<Tree>, Mutex<Option<(ViewKey, Arc<Layout>)>>);
pub struct TsLayout(Arc<Layout>);
pub struct TsTreeBuilder(TreeBuilder);

// This module is private to Rust consumers. The C API requires live handles
// from this library and uses the ts_ prefix for its exported symbols.
#[unsafe(no_mangle)]
pub extern "C" fn ts_abi_version() -> u32 {
    TS_ABI_VERSION
}

/// Creates a tree. Release it with ts_tree_free.
#[unsafe(no_mangle)]
pub extern "C" fn ts_tree_demo_create() -> *mut TsTree {
    tree_handle(Arc::new(Tree::demo()))
}

/// Starts building a custom tree with root node 0. Consume with
/// `ts_tree_builder_finish` or release with `ts_tree_builder_free`.
#[unsafe(no_mangle)]
pub extern "C" fn ts_tree_builder_new(
    root_path: *const c_char,
    root_name: *const c_char,
) -> *mut TsTreeBuilder {
    // SAFETY: Non-null pointers are NUL-terminated UTF-8 strings valid for this call.
    let Some(path) = (unsafe { c_path(root_path) }) else {
        return ptr::null_mut();
    };
    if root_name.is_null() {
        return ptr::null_mut();
    }
    // SAFETY: Caller guarantees NUL-terminated UTF-8 string valid for this call.
    let Ok(name) = (unsafe { CStr::from_ptr(root_name) }).to_str() else {
        return ptr::null_mut();
    };
    match TreeBuilder::new(path.to_path_buf(), name) {
        Ok(builder) => Box::into_raw(Box::new(TsTreeBuilder(builder))),
        Err(_) => ptr::null_mut(),
    }
}

/// Appends one child node to `parent` and returns its node ID, or `UINT32_MAX`
/// on invalid arguments.
#[unsafe(no_mangle)]
pub extern "C" fn ts_tree_builder_add_node(
    builder: *mut TsTreeBuilder,
    parent: u32,
    name: *const c_char,
    alloc_size: u64,
    logical_size: u64,
    file_count: u32,
    mtime: u32,
    is_dir: bool,
    category: u8,
    cleanable: bool,
) -> u32 {
    // SAFETY: A non-null builder is a live handle with exclusive caller access.
    let Some(builder) = (unsafe { builder.as_mut() }) else {
        return u32::MAX;
    };
    if name.is_null() {
        return u32::MAX;
    }
    // SAFETY: Caller guarantees NUL-terminated UTF-8 string valid for this call.
    let Ok(name) = (unsafe { CStr::from_ptr(name) }).to_str() else {
        return u32::MAX;
    };
    let kind = if is_dir {
        NodeKind::Directory
    } else {
        NodeKind::File
    };
    builder
        .0
        .add_node(
            parent,
            name,
            alloc_size,
            logical_size,
            file_count,
            mtime,
            kind,
            category,
            cleanable,
        )
        .unwrap_or(u32::MAX)
}

/// Finalizes and consumes the builder, returning an immutable `TsTree` (release
/// with `ts_tree_free`). Do not call `ts_tree_builder_free` afterwards.
#[unsafe(no_mangle)]
pub extern "C" fn ts_tree_builder_finish(builder: *mut TsTreeBuilder) -> *mut TsTree {
    if builder.is_null() {
        return ptr::null_mut();
    }
    // SAFETY: The caller transfers ownership of the Box pointer exactly once.
    let builder = unsafe { Box::from_raw(builder) };
    tree_handle(Arc::new(builder.0.finish()))
}

/// Releases an unfinished builder, once. NULL is allowed.
#[unsafe(no_mangle)]
pub extern "C" fn ts_tree_builder_free(builder: *mut TsTreeBuilder) {
    if !builder.is_null() {
        // SAFETY: The caller transfers ownership of the Box pointer exactly once.
        unsafe { drop(Box::from_raw(builder)) };
    }
}

/// Whether paths in this snapshot lost filename bytes. A missing handle is unsafe to act on.
#[unsafe(no_mangle)]
pub extern "C" fn ts_tree_names_lossy(tree: *const TsTree) -> bool {
    // SAFETY: A non-null tree is a live immutable handle for the duration of this call.
    unsafe { tree.as_ref() }.is_none_or(|tree| tree.0.names_lossy)
}

/// Returns the number of nodes, or 0 for NULL. A non-NULL tree must be live.
#[unsafe(no_mangle)]
pub extern "C" fn ts_tree_node_count(tree: *const TsTree) -> u32 {
    // SAFETY: A non-null tree is a live tree handle and
    // must stay live and immutable for the duration of this call.
    unsafe { tree.as_ref() }.map_or(0, |tree| tree.0.node_count())
}

/// Releases a live tree handle, once. NULL is allowed.
/// The caller must ensure there are no active readers of the tree.
#[unsafe(no_mangle)]
pub extern "C" fn ts_tree_free(tree: *mut TsTree) {
    if !tree.is_null() {
        // SAFETY: The caller transfers the original Box pointer exactly once
        // and guarantees all outstanding readers of the tree have finished.
        unsafe { drop(Box::from_raw(tree)) };
    }
}

/// Returns a layout independent of the live tree, or NULL for invalid inputs.
/// Release the result with ts_layout_free.
#[unsafe(no_mangle)]
pub extern "C" fn ts_layout_compute(
    tree: *const TsTree,
    root: u32,
    width: f32,
    height: f32,
) -> *mut TsLayout {
    // SAFETY: A non-null tree is a live tree handle and
    // must stay live and immutable for the duration of this call.
    let Some(tree) = (unsafe { tree.as_ref() }) else {
        return ptr::null_mut();
    };
    match Layout::compute(&tree.0, root, width, height) {
        Ok(layout) => Box::into_raw(Box::new(TsLayout(Arc::new(layout)))),
        Err(_) => ptr::null_mut(),
    }
}

/// Returns the read-only buffer, valid until the layout is freed. A non-NULL
/// out_len must point to separate writable size_t storage. A NULL layout
/// returns NULL and writes 0 to out_len when provided.
#[unsafe(no_mangle)]
pub extern "C" fn ts_layout_rects(layout: *const TsLayout, out_len: *mut usize) -> *const TsRect {
    // SAFETY: A non-null layout is a live handle from ts_layout_compute and
    // remains live and immutable for the duration of this call.
    let rects = unsafe { layout.as_ref() }.map(|layout| layout.0.rects());
    if !out_len.is_null() {
        // SAFETY: A non-null out_len is aligned, writable for one usize and
        // does not alias the layout or any other live Rust borrow.
        unsafe { out_len.write(rects.map_or(0, <[TsRect]>::len)) };
    }
    rects.map_or(ptr::null(), <[TsRect]>::as_ptr)
}

/// Releases a live layout created by ts_layout_compute, once. NULL is allowed.
/// The caller must finish reading the returned rectangle buffer first.
#[unsafe(no_mangle)]
pub extern "C" fn ts_layout_free(layout: *mut TsLayout) {
    if !layout.is_null() {
        // SAFETY: The caller transfers the original Box pointer exactly once
        // and guarantees all outstanding readers of the buffer have finished.
        unsafe { drop(Box::from_raw(layout)) };
    }
}

pub const TS_SCAN_RUNNING: u8 = 0;
pub const TS_SCAN_COMPLETE: u8 = 1;
pub const TS_SCAN_CANCELLED: u8 = 2;
pub const TS_SCAN_FAILED: u8 = 3;

pub const TS_WATCH_ERROR: i32 = -1;
pub const TS_WATCH_IDLE: i32 = 0;
pub const TS_WATCH_UPDATED: i32 = 1;

pub struct TsScan(ScanSession);
pub struct TsWatch {
    cancelled: Arc<AtomicBool>,
    state: WatchState,
}
struct WatchState {
    stream: Watcher,
    snapshot: Arc<Tree>,
    retry: Option<ChangeSet>,
    options: ScanOptions,
}

/// Borrowed UTF-8 with an explicit byte length and no NUL termination guarantee.
#[repr(C)]
pub struct TsStr {
    pub data: *const u8,
    pub len: usize,
}

impl TsStr {
    const EMPTY: Self = Self {
        data: ptr::null(),
        len: 0,
    };
    fn borrowed(text: &str) -> Self {
        Self {
            data: text.as_ptr(),
            len: text.len(),
        }
    }
}

#[repr(C)]
pub struct TsNodeInfo {
    pub alloc_size: u64,
    pub logical_size: u64,
    pub parent: u32,
    pub first_child: u32,
    pub next_sibling: u32,
    pub file_count: u32,
    pub mtime: u32,
    pub flags: u16,
    pub kind: u8,
    pub category: u8,
}

#[repr(C)]
pub struct TsScanProgress {
    pub generation: u64,
    pub files: u64,
    pub dirs: u64,
    pub alloc_bytes: u64,
    pub state: u8,
    pub reserved: [u8; 7],
}

#[repr(C)]
pub struct TsSuggestion {
    pub id: TsStr,
    pub name_zh: TsStr,
    pub name_en: TsStr,
    pub reason_zh: TsStr,
    pub reason_en: TsStr,
    pub regenerate_how_zh: TsStr,
    pub regenerate_how_en: TsStr,
    pub node_ids: *const u32,
    pub node_count: usize,
    pub alloc_size: u64,
    pub category: u8,
    pub cleanable: bool,
    pub regenerable: bool,
    pub reserved: [u8; 5],
}

#[repr(C)]
pub struct TsAggregate {
    pub count: u32,
    pub parent: u32,
    pub alloc_size: u64,
}

fn tree_handle(tree: Arc<Tree>) -> *mut TsTree {
    Box::into_raw(Box::new(TsTree(tree, Mutex::new(None))))
}

/// Start a background scan of a NUL-terminated UTF-8 path. Zero threads selects
/// the platform default. Release a successful handle with ts_scan_free.
#[unsafe(no_mangle)]
pub extern "C" fn ts_scan_start(
    path: *const c_char,
    threads: u32,
    use_private_size: bool,
) -> *mut TsScan {
    // SAFETY: A non-null path is readable through its terminator for this call.
    let Some(path) = (unsafe { c_path(path) }) else {
        return ptr::null_mut();
    };
    let options = ScanOptions {
        threads: (threads != 0).then_some(threads as usize),
        use_private_size,
        ..ScanOptions::default()
    };
    scan::start_scan(path, options).map_or(ptr::null_mut(), |session| {
        Box::into_raw(Box::new(TsScan(session)))
    })
}

/// Read one consistent generation. Optional, non-null outputs must be writable
/// and disjoint from each other and the session. out_tree receives an owned
/// snapshot (free with ts_tree_free), or NULL when a snapshot is unavailable.
#[unsafe(no_mangle)]
pub extern "C" fn ts_scan_poll(
    session: *const TsScan,
    out: *mut TsScanProgress,
    out_tree: *mut *mut TsTree,
) -> bool {
    // SAFETY: The non-null session remains live, and the C caller provides separate outputs.
    let session = unsafe {
        write_output(out_tree, ptr::null_mut());
        session.as_ref()
    };
    let Some(session) = session else {
        return false;
    };
    let progress = session.0.poll();
    // SAFETY: The disjoint output storage remains writable for the duration of this call.
    unsafe {
        write_output(
            out,
            TsScanProgress {
                generation: progress.generation,
                files: progress.files,
                dirs: progress.dirs,
                alloc_bytes: progress.alloc_bytes,
                state: match progress.state {
                    scan::ScanState::Running => TS_SCAN_RUNNING,
                    scan::ScanState::Complete => TS_SCAN_COMPLETE,
                    scan::ScanState::Cancelled => TS_SCAN_CANCELLED,
                    scan::ScanState::Failed => TS_SCAN_FAILED,
                },
                reserved: [0; 7],
            },
        );
        if !out_tree.is_null() {
            out_tree.write(progress.snapshot.map_or(ptr::null_mut(), tree_handle));
        }
    }
    true
}

/// Return the byte length of the failure message (zero if unavailable).
/// If out is non-null and capacity is sufficient, copy that many bytes into
/// the caller's buffer. The UTF-8 output is not NUL-terminated.
#[unsafe(no_mangle)]
pub extern "C" fn ts_scan_error_copy(
    session: *const TsScan,
    out: *mut u8,
    capacity: usize,
) -> usize {
    // SAFETY: A non-null session stays alive until this call returns.
    let Some(session) = (unsafe { session.as_ref() }) else {
        return 0;
    };
    let Some(message) = session.0.poll().error else {
        return 0;
    };
    if !out.is_null() && capacity >= message.len() {
        // SAFETY: out is writable for capacity bytes and separate from the session's error buffer.
        unsafe {
            ptr::copy_nonoverlapping(message.as_ptr(), out, message.len());
        }
    }
    message.len()
}

/// Request cancellation of a live session. NULL is allowed.
#[unsafe(no_mangle)]
pub extern "C" fn ts_scan_cancel(session: *const TsScan) {
    // SAFETY: A non-null session remains live during this call.
    if let Some(session) = unsafe { session.as_ref() } {
        session.0.cancel();
    }
}

/// Cancel and join a session. Free the handle once, after its last reader.
#[unsafe(no_mangle)]
pub extern "C" fn ts_scan_free(session: *mut TsScan) {
    if !session.is_null() {
        // SAFETY: The caller transfers the original Box pointer once, after its last reader.
        unsafe { drop(Box::from_raw(session)) };
    }
}

/// Load a snapshot from a NUL-terminated UTF-8 path. Free with ts_tree_free.
/// Returns NULL for a missing, incompatible, or unreadable cache.
#[unsafe(no_mangle)]
pub extern "C" fn ts_cache_load(path: *const c_char) -> *mut TsTree {
    // SAFETY: A non-null path is readable through its terminator for this call.
    let Some(path) = (unsafe { c_path(path) }) else {
        return ptr::null_mut();
    };
    cache::load(path).map_or(ptr::null_mut(), |tree| tree_handle(Arc::new(tree)))
}

/// Save a complete snapshot at a NUL-terminated UTF-8 path.
#[unsafe(no_mangle)]
pub extern "C" fn ts_cache_save(tree: *const TsTree, path: *const c_char) -> bool {
    // SAFETY: A non-null tree stays live and a non-null path is readable through its terminator.
    match unsafe { (tree.as_ref(), c_path(path)) } {
        (Some(tree), Some(path)) => cache::save(&tree.0, path).is_ok(),
        _ => false,
    }
}

/// Copy one node into caller storage. Absent node links are UINT32_MAX.
/// Kind values 0 through 3 represent directory, file, symlink, and other.
#[unsafe(no_mangle)]
pub extern "C" fn ts_tree_node(tree: *const TsTree, id: u32, out: *mut TsNodeInfo) -> bool {
    // SAFETY: A non-null tree stays live and immutable throughout the call.
    let Some(node) = (unsafe { tree.as_ref() }).and_then(|tree| tree.0.node(id)) else {
        return false;
    };
    if out.is_null() {
        return false;
    }
    // SAFETY: out is caller-owned writable storage separate from the tree.
    unsafe {
        out.write(TsNodeInfo {
            alloc_size: node.alloc_size,
            logical_size: node.logical_size,
            parent: node.parent,
            first_child: node.first_child,
            next_sibling: node.next_sibling,
            file_count: node.file_count,
            mtime: node.mtime,
            flags: node.flags,
            kind: node.kind,
            category: node.category,
        });
    }
    true
}

/// Borrow the canonical UTF-8 root path until ts_tree_free. Returns {NULL, 0}
/// for a missing tree or a root that cannot be represented in UTF-8.
#[unsafe(no_mangle)]
pub extern "C" fn ts_tree_root_path(tree: *const TsTree) -> TsStr {
    // SAFETY: The caller keeps the tree live until the last use of the returned string.
    (unsafe { tree.as_ref() })
        .and_then(|tree| tree.0.root_path().to_str())
        .map_or(TsStr::EMPTY, TsStr::borrowed)
}

/// Borrow a node name until ts_tree_free. A missing node returns {NULL, 0}.
#[unsafe(no_mangle)]
pub extern "C" fn ts_tree_node_name(tree: *const TsTree, id: u32) -> TsStr {
    // SAFETY: The caller keeps the tree live until the last use of the returned string.
    (unsafe { tree.as_ref() })
        .and_then(|tree| tree.0.name(id))
        .map_or(TsStr::EMPTY, TsStr::borrowed)
}

/// Searches `root`'s subtree for names containing all whitespace-separated tokens
/// in the NUL-terminated UTF-8 `query`, ignoring case. The snapshot root is omitted.
/// Writes up to `capacity` node IDs into `out_ids`, sorted by descending allocation
/// size, then ascending node ID. Returns the number of IDs written.
/// Returns 0 for NULL pointers, zero capacity, an invalid root or UTF-8 query,
/// or a blank query. Non-NULL inputs must stay valid for the call, and `out_ids`
/// must point to separate, aligned storage writable for `capacity` IDs.
#[unsafe(no_mangle)]
pub extern "C" fn ts_tree_search(
    tree: *const TsTree,
    root: u32,
    query: *const c_char,
    out_ids: *mut u32,
    capacity: usize,
) -> usize {
    if tree.is_null() || query.is_null() || out_ids.is_null() || capacity == 0 {
        return 0;
    }
    // SAFETY: The caller keeps the non-null tree handle live throughout the call.
    let tree = unsafe { &*tree };
    // SAFETY: The caller keeps the non-null query readable through its NUL terminator.
    let Ok(query) = unsafe { CStr::from_ptr(query) }.to_str() else {
        return 0;
    };
    let ids = tree.0.search(root, query, capacity);
    if !ids.is_empty() {
        // SAFETY: out_ids is aligned, writable for capacity elements and separate
        // from Rust's result buffer. The number of IDs never exceeds capacity.
        unsafe { ptr::copy_nonoverlapping(ids.as_ptr(), out_ids, ids.len()) };
    }
    ids.len()
}

/// Count suggestion groups in an immutable tree, or return 0 for NULL.
#[unsafe(no_mangle)]
pub extern "C" fn ts_tree_suggestion_count(tree: *const TsTree) -> usize {
    // SAFETY: A non-null tree stays live until this call returns.
    (unsafe { tree.as_ref() }).map_or(0, |tree| tree.0.suggestions().len())
}

/// Copy a suggestion group. Strings and IDs are borrowed until ts_tree_free.
#[unsafe(no_mangle)]
pub extern "C" fn ts_tree_suggestion(
    tree: *const TsTree,
    index: usize,
    out: *mut TsSuggestion,
) -> bool {
    // SAFETY: The caller keeps the tree live until the last use of the returned sizes and buffers.
    let Some(suggestion) =
        (unsafe { tree.as_ref() }).and_then(|tree| tree.0.suggestions().get(index))
    else {
        return false;
    };
    if out.is_null() {
        return false;
    }
    let rule = suggestion.rule;
    // SAFETY: out is caller-owned writable storage separate from the tree.
    unsafe {
        out.write(TsSuggestion {
            id: TsStr::borrowed(&rule.id),
            name_zh: TsStr::borrowed(&rule.name_zh),
            name_en: TsStr::borrowed(&rule.name_en),
            reason_zh: TsStr::borrowed(&rule.reason_zh),
            reason_en: TsStr::borrowed(&rule.reason_en),
            regenerate_how_zh: TsStr::borrowed(&rule.regenerate_how_zh),
            regenerate_how_en: TsStr::borrowed(&rule.regenerate_how_en),
            node_ids: suggestion.node_ids.as_ptr(),
            node_count: suggestion.node_ids.len(),
            alloc_size: suggestion.alloc_size,
            category: rule.category as u8,
            cleanable: rule.cleanable,
            regenerable: rule.regenerable,
            reserved: [0; 5],
        });
    }
    true
}

/// Compute an independent layout with a depth limit (0 = unlimited) and
/// small-block threshold in points (0 = disabled, normally 4).
#[unsafe(no_mangle)]
pub extern "C" fn ts_layout_compute_view(
    tree: *const TsTree,
    root: u32,
    width: f32,
    height: f32,
    max_depth: u16,
    min_size_pt: f32,
) -> *mut TsLayout {
    // SAFETY: A non-null tree stays live and immutable throughout the call.
    let Some(tree) = (unsafe { tree.as_ref() }) else {
        return ptr::null_mut();
    };
    let key = ViewKey(
        root,
        width.to_bits(),
        height.to_bits(),
        max_depth,
        min_size_pt.to_bits(),
    );
    let mut cached = tree
        .1
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    if let Some((cached_key, layout)) = cached.as_ref()
        && *cached_key == key
    {
        return Box::into_raw(Box::new(TsLayout(Arc::clone(layout))));
    }
    let options = LayoutOptions {
        max_depth,
        min_size_pt,
    };
    let Ok(layout) = Layout::compute_with_options(&tree.0, root, width, height, options) else {
        return ptr::null_mut();
    };
    let layout = Arc::new(layout);
    *cached = Some((key, Arc::clone(&layout)));
    Box::into_raw(Box::new(TsLayout(layout)))
}

/// Copy aggregate metadata for a rectangle index. Returns false if absent.
#[unsafe(no_mangle)]
pub extern "C" fn ts_layout_aggregate(
    layout: *const TsLayout,
    index: usize,
    out: *mut TsAggregate,
) -> bool {
    // SAFETY: A non-null layout stays live and immutable throughout the call.
    let Some(aggregate) = (unsafe { layout.as_ref() }).and_then(|layout| layout.0.aggregate(index))
    else {
        return false;
    };
    if out.is_null() {
        return false;
    }
    // SAFETY: out is caller-owned writable storage separate from the layout.
    unsafe {
        out.write(TsAggregate {
            count: aggregate.count,
            parent: aggregate.parent,
            alloc_size: aggregate.alloc_size,
        });
    }
    true
}

/// Start macOS replay from a complete tree. The watcher retains that snapshot.
/// Call start, refresh and free on one thread. Match the original scan's
/// private-size policy.
#[unsafe(no_mangle)]
pub extern "C" fn ts_watch_start(tree: *const TsTree, use_private_size: bool) -> *mut TsWatch {
    // SAFETY: A non-null tree stays live and immutable throughout the call.
    let Some(tree) = (unsafe { tree.as_ref() }) else {
        return ptr::null_mut();
    };
    if tree.0.incomplete || tree.0.nodes().is_empty() {
        return ptr::null_mut();
    }
    Watcher::start(tree.0.root_path(), tree.0.metadata().event_id).map_or(
        ptr::null_mut(),
        |stream| {
            Box::into_raw(Box::new(TsWatch {
                cancelled: Arc::default(),
                state: WatchState {
                    stream,
                    snapshot: Arc::clone(&tree.0),
                    retry: None,
                    options: ScanOptions {
                        use_private_size,
                        ..ScanOptions::default()
                    },
                },
            }))
        },
    )
}

/// Poll and refresh synchronously on the watcher's owning thread. On
/// TS_WATCH_UPDATED, free the returned tree with ts_tree_free. Other results
/// write NULL. A failed refresh retains the event batch for the next retry.
#[unsafe(no_mangle)]
pub extern "C" fn ts_watch_refresh(
    watcher: *mut TsWatch,
    flush: bool,
    out_tree: *mut *mut TsTree,
) -> i32 {
    if out_tree.is_null() || watcher.is_null() {
        return TS_WATCH_ERROR;
    }
    // SAFETY: The owner exclusively borrows state and the output. Concurrent cancel
    // only borrows the separate immutable Arc field, never the entire watcher.
    let (state, cancelled) = unsafe {
        out_tree.write(ptr::null_mut());
        (&mut (*watcher).state, &(*watcher).cancelled)
    };
    let mut retry = state.retry.take();
    let mut updated = false;
    loop {
        if cancelled.load(Ordering::Relaxed) {
            return TS_WATCH_ERROR;
        }
        let drain_after = flush && retry.is_some();
        let changes = retry.take().unwrap_or_else(|| state.stream.poll(flush));
        if !changes.is_empty()
            || (changes.history_done
                && changes.event_id != 0
                && changes.event_id != state.snapshot.metadata().event_id)
        {
            match state
                .snapshot
                .refresh_cancellable(&changes, state.options, cancelled)
            {
                Ok(result) => {
                    state.snapshot = Arc::new(result.tree);
                    updated = true;
                }
                Err(_) => {
                    state.retry = Some(changes);
                    return TS_WATCH_ERROR;
                }
            }
        }
        if !drain_after {
            break;
        }
    }
    if !updated {
        return TS_WATCH_IDLE;
    }
    // SAFETY: out_tree is separate writable storage owned by the caller.
    unsafe {
        out_tree.write(tree_handle(Arc::clone(&state.snapshot)));
    }
    TS_WATCH_UPDATED
}

/// Thread-safe cancellation. Caller must keep the watch alive through this call.
#[unsafe(no_mangle)]
pub extern "C" fn ts_watch_cancel(watcher: *const TsWatch) {
    if !watcher.is_null() {
        // SAFETY: Only this immutable field is borrowed across threads, with free excluded.
        let cancelled = unsafe { &(*watcher).cancelled };
        cancelled.store(true, Ordering::Relaxed);
    }
}

/// Stop and free a watcher once on its owning thread. NULL is allowed.
#[unsafe(no_mangle)]
pub extern "C" fn ts_watch_free(watcher: *mut TsWatch) {
    if !watcher.is_null() {
        // SAFETY: The owning thread transfers its original Box pointer with no active calls.
        unsafe {
            drop(Box::from_raw(watcher));
        }
    }
}

unsafe fn c_path<'a>(path: *const c_char) -> Option<&'a Path> {
    if path.is_null() {
        return None;
    }
    // SAFETY: The caller guarantees NUL termination and validity through the borrow.
    let text = unsafe { CStr::from_ptr(path) }.to_str().ok()?;
    (!text.is_empty()).then(|| Path::new(text))
}

unsafe fn write_output<T>(out: *mut T, value: T) {
    if !out.is_null() {
        // SAFETY: The caller guarantees that out is writable, aligned and does not alias live borrows.
        unsafe {
            out.write(value);
        }
    }
}

pub struct TsCleanPlan(crate::clean::CleanPlan);

#[repr(C)]
pub struct TsCleanOptions {
    pub large_file_min_bytes: u64,
    pub large_file_limit: usize,
    pub excluded_paths: *const *const c_char,
    pub excluded_count: usize,
    pub now_unix: u32,
    /// UINT32_MAX uses the bundled dormancy rule.
    pub dormant_days_override: u32,
}
#[repr(C)]
pub struct TsCleanItem {
    pub anchor: TsStr,
    pub alloc_size: u64,
    pub rule_index: usize,
    pub node_id: u32,
    pub dormant_days: u32,
    pub min_dormant_days: u32,
}
#[repr(C)]
pub struct TsCleanRule {
    pub id: TsStr,
    pub name_zh: TsStr,
    pub name_en: TsStr,
    pub reason_zh: TsStr,
    pub reason_en: TsStr,
    pub consequence_zh: TsStr,
    pub consequence_en: TsStr,
    pub regenerate_how_zh: TsStr,
    pub regenerate_how_en: TsStr,
    pub tier: u8,
    pub category: u8,
    pub reserved: [u8; 6],
}
#[repr(C)]
pub struct TsLargeFile {
    pub alloc_size: u64,
    pub node_id: u32,
    pub mtime: u32,
}
#[repr(C)]
pub struct TsCleanSummary {
    pub skipped_active_count: u64,
    pub skipped_active_bytes: u64,
}

/// Strings in output records remain borrowed until ts_clean_plan_free. A NULL options pointer uses defaults.
#[unsafe(no_mangle)]
pub extern "C" fn ts_clean_plan_compute(
    tree: *const TsTree,
    options: *const TsCleanOptions,
) -> *mut TsCleanPlan {
    // SAFETY: Non-null handles and options are live, aligned inputs for this call.
    let (Some(tree), raw) = (unsafe { tree.as_ref() }, unsafe { options.as_ref() }) else {
        return ptr::null_mut();
    };
    let mut config = crate::clean::CleanOptions::default();
    if let Some(raw) = raw {
        config.now_unix = raw.now_unix;
        config.dormant_days_override =
            (raw.dormant_days_override != u32::MAX).then_some(raw.dormant_days_override);
        config.large_file_min_bytes = raw.large_file_min_bytes;
        config.large_file_limit = raw.large_file_limit;
        // SAFETY: The caller lends the array and its strings for this call.
        let Some(paths) = (unsafe { excluded_paths(raw.excluded_paths, raw.excluded_count) })
        else {
            return ptr::null_mut();
        };
        config.excluded_paths = paths;
    }
    Box::into_raw(Box::new(TsCleanPlan(crate::clean::analyze(
        &tree.0, &config,
    ))))
}
#[unsafe(no_mangle)]
pub extern "C" fn ts_clean_plan_free(plan: *mut TsCleanPlan) {
    if !plan.is_null() {
        // SAFETY: Caller transfers the unique handle returned by compute exactly once.
        drop(unsafe { Box::from_raw(plan) });
    }
}
/// Built-in guard shared by supplemental Swift audit sources.
#[unsafe(no_mangle)]
pub extern "C" fn ts_clean_supplemental_path_allowed(path: *const c_char) -> bool {
    // SAFETY: The caller lends a NUL-terminated string, or NULL.
    unsafe { c_path(path) }.is_some_and(crate::clean::supplemental_allowed)
}
#[unsafe(no_mangle)]
pub extern "C" fn ts_clean_plan_item_count(plan: *const TsCleanPlan) -> usize {
    // SAFETY: A non-null plan is live for the call.
    unsafe { plan.as_ref() }.map_or(0, |p| p.0.items.len())
}
#[unsafe(no_mangle)]
pub extern "C" fn ts_clean_plan_item(
    plan: *const TsCleanPlan,
    index: usize,
    out: *mut TsCleanItem,
) -> bool {
    // SAFETY: A non-null plan is live and out points to writable, disjoint storage.
    let Some(p) = (unsafe { plan.as_ref() }) else {
        return false;
    };
    let Some(v) = p.0.items.get(index) else {
        return false;
    };
    // SAFETY: A non-null output pointer is aligned and writable, possibly uninitialized.
    unsafe {
        write_output(
            out,
            TsCleanItem {
                node_id: v.node_id,
                alloc_size: v.alloc_size,
                rule_index: v.rule_index,
                dormant_days: v.dormant_days,
                min_dormant_days: v.min_dormant_days,
                anchor: v.anchor.as_deref().map_or(TsStr::EMPTY, TsStr::borrowed),
            },
        );
    }
    !out.is_null()
}
#[unsafe(no_mangle)]
pub extern "C" fn ts_clean_plan_rule_count(plan: *const TsCleanPlan) -> usize {
    // SAFETY: A non-null plan is live for the call.
    unsafe { plan.as_ref() }.map_or(0, |_p| crate::clean::RULES.len())
}
#[unsafe(no_mangle)]
pub extern "C" fn ts_clean_plan_rule(
    plan: *const TsCleanPlan,
    index: usize,
    out: *mut TsCleanRule,
) -> bool {
    // SAFETY: A non-null plan is live and out points to writable, disjoint storage.
    let Some(_p) = (unsafe { plan.as_ref() }) else {
        return false;
    };
    let Some(v) = crate::clean::RULES.get(index) else {
        return false;
    };
    // SAFETY: A non-null output pointer is aligned and writable, possibly uninitialized.
    unsafe {
        write_output(
            out,
            TsCleanRule {
                id: TsStr::borrowed(&v.base.id),
                name_zh: TsStr::borrowed(&v.base.name_zh),
                name_en: TsStr::borrowed(&v.base.name_en),
                reason_zh: TsStr::borrowed(&v.base.reason_zh),
                reason_en: TsStr::borrowed(&v.base.reason_en),
                regenerate_how_zh: TsStr::borrowed(&v.base.regenerate_how_zh),
                regenerate_how_en: TsStr::borrowed(&v.base.regenerate_how_en),
                consequence_zh: TsStr::borrowed(&v.consequence_zh),
                consequence_en: TsStr::borrowed(&v.consequence_en),
                tier: v.tier,
                category: v.base.category as u8,
                reserved: [0; 6],
            },
        );
    }
    !out.is_null()
}
#[unsafe(no_mangle)]
pub extern "C" fn ts_clean_plan_large_file_count(plan: *const TsCleanPlan) -> usize {
    // SAFETY: A non-null plan is live for the call.
    unsafe { plan.as_ref() }.map_or(0, |p| p.0.large_files.len())
}
#[unsafe(no_mangle)]
pub extern "C" fn ts_clean_plan_large_file(
    plan: *const TsCleanPlan,
    index: usize,
    out: *mut TsLargeFile,
) -> bool {
    // SAFETY: A non-null plan is live and out points to writable, disjoint storage.
    let Some(p) = (unsafe { plan.as_ref() }) else {
        return false;
    };
    let Some(v) = p.0.large_files.get(index) else {
        return false;
    };
    // SAFETY: A non-null output pointer is aligned and writable, possibly uninitialized.
    unsafe {
        write_output(
            out,
            TsLargeFile {
                node_id: v.node_id,
                alloc_size: v.alloc_size,
                mtime: v.mtime,
            },
        );
    }
    !out.is_null()
}
#[unsafe(no_mangle)]
pub extern "C" fn ts_clean_plan_summary(
    plan: *const TsCleanPlan,
    out: *mut TsCleanSummary,
) -> bool {
    // SAFETY: A non-null plan is live and out points to writable, disjoint storage.
    let Some(p) = (unsafe { plan.as_ref() }) else {
        return false;
    };
    // SAFETY: A non-null output pointer is aligned and writable, possibly uninitialized.
    unsafe {
        write_output(
            out,
            TsCleanSummary {
                skipped_active_count: p.0.skipped_active_count,
                skipped_active_bytes: p.0.skipped_active_bytes,
            },
        );
    }
    !out.is_null()
}

unsafe fn excluded_paths(paths: *const *const c_char, count: usize) -> Option<Vec<String>> {
    if count == 0 {
        return Some(Vec::new());
    }
    if paths.is_null() || count > isize::MAX as usize / size_of::<*const c_char>() {
        return None;
    }
    // SAFETY: Caller lends an array of count initialized C string pointers.
    unsafe { std::slice::from_raw_parts(paths, count) }
        .iter()
        .map(|&p| {
            // SAFETY: Each non-null element is NUL-terminated and live for this call.
            let path = unsafe { c_path(p) }?;
            path.is_absolute()
                .then(|| path.to_string_lossy().into_owned())
        })
        .collect()
}

/// Caller lends a terminated path and `count` terminated absolute exclusions.
#[unsafe(no_mangle)]
pub extern "C" fn ts_clean_directory_is_safe(
    path: *const c_char,
    paths: *const *const c_char,
    count: usize,
    original: *const c_char,
    rule_id: *const c_char,
    expected_anchor: *const c_char,
    min_dormant_days: u32,
    now_unix: u32,
    device: u64,
    inode: u64,
) -> bool {
    // SAFETY: All strings and the exclusion array are borrowed for this call.
    let (Some(path), Some(original), Some(rule), Some(excludes), anchor) = (unsafe {
        (
            c_path(path),
            c_path(original),
            c_path(rule_id),
            excluded_paths(paths, count),
            c_path(expected_anchor),
        )
    }) else {
        return false;
    };
    if !expected_anchor.is_null() && anchor.is_none() {
        return false;
    }
    crate::clean::directory_is_safe(
        path,
        &excludes,
        crate::clean::DirectoryCheck {
            original,
            rule_id: rule.to_str().unwrap_or(""),
            expected_anchor: anchor.and_then(Path::to_str),
            min_days: min_dormant_days,
            now: now_unix,
            identity: (device, inode),
        },
    )
}
/// Caller lends a terminated path and exactly 32 initialized digest bytes.
#[unsafe(no_mangle)]
pub extern "C" fn ts_dedup_verify_digest(
    path: *const c_char,
    expected_dev: u64,
    expected_ino: u64,
    expected_size: u64,
    expected_mtime_sec: i64,
    expected_mtime_nsec: u32,
    expected_digest: *const u8,
) -> bool {
    // SAFETY: Both non-null inputs are readable for this call; a byte array needs no alignment.
    let (Some(path), Some(hash)) = (unsafe { c_path(path) }, unsafe {
        expected_digest.cast::<[u8; 32]>().as_ref()
    }) else {
        return false;
    };
    crate::dedup::verify_digest(
        path,
        expected_dev,
        expected_ino,
        expected_size,
        expected_mtime_sec,
        expected_mtime_nsec,
        hash,
    )
}
pub struct TsDedupSession(crate::dedup::DedupSession);
pub struct TsDedupReport(Arc<crate::dedup::DedupReport>);
#[repr(C)]
pub struct TsDedupOptions {
    pub min_file_bytes: u64,
    pub max_groups: usize,
    pub excluded_paths: *const *const c_char,
    pub excluded_count: usize,
}
#[repr(C)]
pub struct TsDedupProgress {
    pub candidates_total: u64,
    pub candidates_processed: u64,
    pub bytes_total: u64,
    pub bytes_processed: u64,
    pub groups_found: u64,
    pub reclaimable_bytes: u64,
    pub ignored_clone_count: u64,
    pub ignored_clone_bytes: u64,
    pub ignored_hardlink_count: u64,
    /// 0 running, 1 complete, 2 cancelled, 3 failed.
    pub state: u8,
    /// 0 filtering, 1 grouping, 2 clone check, 3 sampling, 4 hashing, 5 done.
    pub stage: u8,
    pub reserved: [u8; 6],
}
impl From<crate::dedup::DedupProgress> for TsDedupProgress {
    fn from(p: crate::dedup::DedupProgress) -> Self {
        Self {
            candidates_total: p.candidates_total,
            candidates_processed: p.candidates_processed,
            bytes_total: p.bytes_total,
            bytes_processed: p.bytes_processed,
            groups_found: p.groups_found,
            reclaimable_bytes: p.reclaimable_bytes,
            ignored_clone_count: p.ignored_clone_count,
            ignored_clone_bytes: p.ignored_clone_bytes,
            ignored_hardlink_count: p.ignored_hardlink_count,
            state: p.state as u8,
            stage: p.stage as u8,
            reserved: [0; 6],
        }
    }
}
#[repr(C)]
pub struct TsDedupGroup {
    pub reclaimable_bytes: u64,
    pub entry_count: usize,
    pub recommended_keep_index: usize,
    pub digest: [u8; 32],
}
#[repr(C)]
pub struct TsDedupEntry {
    pub shared_blocks: bool,
    pub path: TsStr,
    pub dev: u64,
    pub ino: u64,
    pub logical_size: u64,
    pub alloc_size: u64,
    pub mtime_sec: i64,
    pub mtime_nsec: u32,
    pub node_id: u32,
}
/// NULL options use defaults. All inputs may be released after this call.
#[unsafe(no_mangle)]
pub extern "C" fn ts_dedup_start(
    tree: *const TsTree,
    options: *const TsDedupOptions,
) -> *mut TsDedupSession {
    // SAFETY: Non-null input handles and options are live and aligned for this call.
    let (Some(tree), raw) = (unsafe { tree.as_ref() }, unsafe { options.as_ref() }) else {
        return ptr::null_mut();
    };
    let mut config = crate::dedup::DedupOptions::default();
    if let Some(raw) = raw {
        // SAFETY: The caller lends the array and its strings for this call.
        let Some(paths) = (unsafe { excluded_paths(raw.excluded_paths, raw.excluded_count) })
        else {
            return ptr::null_mut();
        };
        config = crate::dedup::DedupOptions {
            min_file_bytes: raw.min_file_bytes,
            max_groups: raw.max_groups,
            excluded_paths: paths,
        };
    }
    crate::dedup::DedupSession::start(tree.0.clone(), config).map_or(ptr::null_mut(), |s| {
        Box::into_raw(Box::new(TsDedupSession(s)))
    })
}
/// Optional outputs are disjoint. On completion out_report receives an independent owned handle.
#[unsafe(no_mangle)]
pub extern "C" fn ts_dedup_poll(
    session: *const TsDedupSession,
    out: *mut TsDedupProgress,
    out_report: *mut *mut TsDedupReport,
) -> bool {
    // SAFETY: The caller lends a live session and writable optional outputs.
    let Some(session) = (unsafe {
        write_output(out_report, ptr::null_mut());
        session.as_ref()
    }) else {
        return false;
    };
    let (progress, report) = session.0.poll();
    // SAFETY: Any non-null outputs are writable, aligned and disjoint.
    unsafe {
        write_output(out, progress.into());
        if !out_report.is_null()
            && let Some(report) = report
        {
            out_report.write(Box::into_raw(Box::new(TsDedupReport(report))));
        }
    }
    true
}
#[unsafe(no_mangle)]
pub extern "C" fn ts_dedup_cancel(session: *const TsDedupSession) {
    // SAFETY: A non-null session is live for the call.
    if let Some(session) = unsafe { session.as_ref() } {
        session.0.cancel();
    }
}
#[unsafe(no_mangle)]
pub extern "C" fn ts_dedup_free(session: *mut TsDedupSession) {
    if !session.is_null() {
        // SAFETY: Caller transfers the unique session handle, once all readers have finished.
        drop(unsafe { Box::from_raw(session) });
    }
}
/// Returns UTF-8 byte length. Copies bytes only when capacity suffices, without a terminator.
#[unsafe(no_mangle)]
pub extern "C" fn ts_dedup_error(
    session: *const TsDedupSession,
    out: *mut u8,
    capacity: usize,
) -> usize {
    // SAFETY: A non-null session is live for the call.
    let Some(message) = unsafe { session.as_ref() }.and_then(|s| s.0.error()) else {
        return 0;
    };
    if !out.is_null() && capacity >= message.len() {
        // SAFETY: Caller provides capacity writable bytes disjoint from the error message.
        unsafe {
            ptr::copy_nonoverlapping(message.as_ptr(), out, message.len());
        }
    }
    message.len()
}
#[unsafe(no_mangle)]
pub extern "C" fn ts_dedup_report_summary(
    report: *const TsDedupReport,
    out: *mut TsDedupProgress,
) -> bool {
    // SAFETY: Non-null handle is live and output is writable, aligned and disjoint.
    let (Some(r), Some(out)) = (unsafe { report.as_ref() }, unsafe { out.as_mut() }) else {
        return false;
    };
    *out = r.0.summary.into();
    true
}
#[unsafe(no_mangle)]
pub extern "C" fn ts_dedup_report_group_count(report: *const TsDedupReport) -> usize {
    // SAFETY: A non-null report stays alive for this call.
    unsafe { report.as_ref() }.map_or(0, |r| r.0.groups.len())
}
#[unsafe(no_mangle)]
pub extern "C" fn ts_dedup_report_group(
    report: *const TsDedupReport,
    index: usize,
    out: *mut TsDedupGroup,
) -> bool {
    // SAFETY: Non-null handle is live and output is writable, aligned and disjoint.
    let (Some(g), Some(out)) = (
        unsafe { report.as_ref() }.and_then(|r| r.0.groups.get(index)),
        unsafe { out.as_mut() },
    ) else {
        return false;
    };
    *out = TsDedupGroup {
        entry_count: g.entries.len(),
        recommended_keep_index: g.recommended_keep_index,
        reclaimable_bytes: g.reclaimable_bytes,
        digest: *g.digest.as_bytes(),
    };
    true
}
/// The path is borrowed until ts_dedup_report_free.
#[unsafe(no_mangle)]
pub extern "C" fn ts_dedup_report_entry(
    report: *const TsDedupReport,
    group: usize,
    index: usize,
    out: *mut TsDedupEntry,
) -> bool {
    // SAFETY: Non-null handle is live and output is writable, aligned and disjoint.
    let (Some(entry), Some(out)) = (
        unsafe { report.as_ref() }.and_then(|r| r.0.groups.get(group)?.entries.get(index)),
        unsafe { out.as_mut() },
    ) else {
        return false;
    };
    let id = entry.identity;
    let Some(path) = entry.path.to_str() else {
        return false;
    };
    let ns = match id.modified.duration_since(std::time::UNIX_EPOCH) {
        Ok(d) => d.as_nanos() as i128,
        Err(e) => -(e.duration().as_nanos() as i128),
    };
    *out = TsDedupEntry {
        shared_blocks: entry.shared_blocks,
        path: TsStr::borrowed(path),
        dev: id.dev,
        ino: id.ino,
        logical_size: id.logical_size,
        alloc_size: id.alloc_size,
        mtime_sec: ns.div_euclid(1_000_000_000) as i64,
        mtime_nsec: ns.rem_euclid(1_000_000_000) as u32,
        node_id: entry.node_id,
    };
    true
}
#[unsafe(no_mangle)]
pub extern "C" fn ts_dedup_report_free(report: *mut TsDedupReport) {
    if !report.is_null() {
        // SAFETY: Caller transfers one owned report handle after all borrowed views expire.
        drop(unsafe { Box::from_raw(report) });
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn dedup_null_bounds_and_independent_report_lifetime() {
        use std::{
            mem::MaybeUninit,
            time::{Duration, Instant},
        };
        let nil = ptr::null_mut();
        assert!(ts_dedup_start(ptr::null(), ptr::null()).is_null());
        let mut report = ptr::dangling_mut();
        assert!(!ts_dedup_poll(nil, ptr::null_mut(), &mut report));
        assert!(report.is_null());
        ts_dedup_cancel(nil);
        ts_dedup_free(nil);
        ts_dedup_report_free(report);
        assert_eq!(ts_dedup_error(nil, ptr::null_mut(), 0), 0);
        assert!(!ts_dedup_report_summary(report, ptr::null_mut()));
        assert_eq!(ts_dedup_report_group_count(report), 0);
        let temp = tempfile::tempdir().unwrap();
        for name in ["a", "b"] {
            std::fs::write(temp.path().join(name), [7; 8192]).unwrap();
        }
        let tree = tree_handle(Arc::new(
            scan::scan(temp.path(), Default::default()).unwrap().tree,
        ));
        let mut options = TsDedupOptions {
            min_file_bytes: 1,
            max_groups: 3,
            excluded_paths: ptr::null(),
            excluded_count: 1,
        };
        assert!(ts_dedup_start(tree, &options).is_null());
        options.excluded_count = 0;
        let session = ts_dedup_start(tree, &options);
        ts_tree_free(tree);
        assert!(!session.is_null());
        let deadline = Instant::now() + Duration::from_secs(5);
        let mut progress = TsDedupProgress::from(crate::dedup::DedupProgress::default());
        assert_eq!(size_of::<TsDedupProgress>(), 80);
        while report.is_null() {
            assert!(Instant::now() < deadline);
            assert!(ts_dedup_poll(session, &mut progress, &mut report));
            assert!(progress.bytes_processed <= progress.bytes_total);
            std::thread::yield_now();
        }
        ts_dedup_free(session);
        assert_eq!(
            (progress.bytes_total, progress.bytes_processed),
            (16384, 16384)
        );
        let mut summary = TsDedupProgress::from(crate::dedup::DedupProgress::default());
        assert!(ts_dedup_report_summary(report, &mut summary));
        assert_eq!(
            (summary.bytes_total, summary.bytes_processed),
            (16384, 16384)
        );
        assert_eq!(ts_dedup_report_group_count(report), 1);
        let mut group = MaybeUninit::<TsDedupGroup>::uninit();
        let mut entry = MaybeUninit::<TsDedupEntry>::uninit();
        assert!(!ts_dedup_report_group(
            report,
            usize::MAX,
            group.as_mut_ptr()
        ));
        assert!(!ts_dedup_report_group(report, 0, ptr::null_mut()));
        assert!(!ts_dedup_report_entry(report, 1, 0, entry.as_mut_ptr()));
        assert!(!ts_dedup_report_entry(report, 0, 2, entry.as_mut_ptr()));
        assert!(ts_dedup_report_group(report, 0, group.as_mut_ptr()));
        assert!(ts_dedup_report_entry(report, 0, 1, entry.as_mut_ptr()));
        ts_dedup_report_free(report);
    }

    #[test]
    fn clean_plan_accepts_null_and_checks_bounds() {
        use std::mem::MaybeUninit;
        assert!(ts_clean_plan_compute(ptr::null(), ptr::null()).is_null());
        assert_eq!(ts_clean_plan_item_count(ptr::null()), 0);
        assert_eq!(ts_clean_plan_large_file_count(ptr::null()), 0);
        assert_eq!(ts_clean_plan_rule_count(ptr::null()), 0);
        ts_clean_plan_free(ptr::null_mut());
        let tree = ts_tree_demo_create();
        let plan = ts_clean_plan_compute(tree, ptr::null());
        ts_tree_free(tree);
        assert!(!plan.is_null());
        assert!(ts_clean_plan_rule_count(plan) > 0);
        assert!(ts_clean_plan_rule(
            plan,
            0,
            MaybeUninit::uninit().as_mut_ptr()
        ));
        assert!(!ts_clean_plan_rule(
            plan,
            usize::MAX,
            MaybeUninit::uninit().as_mut_ptr()
        ));
        assert!(!ts_clean_plan_item(
            plan,
            usize::MAX,
            MaybeUninit::uninit().as_mut_ptr()
        ));
        assert!(!ts_clean_plan_large_file(
            plan,
            usize::MAX,
            MaybeUninit::uninit().as_mut_ptr()
        ));
        assert!(!ts_clean_plan_summary(plan, ptr::null_mut()));
        ts_clean_plan_free(plan);
    }
    #[test]
    fn ffi_tree_search_copies_sorted_results_up_to_capacity() {
        let tree = ts_tree_demo_create();
        let mut ids = [u32::MAX; 3];
        let found = ts_tree_search(tree, 0, c"ARCHive".as_ptr(), ids.as_mut_ptr(), 2);
        assert_eq!(found, 2);
        assert_eq!(ids, [25, 11, u32::MAX]);

        ids.fill(u32::MAX);
        let found = ts_tree_search(
            tree,
            6,
            c"\tCaChe MEDia".as_ptr(),
            ids.as_mut_ptr(),
            ids.len(),
        );
        assert_eq!(found, 1);
        assert_eq!(ids, [23, u32::MAX, u32::MAX]);
        ts_tree_free(tree);
    }

    #[test]
    fn ffi_tree_search_rejects_invalid_arguments_without_writing() {
        let tree = ts_tree_demo_create();
        let mut ids = [u32::MAX; 2];
        let out = ids.as_mut_ptr();
        let query = c"archive".as_ptr();
        for (tree, root, query, out, capacity) in [
            (ptr::null_mut(), 0, query, out, 2),
            (tree, 0, ptr::null(), out, 2),
            (tree, 0, query, ptr::null_mut(), 2),
            (tree, 0, query, out, 0),
            (tree, u32::MAX, query, out, 2),
            (tree, ts_tree_node_count(tree), query, out, 2),
            (tree, 0, c"\xff".as_ptr(), out, 2),
            (tree, 0, c"".as_ptr(), out, 2),
            (tree, 0, c" \t\n ".as_ptr(), out, 2),
            (tree, 0, c"does not match".as_ptr(), out, 2),
        ] {
            assert_eq!(ts_tree_search(tree, root, query, out, capacity), 0);
        }
        assert_eq!(ids, [u32::MAX; 2]);
        ts_tree_free(tree);
    }

    #[test]
    fn viewport_layout_buffers_are_reused_and_outlive_the_tree() {
        let tree = tree_handle(Arc::new(Tree::synthetic(10_000)));
        let first = ts_layout_compute_view(tree, 1, 20.0, 20.0, 0, 4.0);
        let second = ts_layout_compute_view(tree, 1, 20.0, 20.0, 0, 4.0);
        assert!(!first.is_null() && !second.is_null());
        let mut len = 0;
        let rects = ts_layout_rects(first, &mut len);
        assert_eq!(len, 2);
        assert_eq!(rects, ts_layout_rects(second, ptr::null_mut()));
        ts_layout_free(first);
        ts_tree_free(tree);
        let mut aggregate = TsAggregate {
            count: 0,
            parent: 0,
            alloc_size: 0,
        };
        assert!(ts_layout_aggregate(second, 1, &mut aggregate));
        assert_eq!(aggregate.parent, 1);
        assert!(aggregate.count > 1 && aggregate.alloc_size > 0);
        assert!(!ts_layout_aggregate(second, 0, &mut aggregate));
        ts_layout_free(second);
    }

    #[test]
    fn scan_ffi_transfers_owned_tree_and_roundtrips_cache() {
        use std::{
            ffi::CString,
            fs,
            mem::MaybeUninit,
            thread,
            time::{Duration, Instant},
        };
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join("target");
        fs::create_dir(&root).unwrap();
        fs::write(root.join("example.rs"), [3; 4096]).unwrap();
        let root_path = CString::new(root.to_str().unwrap()).unwrap();
        let session = ts_scan_start(root_path.as_ptr(), 1, false);
        assert!(!session.is_null());
        let deadline = Instant::now() + Duration::from_secs(4);
        let tree = loop {
            let mut tree = ptr::null_mut();
            let mut progress = MaybeUninit::<TsScanProgress>::uninit();
            assert!(ts_scan_poll(session, progress.as_mut_ptr(), &mut tree));
            // SAFETY: A successful poll initialized all fields of progress.
            let progress = unsafe { progress.assume_init() };
            if progress.state == TS_SCAN_COMPLETE {
                break tree;
            }
            ts_tree_free(tree);
            assert_eq!(progress.state, TS_SCAN_RUNNING);
            assert!(Instant::now() < deadline);
            thread::sleep(Duration::from_millis(5));
        };
        ts_scan_free(session);
        assert_eq!(ts_tree_node_count(tree), 2);
        assert_eq!(ts_tree_suggestion_count(tree), 1);
        let mut suggestion = MaybeUninit::<TsSuggestion>::uninit();
        assert!(ts_tree_suggestion(tree, 0, suggestion.as_mut_ptr()));
        // SAFETY: The call initialized the result. The tree still owns the returned buffers.
        let suggestion = unsafe { suggestion.assume_init() };
        assert!(suggestion.cleanable);
        assert_eq!(suggestion.node_count, 1);
        let name = ts_tree_node_name(tree, 1);
        // SAFETY: The referenced name remains valid until the tree is freed.
        assert_eq!(
            unsafe { std::slice::from_raw_parts(name.data, name.len) },
            b"example.rs"
        );
        let cache = temp.path().join("cache.tsnap");
        let cache = CString::new(cache.to_str().unwrap()).unwrap();
        assert!(ts_cache_save(tree, cache.as_ptr()));
        ts_tree_free(tree);
        let tree = ts_cache_load(cache.as_ptr());
        assert_eq!(ts_tree_node_count(tree), 2);
        ts_tree_free(tree);
    }

    #[test]
    fn rect_matches_the_c_abi() {
        use std::mem::{align_of, offset_of, size_of};

        assert_eq!(size_of::<TsRect>(), 24);
        assert_eq!(align_of::<TsRect>(), 4);
        assert_eq!(offset_of!(TsRect, x), 0);
        assert_eq!(offset_of!(TsRect, y), 4);
        assert_eq!(offset_of!(TsRect, w), 8);
        assert_eq!(offset_of!(TsRect, h), 12);
        assert_eq!(offset_of!(TsRect, node), 16);
        assert_eq!(offset_of!(TsRect, depth), 20);
        assert_eq!(offset_of!(TsRect, color), 22);
        assert_eq!(offset_of!(TsRect, flags), 23);
    }

    #[test]
    fn ffi_layout_owns_stable_rects_after_tree_is_freed() {
        assert_eq!(ts_abi_version(), 2);
        let tree = ts_tree_demo_create();
        assert!(!tree.is_null());
        let count = ts_tree_node_count(tree) as usize;
        let layout = ts_layout_compute(tree, 0, 1280.0, 720.0);
        assert!(!layout.is_null());
        let first = ts_layout_rects(layout, ptr::null_mut());
        ts_tree_free(tree);

        let mut len = 0;
        let rects = ts_layout_rects(layout, &mut len);
        assert_eq!(rects, first);
        assert!(!rects.is_null());
        assert_eq!(len, count);
        // SAFETY: The pointer and length were returned by the live layout,
        // which is only freed after the last use of the slice.
        let rects = unsafe { std::slice::from_raw_parts(rects, len) };
        assert_eq!(rects[0].flags, TS_RECT_FLAG_DIR);
        assert_eq!((rects[0].w, rects[0].h), (1280.0, 720.0));
        assert!(
            rects
                .iter()
                .any(|rect| rect.flags & TS_RECT_FLAG_CLEANABLE != 0)
        );
        ts_layout_free(layout);
    }

    #[test]
    fn ffi_accepts_null_and_rejects_invalid_layout_inputs() {
        assert_eq!(ts_tree_node_count(ptr::null()), 0);
        ts_tree_free(ptr::null_mut());
        assert!(ts_layout_compute(ptr::null(), 0, 800.0, 600.0).is_null());
        let mut len = usize::MAX;
        assert!(ts_layout_rects(ptr::null(), &mut len).is_null());
        assert_eq!(len, 0);
        assert!(ts_layout_rects(ptr::null(), ptr::null_mut()).is_null());
        ts_layout_free(ptr::null_mut());

        let tree = ts_tree_demo_create();
        let count = ts_tree_node_count(tree);
        assert!(ts_layout_compute(tree, count, 800.0, 600.0).is_null());
        assert!(ts_layout_compute(tree, u32::MAX, 800.0, 600.0).is_null());
        for invalid in [0.0, -0.0, -1.0, f32::NAN, f32::INFINITY, f32::NEG_INFINITY] {
            assert!(ts_layout_compute(tree, 0, invalid, 600.0).is_null());
            assert!(ts_layout_compute(tree, 0, 800.0, invalid).is_null());
        }
        ts_tree_free(tree);
    }

    #[test]
    fn ffi_tree_builder_constructs_and_rejects_invalid_inputs() {
        assert!(ts_tree_builder_new(ptr::null(), c"Apps".as_ptr()).is_null());
        assert!(ts_tree_builder_new(c"/Applications".as_ptr(), ptr::null()).is_null());
        assert!(ts_tree_builder_finish(ptr::null_mut()).is_null());
        ts_tree_builder_free(ptr::null_mut());

        let aborted = ts_tree_builder_new(c"/Applications".as_ptr(), c"Apps".as_ptr());
        assert!(!aborted.is_null());
        ts_tree_builder_free(aborted);

        let builder = ts_tree_builder_new(c"/Applications".as_ptr(), c"Apps".as_ptr());
        assert!(!builder.is_null());
        assert_eq!(
            ts_tree_builder_add_node(builder, 0, ptr::null(), 10, 10, 1, 0, false, 4, false),
            u32::MAX
        );
        let app =
            ts_tree_builder_add_node(builder, 0, c"Code".as_ptr(), 0, 0, 0, 0, true, 4, false);
        assert_eq!(app, 1);
        let bundle = ts_tree_builder_add_node(
            builder,
            app,
            c"Code.app".as_ptr(),
            2048,
            2048,
            1,
            0,
            false,
            4,
            false,
        );
        assert_eq!(bundle, 2);
        let cache = ts_tree_builder_add_node(
            builder,
            app,
            c"Caches".as_ptr(),
            1024,
            1024,
            1,
            0,
            false,
            2,
            true,
        );
        assert_eq!(cache, 3);
        // Adding a child to a non-directory fails cleanly.
        assert_eq!(
            ts_tree_builder_add_node(
                builder,
                bundle,
                c"Bad".as_ptr(),
                1,
                1,
                1,
                0,
                false,
                0,
                false
            ),
            u32::MAX
        );

        let tree = ts_tree_builder_finish(builder);
        assert!(!tree.is_null());
        assert_eq!(ts_tree_node_count(tree), 4);
        let layout = ts_layout_compute(tree, 0, 800.0, 600.0);
        assert!(!layout.is_null());
        ts_layout_free(layout);
        ts_tree_free(tree);
    }
}
