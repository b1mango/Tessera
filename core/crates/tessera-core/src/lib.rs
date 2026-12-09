#![deny(unsafe_code)]

pub mod cache;
pub mod classify;
pub mod clean;
pub mod dedup;
mod error;
#[allow(unsafe_code)]
mod ffi;
mod layout;
pub mod scan;
mod tree;
pub mod watch;

pub use error::LayoutError;
pub use ffi::{
    TS_ABI_VERSION, TS_RECT_FLAG_AGGREGATE, TS_RECT_FLAG_CLEANABLE, TS_RECT_FLAG_DATALESS,
    TS_RECT_FLAG_DIR, TS_RECT_FLAG_NO_PERMISSION, TS_RECT_FLAG_SELECTED, TsRect,
};
pub use layout::{Aggregate, Layout, LayoutOptions};
pub use tree::{Node, NodeKind, Tree, TreeBuilder};
