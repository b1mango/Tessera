#![deny(unsafe_code)]

mod error;
#[allow(unsafe_code)]
mod ffi;
mod layout;
pub mod scan;

mod tree;

pub use error::LayoutError;
pub use ffi::{
    TS_ABI_VERSION, TS_RECT_FLAG_CLEANABLE, TS_RECT_FLAG_DIR, TS_RECT_FLAG_SELECTED, TsRect,
};
pub use layout::Layout;
pub use tree::Tree;
