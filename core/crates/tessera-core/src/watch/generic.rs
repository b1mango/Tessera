use std::{io, path::Path};

use super::ChangeSet;

pub fn current_event_id() -> Option<u64> {
    None
}

pub struct Watcher;

impl Watcher {
    pub fn start(_root: &Path, _since_event_id: u64) -> io::Result<Self> {
        Err(io::Error::new(
            io::ErrorKind::Unsupported,
            "FSEvents is only available on macOS",
        ))
    }

    pub fn poll(&self, _flush: bool) -> ChangeSet {
        ChangeSet::default()
    }
}
