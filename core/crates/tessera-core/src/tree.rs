use std::{
    cmp::Reverse,
    collections::BinaryHeap,
    io,
    path::{Path, PathBuf},
    sync::OnceLock,
};

use bytemuck::{Pod, Zeroable};
use caseless::Caseless;
use memchr::memmem::Finder;

use crate::{
    TS_RECT_FLAG_CLEANABLE, TS_RECT_FLAG_DATALESS, TS_RECT_FLAG_DIR, TS_RECT_FLAG_NO_PERMISSION,
    classify::{self, Classification, Suggestion},
};

pub(crate) const NONE: u32 = u32::MAX;
const GIB: u64 = 1 << 30;
const DIR: u8 = TS_RECT_FLAG_DIR;
const CLEAN: u8 = TS_RECT_FLAG_CLEANABLE;

pub const NO_PERMISSION: u16 = TS_RECT_FLAG_NO_PERMISSION as u16;
pub const DATALESS: u16 = TS_RECT_FLAG_DATALESS as u16;
pub const HARDLINK_DUPLICATE: u16 = 1 << 8;
pub const CLONE: u16 = 1 << 9;
pub(crate) const HAS_HARDLINKS: u16 = 1 << 10;

#[repr(u8)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum NodeKind {
    Directory,
    File,
    Symlink,
    Other,
}

/// Fixed-width snapshot record. All fields are plain integers and all 48 bytes are explicit.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Pod, Zeroable)]
#[repr(C)]
pub struct Node {
    pub alloc_size: u64,
    pub logical_size: u64,
    pub(crate) parent: u32,
    pub(crate) first_child: u32,
    pub(crate) next_sibling: u32,
    pub(crate) name_offset: u32,
    pub file_count: u32,
    pub mtime: u32,
    pub(crate) name_len: u16,
    pub flags: u16,
    pub(crate) kind: u8,
    pub category: u8,
    pub(crate) rule: u8,
    pub(crate) reserved: u8,
}

const _: () = assert!(size_of::<Node>() == 48);

impl Node {
    pub fn parent(&self) -> Option<u32> {
        node_id(self.parent)
    }
    pub fn first_child(&self) -> Option<u32> {
        node_id(self.first_child)
    }
    pub fn next_sibling(&self) -> Option<u32> {
        node_id(self.next_sibling)
    }
    pub fn kind(&self) -> NodeKind {
        match self.kind {
            0 => NodeKind::Directory,
            1 => NodeKind::File,
            2 => NodeKind::Symlink,
            _ => NodeKind::Other,
        }
    }

    pub(crate) fn leaf(kind: NodeKind, classification: Classification) -> Self {
        Self {
            parent: NONE,
            first_child: NONE,
            next_sibling: NONE,
            flags: u16::from(
                (if kind == NodeKind::Directory { DIR } else { 0 })
                    | classify::cleanable_flag(classification),
            ),
            kind: kind as u8,
            category: classification.category as u8,
            rule: classification.rule,
            file_count: u32::from(kind == NodeKind::File),
            ..Self::zeroed()
        }
    }
}

fn node_id(id: u32) -> Option<u32> {
    (id != NONE).then_some(id)
}

/// Immutable after construction. IDs and borrowed strings are scoped to this snapshot.
#[derive(Clone, Default)]
pub struct Tree {
    pub(crate) nodes: Vec<Node>,
    pub(crate) names: String,
    pub(crate) root: PathBuf,
    pub(crate) names_lossy: bool,
    pub(crate) incomplete: bool,
    pub(crate) metadata: crate::cache::SnapshotMetadata,
    suggestions: OnceLock<Vec<Suggestion>>,
}

// Parent ID, directly allocated GiB, category, flags. Parents precede their
// children, and siblings are listed in descending order of total allocation.
const DEMO: &[(u32, u64, u8, u8)] = &[
    (NONE, 0, 9, DIR),      // 0: Disk (423 GiB total)
    (0, 0, 5, DIR),         // 1: Media (124 GiB)
    (0, 0, 4, DIR),         // 2: Applications (70 GiB)
    (0, 0, 0, DIR),         // 3: Developer (66 GiB)
    (0, 0, 8, DIR),         // 4: System (62 GiB)
    (0, 0, 7, DIR),         // 5: Sync drive (49 GiB)
    (0, 0, 2, DIR | CLEAN), // 6: Caches (31 GiB)
    (0, 0, 6, DIR),         // 7: Documents (17 GiB)
    (0, 4, 9, 0),           // 8: Miscellaneous archive
    (1, 75, 5, 0),          // 9: Video collection
    (1, 0, 5, DIR),         // 10: Photo library (41 GiB)
    (1, 8, 5, 0),           // 11: Music archive
    (2, 28, 4, 0),          // 12: Video editor
    (2, 25, 4, 0),          // 13: Design suite
    (2, 17, 4, 0),          // 14: Game
    (3, 30, 3, 0),          // 15: Toolchains
    (3, 0, 1, DIR | CLEAN), // 16: Build products (24 GiB)
    (3, 0, 0, DIR),         // 17: Repositories (12 GiB)
    (4, 37, 8, 0),          // 18: System image
    (4, 25, 8, 0),          // 19: System data
    (5, 30, 7, 0),          // 20: Synced photos
    (5, 19, 7, 0),          // 21: Synced documents
    (6, 18, 2, CLEAN),      // 22: Package cache
    (6, 9, 2, CLEAN),       // 23: Media cache
    (6, 4, 2, CLEAN),       // 24: Browser cache
    (7, 9, 6, 0),           // 25: Work archive
    (7, 6, 6, 0),           // 26: Reference library
    (7, 2, 6, 0),           // 27: Personal archive
    (10, 23, 5, 0),         // 28: Photo originals
    (10, 18, 5, 0),         // 29: Photo edits
    (16, 10, 1, CLEAN),     // 30: Debug artifacts
    (16, 8, 1, CLEAN),      // 31: Release artifacts
    (16, 6, 1, CLEAN),      // 32: Build intermediates
    (17, 8, 0, 0),          // 33: Main repository
    (17, 4, 0, 0),          // 34: Tools repository
];

const DEMO_NAMES: &[&str] = &[
    "Disk",
    "Media",
    "Applications",
    "Developer",
    "System",
    "Sync drive",
    "Caches",
    "Documents",
    "Miscellaneous archive",
    "Video collection",
    "Photo library",
    "Music archive",
    "Video editor",
    "Design suite",
    "Game",
    "Toolchains",
    "Build products",
    "Repositories",
    "System image",
    "System data",
    "Synced photos",
    "Synced documents",
    "Package cache",
    "Media cache",
    "Browser cache",
    "Work archive",
    "Reference library",
    "Personal archive",
    "Photo originals",
    "Photo edits",
    "Debug artifacts",
    "Release artifacts",
    "Build intermediates",
    "Main repository",
    "Tools repository",
];

impl Tree {
    pub const ROOT: u32 = 0;

    pub fn demo() -> Self {
        let mut tree = Self {
            root: PathBuf::from("/Disk"),
            ..Self::default()
        };
        for (&(parent, gib, category, flags), &name) in DEMO.iter().zip(DEMO_NAMES) {
            let kind = if flags & DIR != 0 {
                NodeKind::Directory
            } else {
                NodeKind::File
            };
            let mut node = Node::leaf(kind, Classification::DEFAULT);
            node.alloc_size = gib * GIB;
            node.logical_size = node.alloc_size;
            node.category = category;
            node.flags = u16::from(flags);
            let _ = tree.push_node(name, node, parent);
        }
        tree.finish();
        tree
    }

    /// Deterministic, compact fixture for core memory and snapshot benchmarks.
    #[doc(hidden)]
    pub fn synthetic(node_count: u32) -> Self {
        const DIRS: u32 = 256;
        let node_count = node_count.max(1);
        let dir_count = node_count.min(DIRS);
        let root = if cfg!(windows) {
            r"C:\synthetic"
        } else {
            "/synthetic"
        };
        let mut tree = Self {
            root: PathBuf::from(root),
            nodes: Vec::with_capacity(node_count as usize),
            ..Self::default()
        };
        for id in 0..node_count {
            let dir = id < dir_count;
            let mut node = Node::leaf(
                if dir {
                    NodeKind::Directory
                } else {
                    NodeKind::File
                },
                Classification::DEFAULT,
            );
            node.alloc_size = if dir {
                0
            } else {
                (1 + u64::from(id % 63)) * 4096
            };
            node.logical_size = node.alloc_size;
            let parent = if id == 0 {
                NONE
            } else if dir || dir_count == 1 {
                0
            } else {
                1 + id % (dir_count - 1)
            };
            let name = if id == 0 {
                "synthetic".to_owned()
            } else {
                format!("item-{id}")
            };
            let _ = tree.push_node(&name, node, parent);
        }
        tree.finish();
        tree
    }

    pub fn node_count(&self) -> u32 {
        self.nodes.len() as u32
    }
    pub fn nodes(&self) -> &[Node] {
        &self.nodes
    }
    pub fn node(&self, id: u32) -> Option<&Node> {
        self.nodes.get(id as usize)
    }
    pub fn name(&self, id: u32) -> Option<&str> {
        self.node(id).and_then(|node| self.node_name(node))
    }
    pub fn root_path(&self) -> &Path {
        &self.root
    }
    pub fn metadata(&self) -> &crate::cache::SnapshotMetadata {
        &self.metadata
    }

    pub(crate) fn node_name(&self, node: &Node) -> Option<&str> {
        let start = node.name_offset as usize;
        self.names
            .get(start..start.checked_add(usize::from(node.name_len))?)
    }

    pub fn path(&self, id: u32) -> Option<PathBuf> {
        let mut levels = Vec::new();
        let mut next = id;
        while let Some(parent) = self.node(next)?.parent() {
            levels.push(self.name(next)?);
            next = parent;
        }
        let mut path = self.root.clone();
        for name in levels.into_iter().rev() {
            path.push(name);
        }
        Some(path)
    }

    pub fn children(&self, id: u32) -> impl Iterator<Item = (u32, &Node)> {
        let mut next = self.node(id).map_or(NONE, |node| node.first_child);
        std::iter::from_fn(move || {
            let id = next;
            let child = self.node(id)?;
            next = child.next_sibling;
            Some((id, child))
        })
    }

    /// Finds names containing every whitespace-separated query token, using Unicode case folding.
    /// Results are ordered by descending allocation size, then ascending node ID.
    /// The snapshot root is omitted; a selected subtree root can match.
    pub fn search(&self, root: u32, query: &str, limit: usize) -> Vec<u32> {
        let query = query.trim();
        if query.is_empty() || limit == 0 || self.node(root).is_none() {
            return Vec::new();
        }

        let query = caseless::default_case_fold_str(query);
        let tokens: Vec<_> = query.split_whitespace().map(Finder::new).collect();
        let mut folded_name = String::new();
        let mut best = BinaryHeap::new();
        let mut consider = |id, node: &Node| {
            let rank = (node.alloc_size, Reverse(id));
            if best.len() == limit && best.peek().is_some_and(|&Reverse(worst)| rank <= worst) {
                return;
            }
            let Some(name) = self.node_name(node) else {
                return;
            };
            folded_name.clear();
            if name.is_ascii() {
                folded_name.push_str(name);
                folded_name.make_ascii_lowercase();
            } else {
                folded_name.extend(name.chars().default_case_fold());
            }
            if tokens
                .iter()
                .all(|token| token.find(folded_name.as_bytes()).is_some())
            {
                if best.len() < limit {
                    best.push(Reverse(rank));
                } else if let Some(mut worst) = best.peek_mut() {
                    *worst = Reverse(rank);
                }
            }
        };

        if root == Self::ROOT {
            for (id, node) in self.nodes.iter().enumerate().skip(1) {
                consider(id as u32, node);
            }
        } else {
            let mut pending = vec![root];
            while let Some(id) = pending.pop() {
                let Some(node) = self.node(id) else {
                    continue;
                };
                if id != root && node.next_sibling != NONE {
                    pending.push(node.next_sibling);
                }
                if node.first_child != NONE {
                    pending.push(node.first_child);
                }
                consider(id, node);
            }
        }

        best.into_sorted_vec()
            .into_iter()
            .map(|Reverse((_, Reverse(id)))| id)
            .collect()
    }

    /// Compare all directory entries and their attributes by path, irrespective of snapshot IDs.
    pub fn same_contents(&self, other: &Self) -> bool {
        if self.root != other.root
            || self.node_count() != other.node_count()
            || self.names_lossy != other.names_lossy
        {
            return false;
        }
        if self.nodes.is_empty() {
            return true;
        }
        let mut stack = vec![(0, 0)];
        while let Some((left_id, right_id)) = stack.pop() {
            let left = &self.nodes[left_id as usize];
            let right = &other.nodes[right_id as usize];
            if self.name(left_id) != other.name(right_id)
                || (left.kind, left.flags, left.category, left.rule)
                    != (right.kind, right.flags, right.category, right.rule)
                || (
                    left.alloc_size,
                    left.logical_size,
                    left.file_count,
                    left.mtime,
                ) != (
                    right.alloc_size,
                    right.logical_size,
                    right.file_count,
                    right.mtime,
                )
            {
                return false;
            }
            for (left, right) in [
                (left.first_child(), right.first_child()),
                (left.next_sibling(), right.next_sibling()),
            ] {
                match (left, right) {
                    (Some(left), Some(right)) => stack.push((left, right)),
                    (None, None) => {}
                    _ => return false,
                }
            }
        }
        true
    }

    pub fn suggestions(&self) -> &[Suggestion] {
        self.suggestions.get_or_init(|| classify::suggestions(self))
    }

    pub(crate) fn add(&mut self, name: &str, mut node: Node) -> io::Result<()> {
        if self.nodes.len() >= NONE as usize
            || self.names.len().saturating_add(name.len()) > u32::MAX as usize
        {
            return Err(io::Error::other(
                "tree exceeds the node or name pool index limit",
            ));
        }
        node.name_len = u16::try_from(name.len()).map_err(io::Error::other)?;
        node.name_offset = self.names.len() as u32;
        self.names.push_str(name);
        self.nodes.push(node);
        Ok(())
    }

    pub(crate) fn push_node(&mut self, name: &str, mut node: Node, parent: u32) -> io::Result<()> {
        node.parent = parent;
        node.first_child = NONE;
        node.next_sibling = self.node(parent).map_or(NONE, |node| node.first_child);
        let id = self.node_count();
        self.add(name, node)?;
        if parent != NONE {
            self.nodes[parent as usize].first_child = id;
        }
        Ok(())
    }

    pub(crate) fn append_children(&mut self, parent: u32, batch: &Self) -> Option<u32> {
        let first = self.nodes.len();
        let end = first.checked_add(batch.nodes.len())?;
        let name_base = self.names.len();
        if end > NONE as usize || name_base.saturating_add(batch.names.len()) > u32::MAX as usize {
            return None;
        }
        self.names.push_str(&batch.names);
        self.names_lossy |= batch.names_lossy;
        self.nodes
            .extend(batch.nodes.iter().enumerate().map(|(i, &node)| Node {
                parent,
                name_offset: node.name_offset + name_base as u32,
                next_sibling: if first + i + 1 == end {
                    NONE
                } else {
                    (first + i + 1) as u32
                },
                ..node
            }));
        if first < end {
            self.nodes[parent as usize].first_child = first as u32;
        }
        Some(first as u32)
    }

    pub(crate) fn finish(&mut self) {
        self.finish_while(|| true);
    }

    pub(crate) fn finish_while(&mut self, continuing: impl Fn() -> bool) -> bool {
        self.nodes.shrink_to_fit();
        self.names.shrink_to_fit();
        // Parents precede their children even when workers append batches concurrently.
        let mut children = Vec::new();
        let mut merged = Vec::new();
        for id in (0..self.nodes.len()).rev() {
            if !continuing() {
                return false;
            }
            let node = self.nodes[id];
            if node.parent != NONE {
                let parent = &mut self.nodes[node.parent as usize];
                parent.alloc_size = parent.alloc_size.saturating_add(node.alloc_size);
                parent.logical_size = parent.logical_size.saturating_add(node.logical_size);
                parent.file_count = parent.file_count.saturating_add(node.file_count);
            }
            if node.first_child == NONE
                || self.nodes[node.first_child as usize].next_sibling == NONE
            {
                continue;
            }
            children.clear();
            for (child, node) in self.children(id as u32) {
                if !continuing() {
                    return false;
                }
                children.push((Reverse(node.alloc_size), child));
            }
            let compare = |a: &(Reverse<u64>, u32), b: &(Reverse<u64>, u32)| {
                a.0.cmp(&b.0)
                    .then_with(|| self.name(a.1).cmp(&self.name(b.1)))
                    .then_with(|| a.1.cmp(&b.1))
            };
            // Bound each non-interruptible sort. Merge sorted runs with cancellation
            // checkpoints even for a single directory with millions of children.
            const RUN: usize = 1024;
            for run in children.chunks_mut(RUN) {
                if !continuing() {
                    return false;
                }
                run.sort_unstable_by(compare);
            }
            let mut width = RUN;
            while width < children.len() {
                merged.clear();
                for pair in children.chunks(width * 2) {
                    let (left, right) = pair.split_at(width.min(pair.len()));
                    let (mut i, mut j) = (0, 0);
                    while i < left.len() || j < right.len() {
                        if !continuing() {
                            return false;
                        }
                        if j == right.len()
                            || (i < left.len() && compare(&left[i], &right[j]).is_le())
                        {
                            merged.push(left[i]);
                            i += 1;
                        } else {
                            merged.push(right[j]);
                            j += 1;
                        }
                    }
                }
                std::mem::swap(&mut children, &mut merged);
                width *= 2;
            }
            self.nodes[id].first_child = children[0].1;
            for pair in children.windows(2) {
                if !continuing() {
                    return false;
                }
                self.nodes[pair[0].1 as usize].next_sibling = pair[1].1;
            }
            if let Some(&(_, last)) = children.last() {
                self.nodes[last as usize].next_sibling = NONE;
            }
        }
        continuing()
    }
}

/// Incremental builder for custom aggregated trees (for example, the Space
/// "By App" view combining `.app` bundles with scattered Library data).
pub struct TreeBuilder {
    tree: Tree,
}

impl TreeBuilder {
    pub fn new(root_path: PathBuf, root_name: &str) -> io::Result<Self> {
        let mut tree = Tree {
            root: root_path,
            ..Tree::default()
        };
        let root = Node::leaf(NodeKind::Directory, Classification::DEFAULT);
        tree.push_node(root_name, root, NONE)?;
        Ok(Self { tree })
    }

    #[allow(clippy::too_many_arguments)]
    pub fn add_node(
        &mut self,
        parent: u32,
        name: &str,
        alloc_size: u64,
        logical_size: u64,
        file_count: u32,
        mtime: u32,
        kind: NodeKind,
        category: u8,
        cleanable: bool,
    ) -> io::Result<u32> {
        let Some(parent_node) = self.tree.node(parent) else {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "invalid parent node id",
            ));
        };
        if parent_node.kind() != NodeKind::Directory {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "parent node is not a directory",
            ));
        }
        let mut node = Node::leaf(kind, Classification::DEFAULT);
        // Directory nodes receive their totals from children during finish();
        // non-directory nodes (or leaf directory buckets with direct sizes) keep theirs.
        node.alloc_size = alloc_size;
        node.logical_size = logical_size;
        node.file_count = file_count;
        node.mtime = mtime;
        node.category = category.min(9);
        node.flags = u16::from(
            (if kind == NodeKind::Directory { DIR } else { 0 })
                | (if cleanable { CLEAN } else { 0 }),
        );
        let id = self.tree.node_count();
        self.tree.push_node(name, node, parent)?;
        Ok(id)
    }

    pub fn finish(mut self) -> Tree {
        self.tree.finish();
        self.tree
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn wide_directory_finish_cancels_during_merge() -> io::Result<()> {
        let mut tree = Tree::default();
        tree.push_node(
            "root",
            Node::leaf(NodeKind::Directory, Classification::DEFAULT),
            NONE,
        )?;
        for id in 0..4096 {
            tree.push_node(
                &id.to_string(),
                Node::leaf(NodeKind::File, Classification::DEFAULT),
                0,
            )?;
        }
        let polls = std::cell::Cell::new(0);
        // Pass all node visits, child collection and local sorts, then cancel.
        assert!(!tree.finish_while(|| {
            polls.set(polls.get() + 1);
            polls.get() < 8300
        }));
        Ok(())
    }

    #[test]
    fn search_matches_all_tokens_in_the_name() {
        let tree = Tree::demo();
        assert_eq!(tree.search(0, "  CaCHE\t\nMeDIA\u{2003}", 10), [23]);
        assert_eq!(tree.search(0, "video editor", 10), [12]);
        assert!(tree.search(0, "video applications", 10).is_empty());
    }

    #[test]
    fn search_case_folds_unicode_names() -> io::Result<()> {
        let mut tree = Tree::default();
        tree.push_node(
            "Disk",
            Node::leaf(NodeKind::Directory, Classification::DEFAULT),
            NONE,
        )?;
        tree.push_node(
            "Über STRAẞE ΜΕΣΟΣ 整理",
            Node::leaf(NodeKind::File, Classification::DEFAULT),
            0,
        )?;
        assert_eq!(tree.search(0, "über strasse μεσος 整理", 10), [1]);
        Ok(())
    }

    #[test]
    fn search_keeps_the_largest_matches() {
        let tree = Tree::demo();
        assert_eq!(tree.search(0, "archive", 2), [25, 11]);
        assert_eq!(tree.search(0, "archive", usize::MAX), [25, 11, 8, 27]);
        assert_eq!(tree.search(0, "library", 1), [10]);
    }

    #[test]
    fn search_stays_in_the_requested_subtree() {
        let tree = Tree::demo();
        assert_eq!(tree.search(1, "photo", 10), [10, 28, 29]);
        assert_eq!(tree.search(10, "photo", 10), [10, 28, 29]);
        assert_eq!(tree.search(28, "photo", 10), [28]);
        assert!(tree.search(7, "photo", 10).is_empty());
        assert!(tree.search(0, "disk", 10).is_empty());
    }

    #[test]
    fn search_rejects_invalid_inputs() {
        let tree = Tree::demo();
        assert!(tree.search(0, "", 10).is_empty());
        assert!(tree.search(0, "\t \n\u{2003}", 10).is_empty());
        assert!(tree.search(0, "archive", 0).is_empty());
        assert!(tree.search(tree.node_count(), "archive", 10).is_empty());
        assert!(tree.search(u32::MAX, "archive", 10).is_empty());
        assert!(Tree::default().search(0, "archive", 10).is_empty());
    }

    #[test]
    fn demo_tree_aggregates_sorted_children_and_covers_the_palette() {
        let tree = Tree::demo();
        assert_eq!(tree.node_count(), 35);
        assert_eq!(tree.node(0).unwrap().alloc_size, 423 * GIB);
        assert_eq!(tree.node(16).unwrap().alloc_size, 24 * GIB);
        assert_eq!(
            tree.path(32).unwrap(),
            Path::new("/Disk/Developer/Build products/Build intermediates")
        );
        let mut colors = [false; 10];
        for (id, node) in tree.nodes().iter().enumerate() {
            colors[usize::from(node.category)] = true;
            let mut total = 0;
            let mut previous = node.alloc_size;
            for (_, child) in tree.children(id as u32) {
                assert_eq!(child.parent(), Some(id as u32));
                assert!(child.alloc_size <= previous);
                previous = child.alloc_size;
                total += child.alloc_size;
            }
            assert_eq!(
                total,
                if node.kind() == NodeKind::Directory {
                    node.alloc_size
                } else {
                    0
                }
            );
        }
        assert_eq!(colors, [true; 10]);
    }

    #[test]
    fn tree_builder_rolls_up_sizes_sorts_children_and_validates_parent() -> io::Result<()> {
        let mut builder = TreeBuilder::new(PathBuf::from("/Applications"), "Applications")?;
        let app_a = builder.add_node(0, "Alpha", 0, 0, 0, 100, NodeKind::Directory, 4, false)?;
        let app_b = builder.add_node(0, "Beta", 0, 0, 0, 200, NodeKind::Directory, 4, false)?;
        let bundle_a = builder.add_node(
            app_a,
            "Alpha.app",
            100,
            120,
            1,
            100,
            NodeKind::File,
            4,
            false,
        )?;
        let _cache_a =
            builder.add_node(app_a, "Caches", 50, 50, 1, 100, NodeKind::File, 2, true)?;
        let _bundle_b = builder.add_node(
            app_b,
            "Beta.app",
            400,
            400,
            1,
            200,
            NodeKind::File,
            4,
            false,
        )?;
        assert!(
            builder
                .add_node(bundle_a, "Bad", 1, 1, 1, 0, NodeKind::File, 0, false)
                .is_err()
        );
        assert!(
            builder
                .add_node(999, "Bad", 1, 1, 1, 0, NodeKind::File, 0, false)
                .is_err()
        );

        let tree = builder.finish();
        assert_eq!(tree.node_count(), 6);
        assert_eq!(tree.node(0).unwrap().alloc_size, 550);
        assert_eq!(tree.node(0).unwrap().file_count, 3);
        let top: Vec<_> = tree.children(0).map(|(id, _)| id).collect();
        assert_eq!(top, [app_b, app_a]);
        assert_eq!(tree.node(app_a).unwrap().alloc_size, 150);
        assert_eq!(tree.node(app_b).unwrap().alloc_size, 400);
        Ok(())
    }
}
