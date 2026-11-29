//! FSEvents replay and read-only incremental tree refresh.

#[cfg(not(target_os = "macos"))]
mod generic;
#[cfg(target_os = "macos")]
#[allow(unsafe_code)]
mod macos;
mod refresh;
pub use refresh::RefreshResult;

#[cfg(not(target_os = "macos"))]
pub use generic::{Watcher, current_event_id};
#[cfg(target_os = "macos")]
pub use macos::{Watcher, current_event_id};

use std::path::PathBuf;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Change {
    pub path: PathBuf,
    pub recursive: bool,
}

#[derive(Debug, Default)]
pub struct ChangeSet {
    pub changes: Vec<Change>,
    pub event_id: u64,
    pub history_done: bool,
    pub root_changed: bool,
    /// No trustworthy history is available for any part of the watched root.
    pub history_lost: bool,
}

impl ChangeSet {
    pub fn is_empty(&self) -> bool {
        self.changes.is_empty() && !self.root_changed && !self.history_lost
    }
}
