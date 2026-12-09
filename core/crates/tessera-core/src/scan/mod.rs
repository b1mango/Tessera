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

#[cfg(target_os = "macos")]
pub(crate) use macos::SF_DATALESS;
pub(crate) use platform::{
    configure_background_thread, disable_file_cache, files_share_all_physical_extents,
    first_physical_offset, inspect_regular_file, open_regular, opened_identity,
};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct FileIdentityInfo {
    pub dev: u64,
    pub ino: u64,
    pub nlink: u64,
    pub logical_size: u64,
    pub alloc_size: u64,
    pub modified: std::time::SystemTime,
}

#[cfg(unix)]
fn unix_identity(meta: &std::fs::Metadata) -> io::Result<Option<FileIdentityInfo>> {
    use std::os::unix::fs::MetadataExt;
    #[cfg(target_os = "macos")]
    if std::os::macos::fs::MetadataExt::st_flags(meta) & macos::SF_DATALESS != 0 {
        return Ok(None);
    }
    if !meta.is_file() {
        return Ok(None);
    }
    Ok(Some(FileIdentityInfo {
        dev: meta.dev(),
        ino: meta.ino(),
        nlink: meta.nlink(),
        logical_size: meta.len(),
        alloc_size: meta.blocks().saturating_mul(512),
        modified: meta.modified()?,
    }))
}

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
    sync::{
        Mutex, MutexGuard,
        atomic::{AtomicBool, Ordering},
    },
    time::{Instant, UNIX_EPOCH},
};

use rayon::{ScopeFifo, ThreadPoolBuilder};
use thiserror::Error;

mod session;
pub use session::{ScanProgress, ScanSession, ScanState, start_scan};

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
    #[error("scan cancelled")]
    Cancelled,
}

impl ScanError {
    pub(crate) fn at(path: &Path, source: io::Error) -> Self {
        Self::Io {
            path: path.into(),
            source,
        }
    }
}

pub use crate::tree::{
    CLONE, DATALESS, HARDLINK_DUPLICATE, NO_PERMISSION, Node as ScannedNode, NodeKind,
    Tree as ScannedTree,
};
use crate::{
    classify::{Classification, classify, classify_root},
    tree::{HAS_HARDLINKS, Node},
    watch,
};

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
    fn node(self, classification: Classification) -> Node {
        let mut node = Node::leaf(self.kind, classification);
        node.alloc_size = self.alloc;
        node.logical_size = self.logical;
        node.flags |= self.flags;
        node.mtime = self.mtime;
        node
    }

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
    classification: Classification,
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
        self.tree.names_lossy = false;
        self.dirs.clear();
        self.stats = ScanStats::default();
    }

    fn add(
        &mut self,
        job: &DirJob,
        name: &OsStr,
        mut entry: Entry,
        cx: &Context,
    ) -> io::Result<()> {
        let display_name = name.to_string_lossy();
        self.tree.names_lossy |= name.to_str().is_none();
        let classification = classify(
            &job.path,
            &display_name,
            entry.kind == NodeKind::Directory,
            job.classification,
        );
        if entry.kind == NodeKind::File {
            if entry.nlink > 1 {
                entry.flags |= HAS_HARDLINKS;
            }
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
                        path: job.path.join(name),
                        classification,
                        dev: entry.dev,
                    });
                }
            }
            NodeKind::File => self.stats.files += 1,
            NodeKind::Symlink => self.stats.symlinks += 1,
            NodeKind::Other => {}
        }
        self.stats.alloc_bytes = self.stats.alloc_bytes.saturating_add(entry.alloc);
        self.tree.add(&display_name, entry.node(classification))
    }
}

struct Context<'a> {
    options: ScanOptions,
    platform: platform::Scanner,
    hardlinks: Hardlinks,
    output: Mutex<Output>,
    cancelled: Option<&'a AtomicBool>,
}

impl Context<'_> {
    fn is_cancelled(&self) -> bool {
        self.cancelled
            .is_some_and(|cancelled| cancelled.load(Ordering::Relaxed))
    }
}

struct Output {
    tree: ScannedTree,
    stats: ScanStats,
    error: Option<ScanError>,
}

thread_local! {
    static BATCH: RefCell<Batch> = RefCell::new(Batch::default());
}

fn scan_dir<'scope>(scope: &ScopeFifo<'scope>, cx: &'scope Context<'_>, job: DirJob) {
    if cx.is_cancelled() {
        return;
    }
    BATCH.with_borrow_mut(|batch| {
        batch.reset();
        let result = cx.platform.read_dir(&job, batch, cx);
        let mut output = lock(&cx.output);
        if output.error.is_some() || cx.is_cancelled() {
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
            Some(first) => first,
            None => {
                output.error = Some(ScanError::TreeTooLarge);
                return;
            }
        };
        let stats = &mut output.stats;
        stats.alloc_bytes = stats.alloc_bytes.saturating_add(batch.stats.alloc_bytes);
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
    scan_inner(path.as_ref(), options, None)
}

fn scan_inner(
    path: &Path,
    options: ScanOptions,
    session: Option<&session::Shared>,
) -> Result<ScanResult, ScanError> {
    scan_with_cancel(path, options, session.map(|s| &s.cancelled), session)
}

pub(crate) fn scan_cancellable(
    path: &Path,
    options: ScanOptions,
    cancelled: &AtomicBool,
) -> Result<ScanResult, ScanError> {
    scan_with_cancel(path, options, Some(cancelled), None)
}

fn scan_with_cancel(
    path: &Path,
    options: ScanOptions,
    cancelled: Option<&AtomicBool>,
    session: Option<&session::Shared>,
) -> Result<ScanResult, ScanError> {
    let start = Instant::now();
    if options.threads == Some(0) {
        return Err(ScanError::InvalidThreadCount);
    }
    let path = fs::canonicalize(path).map_err(|err| ScanError::at(path, err))?;
    if cancelled.is_some_and(|c| c.load(Ordering::Relaxed)) {
        return Err(ScanError::Cancelled);
    }
    let snapshot_meta = crate::cache::SnapshotMetadata {
        event_id: watch::current_event_id().unwrap_or(0),
        volume_uuid: volume_uuid(&path).unwrap_or([0; 16]),
        scanned_at: crate::cache::timestamp(),
    };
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
            alloc_bytes: entry.alloc,
            private_bytes: options.use_private_size.then_some(entry.alloc),
            ..ScanStats::default()
        },
        error: None,
    };
    let name = path
        .file_name()
        .unwrap_or(path.as_os_str())
        .to_string_lossy();
    let classification = classify_root(&path);
    output.tree.root = path.clone();
    output.tree.metadata = snapshot_meta;
    output.tree.names_lossy = path.to_str().is_none();
    output
        .tree
        .add(&name, entry.node(classification))
        .map_err(|err| ScanError::at(&path, err))?;
    if entry.flags & DATALESS != 0 {
        output.stats.skipped_dataless_dirs = 1;
    } else {
        let cx = Context {
            options,
            platform,
            hardlinks: Hardlinks::default(),
            output: Mutex::new(output),
            cancelled,
        };
        let pool = ThreadPoolBuilder::new()
            .num_threads(options.threads.unwrap_or_else(default_threads))
            .build()?;
        let traverse = || {
            pool.scope_fifo(|scope| {
                scan_dir(
                    scope,
                    &cx,
                    DirJob {
                        id: 0,
                        path,
                        dev: entry.dev,
                        classification,
                    },
                );
            })
        };
        if let Some(session) = session {
            session::during_scan(session, &cx.output, traverse);
        } else {
            traverse();
        }
        drop(pool);
        output = cx
            .output
            .into_inner()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
    }
    if cancelled.is_some_and(|c| c.load(Ordering::Relaxed)) {
        return Err(ScanError::Cancelled);
    }
    if let Some(error) = output.error {
        return Err(error);
    }
    let Output {
        mut tree,
        mut stats,
        ..
    } = output;
    if !tree.finish_while(|| !cancelled.is_some_and(|c| c.load(Ordering::Relaxed))) {
        return Err(ScanError::Cancelled);
    }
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

/// Current volume UUID when exposed by the platform.
pub fn volume_uuid(path: &Path) -> Option<[u8; 16]> {
    #[cfg(target_os = "macos")]
    {
        macos::volume_uuid(path).ok()
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = path;
        None
    }
}
