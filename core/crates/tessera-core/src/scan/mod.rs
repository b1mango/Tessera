//! Read-only directory scans. The result is a flat, immutable snapshot.

#[cfg(not(target_os = "macos"))]
mod generic;
#[cfg(not(target_os = "macos"))]
use generic as platform;
#[cfg(target_os = "macos")]
#[allow(unsafe_code)]
mod macos;
#[cfg(target_os = "macos")]
use macos as platform;

#[cfg(test)]
mod tests;

use std::{
    cell::RefCell,
    collections::{HashSet, hash_map::RandomState},
    ffi::OsStr,
    fs::{self, Metadata},
    hash::BuildHasher,
    io,
    mem::size_of,
    path::{Path, PathBuf},
    sync::{Mutex, MutexGuard},
    time::{Instant, UNIX_EPOCH},
};

use rayon::{ScopeFifo, ThreadPoolBuilder};
use thiserror::Error;

const NONE: u32 = u32::MAX;

#[derive(Clone, Copy, Debug)]
pub struct ScanOptions {
    pub threads: Option<usize>,
    pub use_private_size: bool,
    pub follow_root_firmlinks: bool,
}

impl Default for ScanOptions {
    fn default() -> Self {
        Self {
            threads: None,
            use_private_size: false,
            follow_root_firmlinks: true,
        }
    }
}

#[derive(Clone, Debug, Default)]
pub struct ScanStats {
    pub nodes: u64,
    pub dirs: u64,
    pub files: u64,
    pub symlinks: u64,
    pub dataless_files: u64,
    pub hardlink_deduped: u64,
    pub permission_denied_dirs: u64,
    pub alloc_bytes: u64,
    pub logical_bytes: u64,
    /// File private sizes with per-file allocation fallback. `None` when disabled.
    pub private_bytes: Option<u64>,
    /// Regular allocated files whose private size was absent or unconfirmed.
    pub private_size_fallbacks: u64,
    pub followed_firmlinks: u64,
    pub skipped_mounts: u64,
    pub skipped_dataless_dirs: u64,
    /// Entries that disappeared or could not be classified during the scan.
    pub skipped_entries: u64,
    pub elapsed_ms: f64,
    /// Node and string payload length, excluding allocator slack and process overhead.
    pub bytes_per_node: f64,
}

pub struct ScanResult {
    pub tree: ScannedTree,
    pub stats: ScanStats,
}

#[derive(Debug, Error)]
pub enum ScanError {
    #[error("scan failed at {path:?}: {source}")]
    Io { path: PathBuf, source: io::Error },
    #[error("thread count must be positive")]
    InvalidThreadCount,
    #[error("could not start scan workers: {0}")]
    Workers(#[from] rayon::ThreadPoolBuildError),
    #[error("scan exceeds the node or name pool index limit")]
    TreeTooLarge,
}

impl ScanError {
    fn at(path: &Path, source: io::Error) -> Self {
        Self::Io {
            path: path.into(),
            source,
        }
    }
}

#[repr(u8)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum NodeKind {
    Directory,
    File,
    Symlink,
    Other,
}

pub const NO_PERMISSION: u16 = 1 << 0;
pub const DATALESS: u16 = 1 << 1;
pub const HARDLINK_DUPLICATE: u16 = 1 << 2;
pub const CLONE: u16 = 1 << 3;

#[derive(Clone, Copy, Debug)]
#[repr(C)]
pub struct ScannedNode {
    pub alloc_size: u64,
    pub logical_size: u64,
    parent: u32,
    first_child: u32,
    next_sibling: u32,
    name_offset: u32,
    pub file_count: u32,
    pub mtime: u32,
    name_len: u16,
    pub flags: u16,
    pub kind: NodeKind,
}

const _: () = assert!(size_of::<ScannedNode>() <= 48);

impl ScannedNode {
    pub fn parent(&self) -> Option<u32> {
        (self.parent != NONE).then_some(self.parent)
    }
}

#[derive(Default)]
pub struct ScannedTree {
    nodes: Vec<ScannedNode>,
    names: String,
}

impl ScannedTree {
    pub const ROOT: u32 = 0;

    pub fn nodes(&self) -> &[ScannedNode] {
        &self.nodes
    }

    pub fn node(&self, id: u32) -> Option<&ScannedNode> {
        self.nodes.get(id as usize)
    }

    pub fn name(&self, id: u32) -> Option<&str> {
        let node = self.node(id)?;
        let start = node.name_offset as usize;
        self.names.get(start..start + usize::from(node.name_len))
    }

    pub fn children(&self, id: u32) -> impl Iterator<Item = (u32, &ScannedNode)> {
        let mut next = self.node(id).map_or(NONE, |node| node.first_child);
        std::iter::from_fn(move || {
            let id = next;
            let child = self.node(id)?;
            next = child.next_sibling;
            Some((id, child))
        })
    }

    fn add(&mut self, name: &str, entry: Entry) -> io::Result<()> {
        let name_offset = u32::try_from(self.names.len()).map_err(io::Error::other)?;
        let name_len = u16::try_from(name.len()).map_err(io::Error::other)?;
        self.names.push_str(name);
        self.nodes.push(ScannedNode {
            alloc_size: entry.alloc,
            logical_size: entry.logical,
            parent: NONE,
            first_child: NONE,
            next_sibling: NONE,
            name_offset,
            file_count: u32::from(entry.kind == NodeKind::File),
            mtime: entry.mtime,
            name_len,
            flags: entry.flags,
            kind: entry.kind,
        });
        Ok(())
    }

    fn append_children(&mut self, parent: u32, batch: &ScannedTree) -> Result<u32, ScanError> {
        let first = self.nodes.len();
        let end = first
            .checked_add(batch.nodes.len())
            .ok_or(ScanError::TreeTooLarge)?;
        if end > NONE as usize {
            return Err(ScanError::TreeTooLarge);
        }
        let name_base = self.names.len();
        if name_base.saturating_add(batch.names.len()) > u32::MAX as usize {
            return Err(ScanError::TreeTooLarge);
        }
        self.names.push_str(&batch.names);
        self.nodes.extend(
            batch
                .nodes
                .iter()
                .enumerate()
                .map(|(i, &node)| ScannedNode {
                    parent,
                    name_offset: node.name_offset + name_base as u32,
                    next_sibling: if first + i + 1 == end {
                        NONE
                    } else {
                        (first + i + 1) as u32
                    },
                    ..node
                }),
        );
        if first < end {
            self.nodes[parent as usize].first_child = first as u32;
        }
        Ok(first as u32)
    }

    fn finish(&mut self) {
        // Parents always precede children, even when workers interleave batches.
        let mut children = Vec::new();
        for id in (0..self.nodes.len()).rev() {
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
            children.extend(
                self.children(id as u32)
                    .map(|(id, node)| (id, node.alloc_size)),
            );
            children.sort_unstable_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
            self.nodes[id].first_child = children[0].0;
            for pair in children.windows(2) {
                self.nodes[pair[0].0 as usize].next_sibling = pair[1].0;
            }
            if let Some(&(last, _)) = children.last() {
                self.nodes[last as usize].next_sibling = NONE;
            }
        }
    }
}

#[derive(Clone, Copy)]
struct Entry {
    kind: NodeKind,
    dev: u64,
    inode: u64,
    nlink: u32,
    alloc: u64,
    logical: u64,
    private: Option<u64>,
    flags: u16,
    mtime: u32,
}

impl Entry {
    fn from_metadata(meta: &Metadata) -> Self {
        let file_type = meta.file_type();
        let kind = if file_type.is_symlink() {
            NodeKind::Symlink
        } else if file_type.is_dir() {
            NodeKind::Directory
        } else if file_type.is_file() {
            NodeKind::File
        } else {
            NodeKind::Other
        };
        let logical = if matches!(kind, NodeKind::File | NodeKind::Symlink) {
            meta.len()
        } else {
            0
        };
        let mtime = meta
            .modified()
            .ok()
            .and_then(|time| time.duration_since(UNIX_EPOCH).ok())
            .map_or(0, |time| time.as_secs().min(u64::from(u32::MAX)) as u32);
        #[cfg(unix)]
        let (dev, inode, nlink, alloc) = {
            use std::os::unix::fs::MetadataExt;
            (
                meta.dev(),
                meta.ino(),
                meta.nlink().min(u64::from(u32::MAX)) as u32,
                meta.blocks().saturating_mul(512),
            )
        };
        #[cfg(not(unix))]
        let (dev, inode, nlink, alloc) = (0, 0, 1, logical);
        #[cfg(target_os = "macos")]
        let flags = {
            use std::os::macos::fs::MetadataExt;
            if meta.st_flags() & macos::SF_DATALESS != 0 {
                DATALESS
            } else {
                0
            }
        };
        #[cfg(not(target_os = "macos"))]
        let flags = 0;
        Self {
            kind,
            dev,
            inode,
            nlink,
            alloc,
            logical,
            private: None,
            flags,
            mtime,
        }
    }
}

#[derive(Default)]
struct Hardlinks {
    shards: [Mutex<HashSet<(u64, u64)>>; 32],
    hasher: RandomState,
}

impl Hardlinks {
    fn first(&self, key: (u64, u64)) -> bool {
        let shard = self.hasher.hash_one(key) as usize % self.shards.len();
        lock(&self.shards[shard]).insert(key)
    }
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
}

struct DirJob {
    id: u32,
    path: PathBuf,
    dev: u64,
}

#[derive(Default)]
struct Batch {
    tree: ScannedTree,
    dirs: Vec<DirJob>,
    stats: ScanStats,
}

impl Batch {
    fn reset(&mut self) {
        self.tree.nodes.clear();
        self.tree.names.clear();
        self.dirs.clear();
        self.stats = ScanStats::default();
    }

    fn add(
        &mut self,
        parent: &Path,
        name: &OsStr,
        mut entry: Entry,
        cx: &Context,
    ) -> io::Result<()> {
        if entry.kind == NodeKind::File {
            if entry.flags & DATALESS != 0 {
                self.stats.dataless_files += 1;
            }
            if entry.nlink > 1 && !cx.hardlinks.first((entry.dev, entry.inode)) {
                self.stats.hardlink_deduped += 1;
                entry.flags |= HARDLINK_DUPLICATE;
                entry.alloc = 0;
                entry.logical = 0;
                entry.private = Some(0);
            }
        }
        if entry.flags & DATALESS != 0 {
            entry.alloc = 0;
            entry.private = Some(0);
        }
        if cx.options.use_private_size {
            if entry.kind == NodeKind::File && entry.alloc != 0 && entry.private.is_none() {
                self.stats.private_size_fallbacks += 1;
            }
            let total = self.stats.private_bytes.get_or_insert(0);
            *total = total.saturating_add(entry.private.unwrap_or(entry.alloc));
        }
        match entry.kind {
            NodeKind::Directory => {
                self.stats.dirs += 1;
                if entry.flags & NO_PERMISSION != 0 {
                    self.stats.permission_denied_dirs += 1;
                } else if entry.flags & DATALESS != 0 {
                    self.stats.skipped_dataless_dirs += 1;
                } else {
                    let id = u32::try_from(self.tree.nodes.len()).map_err(io::Error::other)?;
                    self.dirs.push(DirJob {
                        id,
                        path: parent.join(name),
                        dev: entry.dev,
                    });
                }
            }
            NodeKind::File => self.stats.files += 1,
            NodeKind::Symlink => self.stats.symlinks += 1,
            NodeKind::Other => {}
        }
        self.tree.add(&name.to_string_lossy(), entry)
    }
}

struct Context {
    options: ScanOptions,
    platform: platform::Scanner,
    hardlinks: Hardlinks,
    output: Mutex<Output>,
}

struct Output {
    tree: ScannedTree,
    stats: ScanStats,
    error: Option<ScanError>,
}

thread_local! {
    static BATCH: RefCell<Batch> = RefCell::new(Batch::default());
}

fn scan_dir<'scope>(scope: &ScopeFifo<'scope>, cx: &'scope Context, job: DirJob) {
    BATCH.with_borrow_mut(|batch| {
        batch.reset();
        let result = cx.platform.read_dir(&job, batch, cx);
        let mut output = lock(&cx.output);
        if output.error.is_some() {
            return;
        }
        if let Err(err) = result {
            match err.kind() {
                io::ErrorKind::PermissionDenied => {
                    output.tree.nodes[job.id as usize].flags |= NO_PERMISSION;
                    output.stats.permission_denied_dirs += 1;
                }
                io::ErrorKind::NotFound | io::ErrorKind::NotADirectory
                    if job.id != ScannedTree::ROOT =>
                {
                    output.stats.skipped_entries += 1;
                }
                _ => {
                    output.error = Some(ScanError::at(&job.path, err));
                    return;
                }
            }
        }
        let first = match output.tree.append_children(job.id, &batch.tree) {
            Ok(first) => first,
            Err(err) => {
                output.error = Some(err);
                return;
            }
        };
        let stats = &mut output.stats;
        stats.dirs += batch.stats.dirs;
        stats.files += batch.stats.files;
        stats.symlinks += batch.stats.symlinks;
        stats.dataless_files += batch.stats.dataless_files;
        stats.hardlink_deduped += batch.stats.hardlink_deduped;
        stats.permission_denied_dirs += batch.stats.permission_denied_dirs;
        stats.followed_firmlinks += batch.stats.followed_firmlinks;
        stats.skipped_mounts += batch.stats.skipped_mounts;
        stats.skipped_dataless_dirs += batch.stats.skipped_dataless_dirs;
        stats.skipped_entries += batch.stats.skipped_entries;
        stats.private_size_fallbacks += batch.stats.private_size_fallbacks;
        if let Some(total) = &mut stats.private_bytes {
            *total = total.saturating_add(batch.stats.private_bytes.unwrap_or(0));
        }
        drop(output);
        for mut child in batch.dirs.drain(..) {
            child.id += first;
            scope.spawn_fifo(move |scope| scan_dir(scope, cx, child));
        }
    });
}

/// The default worker count for the current machine.
pub fn default_threads() -> usize {
    #[cfg(target_os = "macos")]
    if let Some(cores) = macos::performance_cores() {
        return cores;
    }
    std::thread::available_parallelism().map_or(1, usize::from)
}

/// Scan a directory. Directory symlinks are recorded as leaves.
pub fn scan(path: impl AsRef<Path>, options: ScanOptions) -> Result<ScanResult, ScanError> {
    let start = Instant::now();
    let path = path.as_ref();
    if options.threads == Some(0) {
        return Err(ScanError::InvalidThreadCount);
    }
    let path = fs::canonicalize(path).map_err(|err| ScanError::at(path, err))?;
    let meta = fs::symlink_metadata(&path).map_err(|err| ScanError::at(&path, err))?;
    if !meta.is_dir() {
        return Err(ScanError::at(&path, io::ErrorKind::NotADirectory.into()));
    }
    let mut entry = Entry::from_metadata(&meta);
    let platform = platform::Scanner::new(&path, &mut entry, options)
        .map_err(|err| ScanError::at(&path, err))?;
    let mut output = Output {
        tree: ScannedTree::default(),
        stats: ScanStats {
            dirs: 1,
            private_bytes: options.use_private_size.then_some(entry.alloc),
            ..ScanStats::default()
        },
        error: None,
    };
    let name = path
        .file_name()
        .unwrap_or(path.as_os_str())
        .to_string_lossy();
    output
        .tree
        .add(&name, entry)
        .map_err(|err| ScanError::at(&path, err))?;
    if entry.flags & DATALESS != 0 {
        output.stats.skipped_dataless_dirs = 1;
    } else {
        let cx = Context {
            options,
            platform,
            hardlinks: Hardlinks::default(),
            output: Mutex::new(output),
        };
        let pool = ThreadPoolBuilder::new()
            .num_threads(options.threads.unwrap_or_else(default_threads))
            .build()?;
        pool.scope_fifo(|scope| {
            scan_dir(
                scope,
                &cx,
                DirJob {
                    id: 0,
                    path,
                    dev: entry.dev,
                },
            )
        });
        drop(pool);
        output = cx
            .output
            .into_inner()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
    }
    if let Some(error) = output.error {
        return Err(error);
    }
    let Output {
        mut tree,
        mut stats,
        ..
    } = output;
    tree.finish();
    stats.nodes = tree.nodes.len() as u64;
    stats.alloc_bytes = tree.nodes[0].alloc_size;
    stats.logical_bytes = tree.nodes[0].logical_size;
    stats.bytes_per_node = (tree.nodes.len() * size_of::<ScannedNode>() + tree.names.len()) as f64
        / stats.nodes as f64;
    stats.elapsed_ms = start.elapsed().as_secs_f64() * 1_000.0;
    Ok(ScanResult { tree, stats })
}

/// Current process physical footprint on macOS, in bytes.
pub fn process_footprint_bytes() -> Option<u64> {
    #[cfg(target_os = "macos")]
    return macos::process_footprint_bytes();
    #[cfg(not(target_os = "macos"))]
    None
}
