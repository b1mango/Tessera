use crate::{LayoutError, TS_RECT_FLAG_AGGREGATE, TS_RECT_FLAG_DIR, Tree, TsRect, tree::NONE};

#[derive(Clone, Copy, Debug)]
pub struct LayoutOptions {
    /// Zero allows every level that fits the viewport.
    pub max_depth: u16,
    pub min_size_pt: f32,
}

impl Default for LayoutOptions {
    fn default() -> Self {
        Self {
            max_depth: 0,
            min_size_pt: 4.0,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Aggregate {
    pub count: u32,
    pub alloc_size: u64,
    pub parent: u32,
}

/// Owns the rectangle buffer independently of the tree snapshot.
pub struct Layout {
    rects: Vec<TsRect>,
    aggregates: Vec<(usize, Aggregate)>,
}

#[derive(Clone, Copy)]
struct Bounds {
    left: f64,
    top: f64,
    right: f64,
    bottom: f64,
}

impl Bounds {
    fn width(self) -> f64 {
        self.right - self.left
    }
    fn height(self) -> f64 {
        self.bottom - self.top
    }
    fn min_side(self) -> f64 {
        self.width().min(self.height())
    }

    fn rect(self, node: u32, depth: u16, color: u8, flags: u8) -> Option<TsRect> {
        let x = self.left as f32;
        let y = self.top as f32;
        let w = extent(x, self.right as f32);
        let h = extent(y, self.bottom as f32);
        (w > 0.0 && h > 0.0).then_some(TsRect {
            x,
            y,
            w,
            h,
            node,
            depth,
            color,
            flags,
        })
    }

    fn inner(rect: TsRect) -> Self {
        let (x, y, w, h) = (
            f64::from(rect.x),
            f64::from(rect.y),
            f64::from(rect.w),
            f64::from(rect.h),
        );
        let pad = 3.0_f64.min(w * 0.04).min(h * 0.04);
        let title = 18.0_f64.min(h * 0.25).min(w * 0.30);
        Self {
            left: x + pad,
            right: x + w - pad,
            top: y + title,
            bottom: y + h - pad,
        }
    }

    fn split(self, fraction: f64) -> (Self, Self) {
        let fraction = fraction.clamp(0.0, 1.0);
        if self.width() >= self.height() {
            let edge = self.left + self.width() * fraction;
            (
                Self {
                    right: edge,
                    ..self
                },
                Self { left: edge, ..self },
            )
        } else {
            let edge = self.top + self.height() * fraction;
            (
                Self {
                    bottom: edge,
                    ..self
                },
                Self { top: edge, ..self },
            )
        }
    }
}

fn extent(start: f32, end: f32) -> f32 {
    let span = end - start;
    if f64::from(start) + f64::from(span) > f64::from(end) {
        span.next_down()
    } else {
        span
    }
}

struct Item {
    node: u32,
    depth: u16,
    bounds: Bounds,
    aggregate: Option<Aggregate>,
}

impl Layout {
    /// Compute a Squarified treemap with the original API's unmerged output.
    pub fn compute(tree: &Tree, root: u32, width: f32, height: f32) -> Result<Self, LayoutError> {
        Self::compute_with_options(
            tree,
            root,
            width,
            height,
            LayoutOptions {
                min_size_pt: 0.0,
                ..LayoutOptions::default()
            },
        )
    }

    pub fn compute_with_options(
        tree: &Tree,
        root: u32,
        width: f32,
        height: f32,
        options: LayoutOptions,
    ) -> Result<Self, LayoutError> {
        if !(width.is_finite() && height.is_finite() && width > 0.0 && height > 0.0) {
            return Err(LayoutError::InvalidCanvas);
        }
        if !options.min_size_pt.is_finite() || options.min_size_pt < 0.0 {
            return Err(LayoutError::InvalidMinSize);
        }
        tree.node(root).ok_or(LayoutError::InvalidRoot(root))?;
        let bounds = Bounds {
            left: 0.0,
            top: 0.0,
            right: width.into(),
            bottom: height.into(),
        };
        let mut layout = Self {
            rects: Vec::new(),
            aggregates: Vec::new(),
        };
        let mut stack = vec![Item {
            node: root,
            depth: 0,
            bounds,
            aggregate: None,
        }];
        while let Some(item) = stack.pop() {
            if let Some(aggregate) = item.aggregate {
                if let Some(rect) = item
                    .bounds
                    .rect(NONE, item.depth, 9, TS_RECT_FLAG_AGGREGATE)
                {
                    layout.aggregates.push((layout.rects.len(), aggregate));
                    layout.rects.push(rect);
                }
                continue;
            }
            let Some(node) = tree.node(item.node) else {
                continue;
            };
            let Some(rect) =
                item.bounds
                    .rect(item.node, item.depth, node.category, node.flags as u8)
            else {
                continue;
            };
            layout.rects.push(rect);
            if node.flags & u16::from(TS_RECT_FLAG_DIR) == 0
                || item.depth == u16::MAX
                || (options.max_depth != 0 && item.depth >= options.max_depth)
            {
                continue;
            }
            let base = stack.len();
            append_children(
                tree,
                &mut stack,
                item.node,
                item.depth + 1,
                Bounds::inner(rect),
                options.min_size_pt.into(),
            );
            stack[base..].reverse();
        }
        Ok(layout)
    }

    pub fn rects(&self) -> &[TsRect] {
        &self.rects
    }
    pub fn aggregate(&self, index: usize) -> Option<Aggregate> {
        self.aggregates
            .binary_search_by_key(&index, |&(index, _)| index)
            .ok()
            .map(|index| self.aggregates[index].1)
    }
    pub fn aggregate_count(&self, index: usize) -> u32 {
        self.aggregate(index).map_or(0, |item| item.count)
    }
}

fn append_children(
    tree: &Tree,
    stack: &mut Vec<Item>,
    parent: u32,
    depth: u16,
    mut bounds: Bounds,
    min: f64,
) {
    let (count, bytes) = tree
        .children(parent)
        .fold((0u32, 0u128), |(count, bytes), (_, node)| {
            (count + 1, bytes + u128::from(node.alloc_size))
        });
    if count == 0 || bounds.min_side() <= 0.0 {
        return;
    }
    let equal_weights = bytes == 0;
    let weight = |bytes| if equal_weights { 1.0 } else { bytes as f64 };
    let mut remaining = if equal_weights {
        f64::from(count)
    } else {
        bytes as f64
    };
    let mut remaining_bytes = bytes;
    let mut count = count;
    let mut children = tree.children(parent).peekable();
    let mut row = Vec::new();
    while let Some(&(_, first)) = children.peek() {
        // Bruls: add descending weights while the worst aspect ratio improves.
        let side = bounds.min_side();
        let scale = bounds.width() * bounds.height() / remaining;
        let largest = weight(first.alloc_size);
        if largest == 0.0 || side <= 0.0 || (min > 0.0 && largest * scale <= min * min) {
            push_aggregate(stack, parent, depth, bounds, count, remaining_bytes, min);
            break;
        }
        row.clear();
        let mut sum = 0.0;
        let mut row_bytes = 0u128;
        let mut worst = f64::INFINITY;
        while let Some(&(id, node)) = children.peek() {
            let candidate = weight(node.alloc_size);
            if candidate == 0.0 || (min > 0.0 && candidate * scale <= min * min) {
                break;
            }
            let next_sum = sum + candidate;
            let square = (next_sum * scale).powi(2);
            let short_square = side * side;
            let ratio = (short_square * largest * scale / square)
                .max(square / (short_square * candidate * scale));
            if !row.is_empty() && ratio > worst {
                break;
            }
            row.push((id, candidate));
            sum = next_sum;
            row_bytes += u128::from(node.alloc_size);
            worst = ratio;
            children.next();
        }
        let (strip, rest) = bounds.split(sum / remaining);
        let across = bounds.width() < bounds.height();
        let axis = if across {
            strip.width()
        } else {
            strip.height()
        };
        let start = if across { strip.left } else { strip.top };
        let mut used = 0.0;
        let mut previous = start;
        for &(id, weight) in &row {
            used += weight;
            let edge = start + axis * (used / sum).min(1.0);
            let bounds = if across {
                Bounds {
                    left: previous,
                    right: edge,
                    ..strip
                }
            } else {
                Bounds {
                    top: previous,
                    bottom: edge,
                    ..strip
                }
            };
            stack.push(Item {
                node: id,
                depth,
                bounds,
                aggregate: None,
            });
            previous = edge;
        }
        count -= row.len() as u32;
        remaining_bytes -= row_bytes;
        remaining = if equal_weights {
            f64::from(count)
        } else {
            remaining_bytes as f64
        };
        bounds = rest;
    }
}

fn push_aggregate(
    stack: &mut Vec<Item>,
    parent: u32,
    depth: u16,
    bounds: Bounds,
    count: u32,
    bytes: u128,
    min: f64,
) {
    if min > 0.0 && count > 0 {
        stack.push(Item {
            node: NONE,
            depth,
            bounds,
            aggregate: Some(Aggregate {
                count,
                alloc_size: bytes.min(u128::from(u64::MAX)) as u64,
                parent,
            }),
        });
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
                assert!(rect.x >= 0.0 && rect.y >= 0.0 && rect.w > 0.0 && rect.h > 0.0);
                assert!(f64::from(rect.x) + f64::from(rect.w) <= f64::from(width));
                assert!(f64::from(rect.y) + f64::from(rect.h) <= f64::from(height));
            }
            if width >= 480.0 {
                assert_eq!(rects.len(), 35);
            }
        }
    }

    #[test]
    fn subtree_resets_depth_and_squarifies_in_both_axes() {
        let tree = Tree::demo();
        let layout = Layout::compute(&tree, 3, 800.0, 800.0).unwrap();
        let rects = layout.rects();
        assert_eq!(
            rects.iter().map(|r| (r.node, r.depth)).collect::<Vec<_>>(),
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
        assert_eq!(rects[1].x, rects[2].x);
        assert!(rects[2].y > rects[1].y);
        assert!(rects[3].y >= rects[2].y + 18.0);
        assert!(rects[3].x > rects[2].x);
        assert_eq!(
            Layout::compute(&tree, 15, 400.0, 300.0)
                .unwrap()
                .rects()
                .len(),
            1
        );
    }

    #[test]
    fn tiny_siblings_are_merged_with_counts_and_bytes_and_depth_is_bounded() {
        let tree = Tree::synthetic(20_000);
        let root = 1;
        let layout =
            Layout::compute_with_options(&tree, root, 20.0, 20.0, LayoutOptions::default())
                .unwrap();
        assert_eq!(layout.rects().len(), 2);
        assert_eq!(layout.rects()[1].flags, TS_RECT_FLAG_AGGREGATE);
        assert_eq!(
            layout.aggregate(1),
            Some(Aggregate {
                parent: root,
                count: tree.children(root).count() as u32,
                alloc_size: tree.node(root).unwrap().alloc_size
            })
        );
        let layout = Layout::compute_with_options(
            &Tree::demo(),
            0,
            960.0,
            640.0,
            LayoutOptions {
                max_depth: 1,
                ..LayoutOptions::default()
            },
        )
        .unwrap();
        assert_eq!(layout.rects().len(), 9);
        assert!(layout.rects().iter().all(|rect| rect.depth <= 1));
    }
}
