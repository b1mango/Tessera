use crate::{LayoutError, TS_RECT_FLAG_DIR, Tree, TsRect, tree::Node};

/// Owns the rectangle buffer independently of the tree snapshot.
pub struct Layout {
    rects: Vec<TsRect>,
}

#[derive(Clone, Copy)]
struct Bounds {
    left: f64,
    top: f64,
    right: f64,
    bottom: f64,
}

impl Layout {
    /// Compute a slice-and-dice treemap in parent-first order.
    pub fn compute(tree: &Tree, root: u32, width: f32, height: f32) -> Result<Self, LayoutError> {
        if !(width.is_finite() && height.is_finite() && width > 0.0 && height > 0.0) {
            return Err(LayoutError::InvalidCanvas);
        }
        let node = tree.node(root).ok_or(LayoutError::InvalidRoot(root))?;
        let bounds = Bounds {
            left: 0.0,
            top: 0.0,
            right: f64::from(width),
            bottom: f64::from(height),
        };
        let mut rects = Vec::new();
        place(tree, &mut rects, root, node, 0, bounds);
        Ok(Self { rects })
    }

    pub fn rects(&self) -> &[TsRect] {
        &self.rects
    }
}

fn extent(start: f32, end: f32) -> f32 {
    let span = end - start;
    // Width and height round independently of position at the FFI boundary.
    if f64::from(start) + f64::from(span) > f64::from(end) {
        span.next_down()
    } else {
        span
    }
}

fn place(tree: &Tree, rects: &mut Vec<TsRect>, id: u32, node: &Node, depth: u16, bounds: Bounds) {
    let x = bounds.left as f32;
    let y = bounds.top as f32;
    let w = extent(x, bounds.right as f32);
    let h = extent(y, bounds.bottom as f32);
    if w <= 0.0 || h <= 0.0 {
        return;
    }
    rects.push(TsRect {
        x,
        y,
        w,
        h,
        node: id,
        depth,
        color: node.color,
        flags: node.flags,
    });
    if node.flags & TS_RECT_FLAG_DIR == 0 {
        return;
    }

    // Leave a header and gutters. Scale them down in narrow directories.
    let width = f64::from(w);
    let height = f64::from(h);
    let x = f64::from(x);
    let y = f64::from(y);
    let gutter = 3.0_f64.min(width * 0.04).min(height * 0.04);
    let title = 18.0_f64.min(height * 0.25);
    let inner = Bounds {
        left: x + gutter,
        right: x + width - gutter,
        top: y + title,
        bottom: y + height - gutter,
    };

    let across = width >= height;
    let (start, end) = if across {
        (inner.left, inner.right)
    } else {
        (inner.top, inner.bottom)
    };
    let mut offset = start;
    let mut used = 0;
    for (child_id, child) in tree.children(node) {
        used += child.alloc_size;
        let fraction = used as f64 / node.alloc_size as f64;
        let edge = start + (end - start) * fraction;
        let child_bounds = if across {
            Bounds {
                left: offset,
                right: edge,
                ..inner
            }
        } else {
            Bounds {
                top: offset,
                bottom: edge,
                ..inner
            }
        };
        place(tree, rects, child_id, child, depth + 1, child_bounds);
        offset = edge;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn demo_rects_are_positive_and_inside_the_canvas() {
        let tree = Tree::demo();
        for (width, height) in [
            (1280.5, 760.25),
            (480.0, 900.0),
            (0.25, 0.125),
            (f32::MAX, f32::MAX),
            (f32::from_bits(1), f32::from_bits(1)),
        ] {
            let layout = Layout::compute(&tree, 0, width, height).unwrap();
            let rects = layout.rects();
            assert_eq!((rects[0].w, rects[0].h), (width, height));
            for rect in rects {
                assert!(rect.x >= 0.0 && rect.y >= 0.0);
                assert!(rect.w > 0.0 && rect.h > 0.0);
                assert!(f64::from(rect.x) + f64::from(rect.w) <= f64::from(width));
                assert!(f64::from(rect.y) + f64::from(rect.h) <= f64::from(height));
            }
            if width >= 480.0 {
                assert_eq!(rects.len(), tree.node_count() as usize);
            }
        }
    }

    #[test]
    fn subtree_layout_resets_depth_and_leaves_room_for_titles() {
        let tree = Tree::demo();
        let layout = Layout::compute(&tree, 3, 960.0, 640.0).unwrap();
        let rects = layout.rects();
        let ids: Vec<_> = rects.iter().map(|rect| (rect.node, rect.depth)).collect();
        assert_eq!(
            ids,
            [
                (3, 0),
                (15, 1),
                (16, 1),
                (30, 2),
                (31, 2),
                (32, 2),
                (17, 1),
                (33, 2),
                (34, 2)
            ]
        );
        assert_eq!(rects[1].y, 18.0);
        assert!((rects[1].w / 954.0 - 30.0 / 66.0).abs() < 1e-6);
        assert!(rects[1].x + rects[1].w <= rects[2].x);
        assert!(rects[3].y >= rects[2].y + 18.0);
        assert!(rects[3].x > rects[2].x);

        let leaf = Layout::compute(&tree, 15, 400.0, 300.0).unwrap();
        assert_eq!(leaf.rects().len(), 1);
        assert_eq!(leaf.rects()[0].node, 15);
    }
}
