use std::ptr;

use crate::{Layout, Tree};

pub const TS_ABI_VERSION: u32 = 1;
pub const TS_RECT_FLAG_DIR: u8 = 1 << 0;
pub const TS_RECT_FLAG_CLEANABLE: u8 = 1 << 1;
pub const TS_RECT_FLAG_SELECTED: u8 = 1 << 2;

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

pub struct TsTree(Tree);
pub struct TsLayout(Layout);

// This module is private to Rust consumers. The C API requires live handles
// from this library and uses the ts_ prefix for its exported symbols.
#[unsafe(no_mangle)]
pub extern "C" fn ts_abi_version() -> u32 {
    TS_ABI_VERSION
}

/// Creates a tree. Release it with ts_tree_free.
#[unsafe(no_mangle)]
pub extern "C" fn ts_tree_demo_create() -> *mut TsTree {
    Box::into_raw(Box::new(TsTree(Tree::demo())))
}

/// Returns the number of nodes, or 0 for NULL. A non-NULL tree must be live.
#[unsafe(no_mangle)]
pub extern "C" fn ts_tree_node_count(tree: *const TsTree) -> u32 {
    // SAFETY: A non-null tree is a live handle from ts_tree_demo_create and
    // must stay live and immutable for the duration of this call.
    unsafe { tree.as_ref() }.map_or(0, |tree| tree.0.node_count())
}

/// Releases a live tree created by ts_tree_demo_create, once. NULL is allowed.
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
    // SAFETY: A non-null tree is a live handle from ts_tree_demo_create and
    // must stay live and immutable for the duration of this call.
    let Some(tree) = (unsafe { tree.as_ref() }) else {
        return ptr::null_mut();
    };
    match Layout::compute(&tree.0, root, width, height) {
        Ok(layout) => Box::into_raw(Box::new(TsLayout(layout))),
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

#[cfg(test)]
mod tests {
    use super::*;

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
        assert_eq!(ts_abi_version(), 1);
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
}
