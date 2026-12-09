use std::{
    collections::HashMap,
    fs, io,
    path::{Component, Path},
    sync::atomic::{AtomicBool, Ordering},
};

use crate::{
    Node, NodeKind, Tree,
    cache::timestamp,
    scan::{ScanError, ScanOptions, scan_cancellable, volume_uuid},
    tree::{HAS_HARDLINKS, NONE},
};

use super::ChangeSet;

pub struct RefreshResult {
    pub tree: Tree,
    /// Number of filesystem subtrees rescanned (zero for checkpoint-only updates).
    pub rescanned_subtrees: usize,
    pub full_rescan: bool,
}

impl Tree {
    /// Apply a completed FSEvents batch. Keep the old snapshot if this operation fails.
    pub fn refresh(
        &self,
        changes: &ChangeSet,
        options: ScanOptions,
    ) -> Result<RefreshResult, ScanError> {
        self.refresh_cancellable(changes, options, &AtomicBool::new(false))
    }
    pub(crate) fn refresh_cancellable(
        &self,
        changes: &ChangeSet,
        options: ScanOptions,
        cancelled: &AtomicBool,
    ) -> Result<RefreshResult, ScanError> {
        let check = || {
            if cancelled.load(Ordering::Relaxed) {
                Err(ScanError::Cancelled)
            } else {
                Ok(())
            }
        };
        check()?;
        let root = self.root_path();
        if self.incomplete || self.nodes().is_empty() {
            return Err(ScanError::at(
                root,
                io::Error::new(
                    io::ErrorKind::InvalidInput,
                    "refresh requires a complete snapshot",
                ),
            ));
        }
        // Advance at most to the delivered batch, even if new events arrive during scanning.
        let checkpoint = if changes.event_id == 0 && (changes.history_lost || changes.root_changed)
        {
            super::current_event_id().unwrap_or(0)
        } else {
            changes.event_id
        };
        let full = || -> Result<RefreshResult, ScanError> {
            let mut tree = scan_cancellable(root, options, cancelled)?.tree;
            tree.metadata.event_id = checkpoint;
            Ok(RefreshResult {
                tree,
                rescanned_subtrees: 1,
                full_rescan: true,
            })
        };
        if changes.history_lost || changes.root_changed {
            return full();
        }
        let mut candidates = Vec::new();
        for change in &changes.changes {
            check()?;
            let Ok(relative) = change.path.strip_prefix(root) else {
                continue;
            };
            if relative
                .components()
                .any(|component| !matches!(component, Component::Normal(_)))
            {
                return full();
            }
            let mut path = change.path.as_path();
            // A directory event normally names the containing directory. A file or a
            // disappearing directory requires refreshing its nearest tracked parent.
            loop {
                if path == root {
                    return full();
                }
                match (self.directory_id(path), fs::symlink_metadata(path)) {
                    (Some(id), Ok(meta)) if meta.is_dir() => {
                        candidates.push((path, id));
                        break;
                    }
                    (_, Err(error)) if error.kind() == io::ErrorKind::PermissionDenied => {
                        return full();
                    }
                    (_, Err(error))
                        if !matches!(
                            error.kind(),
                            io::ErrorKind::NotFound | io::ErrorKind::NotADirectory
                        ) =>
                    {
                        return Err(ScanError::at(path, error));
                    }
                    _ => {}
                }
                let Some(parent) = path.parent() else {
                    return full();
                };
                path = parent;
            }
        }
        if candidates.is_empty() {
            check()?;
            let mut tree = self.clone();
            check()?;
            if changes.history_done && checkpoint != 0 {
                tree.metadata.event_id = checkpoint;
            }
            return Ok(RefreshResult {
                tree,
                rescanned_subtrees: 0,
                full_rescan: false,
            });
        }
        if self.names_lossy
            || self.nodes().iter().any(has_hardlinks)
            || (self.metadata.volume_uuid != [0; 16]
                && volume_uuid(root) != Some(self.metadata.volume_uuid))
        {
            return full();
        }
        candidates.sort_unstable();
        let mut previous = None;
        let mut replacements = HashMap::new();
        for (path, id) in candidates {
            check()?;
            if previous.is_some_and(|parent| path.starts_with(parent)) {
                continue;
            }
            // Canonicalization inside scan must never let a replaced ancestor take
            // a refresh through a symlink or onto a volume excluded from the base scan.
            match fs::canonicalize(path) {
                Ok(canonical) if canonical == path => {}
                _ => return full(),
            }
            let replacement = match scan_cancellable(path, options, cancelled) {
                Ok(result) => result.tree,
                Err(ScanError::Io { source, .. })
                    if matches!(
                        source.kind(),
                        io::ErrorKind::NotFound | io::ErrorKind::NotADirectory
                    ) =>
                {
                    return full();
                }
                Err(error) => return Err(error),
            };
            if replacement.root_path() != path
                || replacement.names_lossy
                || replacement.nodes().iter().any(has_hardlinks)
                || (root != Path::new("/")
                    && replacement.metadata.volume_uuid != self.metadata.volume_uuid)
            {
                return full();
            }
            replacements.insert(id, replacement);
            previous = Some(path);
        }
        let mut tree = Tree::default();
        tree.root.push(root);
        tree.nodes.reserve(self.nodes.len());
        tree.names.reserve(self.names.len());
        tree.metadata = self.metadata;
        tree.metadata.event_id = checkpoint;
        tree.metadata.scanned_at = timestamp();
        let mut stack = vec![(self, 0, NONE)];
        while let Some((source, id, parent)) = stack.pop() {
            check()?;
            let original = &source.nodes()[id as usize];
            if let Some(sibling) = original.next_sibling() {
                stack.push((source, sibling, parent));
            }
            let (source, id) = if std::ptr::eq(source, self) {
                replacements
                    .get(&id)
                    .map_or((source, id), |replacement| (replacement, 0))
            } else {
                (source, id)
            };
            let mut node = source.nodes()[id as usize];
            if node.kind() == NodeKind::Directory {
                // Restore the directory's own allocation before recomputing totals.
                for (_, child) in source.children(id) {
                    check()?;
                    node.alloc_size = node.alloc_size.saturating_sub(child.alloc_size);
                    node.logical_size = node.logical_size.saturating_sub(child.logical_size);
                    node.file_count = node.file_count.saturating_sub(child.file_count);
                }
            }
            let next = tree.node_count();
            let name = source.name(id).ok_or(ScanError::TreeTooLarge)?;
            tree.push_node(name, node, parent)
                .map_err(|_| ScanError::TreeTooLarge)?;
            if let Some(child) = node.first_child() {
                stack.push((source, child, next));
            }
        }
        if !tree.finish_while(|| check().is_ok()) {
            return Err(ScanError::Cancelled);
        }
        Ok(RefreshResult {
            tree,
            rescanned_subtrees: replacements.len(),
            full_rescan: false,
        })
    }

    fn directory_id(&self, path: &Path) -> Option<u32> {
        let mut current = 0;
        for component in path.strip_prefix(self.root_path()).ok()?.components() {
            let name = component.as_os_str().to_str()?;
            current = self
                .children(current)
                .find(|&(id, node)| {
                    node.kind() == NodeKind::Directory && self.name(id) == Some(name)
                })?
                .0;
        }
        Some(current)
    }
}

fn has_hardlinks(node: &Node) -> bool {
    node.flags & HAS_HARDLINKS != 0
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{scan::scan, watch::Change};

    fn change(path: &Path, recursive: bool) -> Change {
        Change {
            path: path.to_path_buf(),
            recursive,
        }
    }

    #[test]
    fn subtree_refresh_matches_full_scan_after_add_modify_and_delete() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let nested = root.join("project/target");
        let removed = nested.join("obsolete");
        let modified = nested.join("modified");
        fs::create_dir_all(&removed).unwrap();
        fs::create_dir(root.join("untouched")).unwrap();
        fs::write(root.join("untouched/keep"), [3; 4096]).unwrap();
        fs::write(&modified, [1; 32]).unwrap();
        fs::write(removed.join("old"), [2; 512]).unwrap();
        let options = ScanOptions {
            threads: Some(2),
            ..ScanOptions::default()
        };
        let initial = scan(&root, options).unwrap().tree;
        let old_count = initial.node_count();
        fs::remove_dir_all(&removed).unwrap();
        fs::write(&modified, [4; 8192]).unwrap();
        fs::create_dir(nested.join("new")).unwrap();
        fs::write(nested.join("new/added.rs"), [5; 4096]).unwrap();
        let set = ChangeSet {
            changes: vec![
                change(&removed, false),
                change(&modified, false),
                change(&nested, true),
                change(&nested.join("new"), true),
            ],
            event_id: initial.metadata().event_id + 1,
            history_done: true,
            ..ChangeSet::default()
        };
        let result = initial.refresh(&set, options).unwrap();
        let full = scan(&root, options).unwrap().tree;
        assert!(!result.full_rescan);
        assert_eq!(result.rescanned_subtrees, 1);
        assert_eq!(result.tree.metadata().event_id, set.event_id);
        assert_eq!(initial.node_count(), old_count);
        assert!(result.tree.same_contents(&full));
        assert_eq!(result.tree.suggestions()[0].rule.id, "project-builds");

        let empty = ChangeSet {
            event_id: set.event_id + 1,
            history_done: true,
            ..ChangeSet::default()
        };
        let unchanged = result.tree.refresh(&empty, options).unwrap();
        assert_eq!(unchanged.rescanned_subtrees, 0);
        assert_eq!(unchanged.tree.metadata().event_id, empty.event_id);
        assert!(unchanged.tree.same_contents(&full));
        let lost = ChangeSet {
            history_lost: true,
            ..empty
        };
        let refreshed = initial.refresh(&lost, options).unwrap();
        assert!(refreshed.full_rescan);
        assert!(refreshed.tree.same_contents(&full));
    }

    #[cfg(unix)]
    #[test]
    fn adding_cross_subtree_hardlink_triggers_global_deduplication() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        for dir in ["a", "b"] {
            fs::create_dir(root.join(dir)).unwrap();
        }
        fs::write(root.join("a/source"), [1; 1024]).unwrap();
        let options = ScanOptions {
            threads: Some(1),
            ..ScanOptions::default()
        };
        let initial = scan(&root, options).unwrap().tree;
        fs::hard_link(root.join("a/source"), root.join("b/link")).unwrap();
        let updated = initial
            .refresh(
                &ChangeSet {
                    changes: vec![change(&root.join("b"), false)],
                    history_done: true,
                    ..ChangeSet::default()
                },
                options,
            )
            .unwrap();
        assert!(updated.full_rescan);
        assert_eq!(updated.tree.node(0).unwrap().logical_size, 1024);
        assert_eq!(updated.tree.node(0).unwrap().file_count, 2);
    }
}
