use crate::{TS_RECT_FLAG_CLEANABLE, TS_RECT_FLAG_DIR};

const NONE: u32 = u32::MAX;
const GIB: u64 = 1 << 30;
const DIR: u8 = TS_RECT_FLAG_DIR;
const CLEAN: u8 = TS_RECT_FLAG_CLEANABLE;

/// A read-only snapshot with stable node IDs.
pub struct Tree {
    nodes: Vec<Node>,
}

pub(crate) struct Node {
    pub alloc_size: u64,
    pub color: u8,
    pub flags: u8,
    first_child: u32,
    next_sibling: u32,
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

impl Tree {
    pub fn demo() -> Self {
        let mut nodes: Vec<_> = DEMO
            .iter()
            .map(|&(_, gib, color, flags)| Node {
                alloc_size: gib * GIB,
                color,
                flags,
                first_child: NONE,
                next_sibling: NONE,
            })
            .collect();

        // Visit leaves before parents and prepend children to preserve order.
        for (id, &(parent, ..)) in DEMO.iter().enumerate().skip(1).rev() {
            let parent = parent as usize;
            nodes[id].next_sibling = nodes[parent].first_child;
            nodes[parent].first_child = id as u32;
            nodes[parent].alloc_size += nodes[id].alloc_size;
        }
        Self { nodes }
    }

    pub fn node_count(&self) -> u32 {
        self.nodes.len() as u32
    }

    pub(crate) fn node(&self, id: u32) -> Option<&Node> {
        self.nodes.get(id as usize)
    }

    pub(crate) fn children(&self, node: &Node) -> impl Iterator<Item = (u32, &Node)> {
        let mut next = node.first_child;
        std::iter::from_fn(move || {
            let id = next;
            let child = self.node(id)?;
            next = child.next_sibling;
            Some((id, child))
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn demo_tree_aggregates_sorted_children_and_covers_the_palette() {
        let tree = Tree::demo();
        assert_eq!(tree.node_count(), 35);
        assert_eq!(tree.node(0).unwrap().alloc_size, 423 * GIB);
        assert_eq!(tree.node(16).unwrap().alloc_size, 24 * GIB);
        assert_eq!(tree.node(16).unwrap().flags, DIR | CLEAN);

        let mut colors = [false; 10];
        for node in &tree.nodes {
            colors[usize::from(node.color)] = true;
            let mut total = 0;
            let mut previous = node.alloc_size;
            for (_, child) in tree.children(node) {
                assert!(child.alloc_size <= previous);
                previous = child.alloc_size;
                total += child.alloc_size;
            }
            if node.flags & DIR != 0 {
                assert_eq!(total, node.alloc_size);
                assert!(total > 0);
            } else {
                assert_eq!(total, 0);
            }
        }
        assert_eq!(colors, [true; 10]);
    }
}
