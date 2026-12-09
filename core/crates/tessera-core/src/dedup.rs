//! Read-only duplicate audit. Each report owns its paths and describes a single completed run.
use crate::{
    NodeKind, Tree,
    classify::Category,
    clean,
    scan::{self, FileIdentityInfo},
    tree::{DATALESS, HARDLINK_DUPLICATE, NO_PERMISSION},
};
use rayon::prelude::*;
use std::{
    cmp::Reverse,
    collections::{HashMap, HashSet},
    io::{self, Read, Seek, SeekFrom},
    path::{Path, PathBuf},
    sync::{
        Arc, Mutex, MutexGuard,
        atomic::{AtomicBool, AtomicU64, Ordering},
    },
    thread::{self, JoinHandle},
    time::{SystemTime, UNIX_EPOCH},
};
use thiserror::Error;

pub struct DedupOptions {
    pub min_file_bytes: u64,
    pub max_groups: usize,
    pub excluded_paths: Vec<String>,
}
impl Default for DedupOptions {
    fn default() -> Self {
        Self {
            min_file_bytes: 1 << 20,
            max_groups: 500,
            excluded_paths: vec![],
        }
    }
}
#[repr(u8)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum DedupState {
    #[default]
    Running,
    Complete,
    Cancelled,
    Failed,
}
#[repr(u8)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum DedupStage {
    #[default]
    Filtering,
    Grouping,
    CloneCheck,
    Sampling,
    Hashing,
    Done,
}
#[derive(Clone, Copy, Debug, Default)]
pub struct DedupProgress {
    pub state: DedupState,
    pub stage: DedupStage,
    /// Stage-local work units; reset together when the stage changes.
    pub candidates_total: u64,
    pub candidates_processed: u64,
    /// Planned full-hash bytes and bytes actually hashed (a stale file can be skipped).
    pub bytes_total: u64,
    pub bytes_processed: u64,
    pub groups_found: u64,
    pub reclaimable_bytes: u64,
    pub ignored_clone_count: u64,
    pub ignored_clone_bytes: u64,
    pub ignored_hardlink_count: u64,
}
#[derive(Debug)]
pub struct DedupEntry {
    pub(crate) shared_blocks: bool,
    pub path: PathBuf,
    pub node_id: u32,
    pub(crate) identity: FileIdentityInfo,
}
#[derive(Debug)]
pub struct DedupGroup {
    pub entries: Vec<DedupEntry>,
    pub reclaimable_bytes: u64,
    pub recommended_keep_index: usize,
    pub digest: blake3::Hash,
}
#[derive(Debug)]
pub struct DedupReport {
    pub groups: Vec<DedupGroup>,
    pub summary: DedupProgress,
}
#[derive(Debug, Error)]
pub enum DedupError {
    #[error("deduplication cancelled")]
    Cancelled,
    #[error(
        "a complete, lossless snapshot with an absolute root and absolute exclusions is required"
    )]
    InvalidScope,
    #[error("failed to start deduplication worker: {0}")]
    Spawn(#[from] io::Error),
}
#[derive(Default)]
struct Snapshot {
    progress: DedupProgress,
    report: Option<Arc<DedupReport>>,
    error: Option<String>,
}
#[derive(Default)]
struct Shared {
    cancelled: AtomicBool,
    candidates_processed: AtomicU64,
    bytes_processed: AtomicU64,
    snapshot: Mutex<Snapshot>,
}
impl Shared {
    fn lock(&self) -> MutexGuard<'_, Snapshot> {
        self.snapshot.lock().unwrap_or_else(|e| e.into_inner())
    }
    fn check(&self) -> Result<(), DedupError> {
        if self.cancelled.load(Ordering::Relaxed) {
            Err(DedupError::Cancelled)
        } else {
            Ok(())
        }
    }
    fn stage(&self, stage: DedupStage, total: usize, bytes_total: u64) {
        let mut s = self.lock();
        s.progress.stage = stage;
        s.progress.candidates_total = total as u64;
        s.progress.bytes_total = bytes_total;
        self.candidates_processed.store(0, Ordering::Relaxed);
        self.bytes_processed.store(0, Ordering::Relaxed);
    }
    fn progress(&self, mut p: DedupProgress) -> DedupProgress {
        p.candidates_processed = self.candidates_processed.load(Ordering::Relaxed);
        p.bytes_processed = self.bytes_processed.load(Ordering::Relaxed);
        p
    }
    fn processed(&self) {
        self.candidates_processed.fetch_add(1, Ordering::Relaxed);
    }
}
pub struct DedupSession {
    shared: Arc<Shared>,
    worker: Option<JoinHandle<()>>,
}
impl DedupSession {
    pub fn start(tree: Arc<Tree>, options: DedupOptions) -> Result<Self, DedupError> {
        let shared = Arc::new(Shared::default());
        let bg = Arc::clone(&shared);
        let worker = thread::Builder::new()
            .name("tessera-dedup".into())
            .spawn(move || {
                scan::configure_background_thread();
                let result = analyze(&tree, &options, &bg);
                let mut s = bg.lock();
                s.progress = bg.progress(s.progress);
                s.progress.stage = DedupStage::Done;
                match result {
                    Ok(groups) if !bg.cancelled.load(Ordering::Relaxed) => {
                        s.progress.state = DedupState::Complete;
                        s.progress.groups_found = groups.len() as u64;
                        s.progress.reclaimable_bytes = groups
                            .iter()
                            .map(|g| g.reclaimable_bytes)
                            .fold(0, u64::saturating_add);
                        s.report = Some(Arc::new(DedupReport {
                            groups,
                            summary: s.progress,
                        }));
                    }
                    Ok(_) | Err(DedupError::Cancelled) => s.progress.state = DedupState::Cancelled,
                    Err(err) => {
                        s.progress.state = DedupState::Failed;
                        s.error = Some(err.to_string());
                    }
                }
            })?;
        Ok(Self {
            shared,
            worker: Some(worker),
        })
    }
    pub fn poll(&self) -> (DedupProgress, Option<Arc<DedupReport>>) {
        let s = self.shared.lock();
        (self.shared.progress(s.progress), s.report.clone())
    }
    pub fn error(&self) -> Option<String> {
        self.shared.lock().error.clone()
    }
    pub fn cancel(&self) {
        self.shared.cancelled.store(true, Ordering::Relaxed);
    }
}
impl Drop for DedupSession {
    fn drop(&mut self) {
        self.cancel();
        if let Some(worker) = self.worker.take() {
            let _ = worker.join();
        }
    }
}

fn copy_marker(stem: &str) -> bool {
    let s = stem.to_lowercase();
    [" copy", " 副本", "-copy", "_copy"]
        .iter()
        .any(|end| s.ends_with(end))
        || s.strip_suffix(')')
            .and_then(|s| s.rsplit_once(" ("))
            .is_some_and(|(_, n)| {
                (1..=2).contains(&n.len())
                    && !n.starts_with('0')
                    && n.bytes().all(|b| b.is_ascii_digit())
            })
}
fn keep_key(entry: &DedupEntry) -> (bool, bool, bool, SystemTime, usize, &Path) {
    let path = entry.path.as_path();
    let transient = path.starts_with("/tmp")
        || path.starts_with("/private/tmp")
        || path
            .iter()
            .any(|p| p.eq_ignore_ascii_case("downloads") || p.eq_ignore_ascii_case("desktop"));
    (
        transient,
        copy_marker(path.file_stem().and_then(|s| s.to_str()).unwrap_or("")),
        entry.identity.modified == UNIX_EPOCH,
        entry.identity.modified,
        path.components().count(),
        path,
    )
}

type Buckets = HashMap<u64, Vec<(u32, PathBuf)>>;
fn size_buckets(
    tree: &Tree,
    options: &DedupOptions,
    shared: &Shared,
) -> Result<Buckets, DedupError> {
    let mut buckets = Buckets::new();
    if tree.incomplete
        || tree.names_lossy
        || !tree.root_path().is_absolute()
        || options
            .excluded_paths
            .iter()
            .any(|p| !Path::new(p).is_absolute())
    {
        return Err(DedupError::InvalidScope);
    }
    let excludes: Vec<_> = options
        .excluded_paths
        .iter()
        .map(|p| clean::normalized(Path::new(p)))
        .collect();
    let mut blocked = vec![false; tree.nodes().len()];
    shared.stage(DedupStage::Filtering, tree.nodes().len(), 0);
    for (id, n) in tree.nodes().iter().enumerate() {
        shared.check()?;
        shared.processed();
        // Snapshot builders append children after their parents. Never let an invalid name escape the root.
        blocked[id] = n.parent().is_some_and(|p| blocked[p as usize])
            || (id != 0
                && !tree.name(id as u32).is_some_and(|s| {
                    Path::new(s).file_name() == Some(s.as_ref()) && !s.is_empty()
                }))
            || n.flags & (DATALESS | NO_PERMISSION) != 0
            || matches!(
                Category::try_from(n.category),
                Ok(Category::System | Category::Sync)
            );
        if blocked[id] || n.kind() != NodeKind::File {
            continue;
        }
        let alias = n.flags & HARDLINK_DUPLICATE != 0;
        if !alias && (n.alloc_size == 0 || n.logical_size < options.min_file_bytes) {
            continue;
        }
        let Some(path) = tree.path(id as u32) else {
            continue;
        };
        if !clean::supplemental_allowed(&path)
            || path.iter().any(|c| c.eq_ignore_ascii_case("node_modules"))
        {
            continue;
        }
        let normal = clean::normalized(&path);
        if excludes
            .iter()
            .any(|p| normal.starts_with(p) || p.starts_with(&normal))
        {
            continue;
        }
        let size = if alias {
            // Both size fields are zeroed on snapshot aliases to avoid counting hardlinks twice.
            let Some(info) = scan::inspect_regular_file(&path).ok().flatten() else {
                continue;
            };
            if info.alloc_size == 0 || info.logical_size < options.min_file_bytes {
                continue;
            }
            info.logical_size
        } else {
            n.logical_size
        };
        buckets.entry(size).or_default().push((id as u32, path));
    }
    buckets.retain(|_, v| v.len() > 1);
    Ok(buckets)
}

fn independent_files(
    buckets: Buckets,
    shared: &Shared,
) -> Result<Vec<Vec<DedupEntry>>, DedupError> {
    shared.stage(
        DedupStage::Grouping,
        buckets.values().map(Vec::len).sum(),
        0,
    );
    let mut unique = Vec::new();
    for (size, paths) in buckets {
        let mut live = Vec::new();
        for (node_id, path) in paths {
            shared.check()?;
            shared.processed();
            if let Some(identity) = scan::inspect_regular_file(&path).ok().flatten()
                && identity.logical_size == size
                && identity.alloc_size > 0
            {
                live.push(DedupEntry {
                    shared_blocks: identity.nlink > 1,
                    node_id,
                    path,
                    identity,
                });
            }
        }
        live.sort_by(|a, b| keep_key(a).cmp(&keep_key(b)));
        let mut seen = HashSet::new();
        let before = live.len();
        live.retain(|e| seen.insert((e.identity.dev, e.identity.ino)));
        shared.lock().progress.ignored_hardlink_count += (before - live.len()) as u64;
        if live.len() > 1 {
            unique.push(live);
        }
    }
    shared.stage(DedupStage::CloneCheck, unique.iter().map(Vec::len).sum(), 0);
    let mut independent = Vec::new();
    for bucket in unique {
        let mut reps = Vec::<DedupEntry>::new();
        let mut by_extent = HashMap::<(u64, u64), Vec<usize>>::new();
        'candidate: for entry in bucket {
            shared.check()?;
            shared.processed();
            let first = match scan::first_physical_offset(&entry.path, entry.identity) {
                Ok(Some(offset)) => (entry.identity.dev, offset),
                Ok(None) => {
                    reps.push(entry);
                    continue;
                }
                Err(_) => continue,
            };
            let previous = by_extent.entry(first).or_default();
            for &index in previous.iter() {
                shared.check()?;
                let rep = &reps[index];
                match scan::files_share_all_physical_extents(
                    &rep.path,
                    &entry.path,
                    entry.identity.logical_size,
                ) {
                    Ok(true) => {
                        reps[index].shared_blocks = true;
                        let mut s = shared.lock();
                        s.progress.ignored_clone_count += 1;
                        s.progress.ignored_clone_bytes = s
                            .progress
                            .ignored_clone_bytes
                            .saturating_add(entry.identity.alloc_size);
                        continue 'candidate;
                    }
                    Ok(false) => {}
                    Err(_) => continue 'candidate,
                }
            }
            previous.push(reps.len());
            reps.push(entry);
        }
        if reps.len() > 1 {
            independent.push(reps);
        }
    }
    Ok(independent)
}

fn digest(entry: &DedupEntry, edges: bool, shared: &Shared) -> Option<blake3::Hash> {
    shared.check().ok()?;
    let mut file = scan::open_regular(&entry.path).ok()?;
    if scan::opened_identity(&file).ok()?? != entry.identity {
        return None;
    }
    let size = entry.identity.logical_size;
    let mut hash = blake3::Hasher::new();
    if edges {
        let mut buf = [0u8; 4096];
        let n = size.min(4096) as usize;
        let tail = size - n as u64;
        let middle = (size / 2).min(tail);
        let large = size >= 16 << 20;
        let offsets = [
            0,
            if large { size / 4 } else { 0 },
            middle,
            if large { (size / 4) * 3 } else { middle },
            tail,
        ];
        let mut previous = None;
        for offset in offsets {
            if previous == Some(offset) {
                continue;
            }
            previous = Some(offset);
            shared.check().ok()?;
            file.seek(SeekFrom::Start(offset)).ok()?;
            file.read_exact(&mut buf[..n]).ok()?;
            hash.update(&buf[..n]);
        }
    } else {
        let _ = scan::disable_file_cache(&file);
        let mut buf = vec![0; 256 * 1024];
        let mut remaining = size;
        while remaining > 0 {
            shared.check().ok()?;
            let n = remaining.min(buf.len() as u64) as usize;
            file.read_exact(&mut buf[..n]).ok()?;
            hash.update(&buf[..n]);
            remaining -= n as u64;
            shared
                .bytes_processed
                .fetch_add(n as u64, Ordering::Relaxed);
        }
    }
    (scan::opened_identity(&file).ok()?? == entry.identity
        && scan::inspect_regular_file(&entry.path).ok()?? == entry.identity)
        .then(|| hash.finalize())
}
pub(crate) fn verify_digest(
    path: &Path,
    dev: u64,
    ino: u64,
    size: u64,
    seconds: i64,
    nanos: u32,
    expected: &[u8; 32],
) -> bool {
    let Ok(Some(identity)) = scan::inspect_regular_file(path) else {
        return false;
    };
    let timestamp = match identity.modified.duration_since(UNIX_EPOCH) {
        Ok(d) => d.as_nanos() as i128,
        Err(e) => -(e.duration().as_nanos() as i128),
    };
    if nanos >= 1_000_000_000
        || (identity.dev, identity.ino, identity.logical_size) != (dev, ino, size)
        || timestamp != i128::from(seconds) * 1_000_000_000 + i128::from(nanos)
    {
        return false;
    }
    let entry = DedupEntry {
        path: path.into(),
        node_id: 0,
        identity,
        shared_blocks: identity.nlink > 1,
    };
    digest(&entry, false, &Shared::default())
        .is_some_and(|hash| hash == blake3::Hash::from_bytes(*expected))
}
fn dedup_threads() -> usize {
    thread::available_parallelism().map_or(1, |n| n.get().min(2))
}

fn analyze(
    tree: &Tree,
    options: &DedupOptions,
    shared: &Shared,
) -> Result<Vec<DedupGroup>, DedupError> {
    let independent = independent_files(size_buckets(tree, options, shared)?, shared)?;
    shared.check()?;
    let pool = rayon::ThreadPoolBuilder::new()
        .num_threads(dedup_threads())
        .thread_name(|i| format!("tessera-dedup-{i}"))
        .start_handler(|_| scan::configure_background_thread())
        .build()
        .map_err(io::Error::other)?;
    shared.stage(
        DedupStage::Sampling,
        independent.iter().map(Vec::len).sum(),
        0,
    );
    let entries: Vec<_> = independent.into_iter().flatten().collect();
    let sampled: Vec<_> = pool.install(|| {
        entries
            .into_par_iter()
            .filter_map(|e| {
                let hash = digest(&e, true, shared);
                shared.processed();
                hash.map(|h| ((e.identity.logical_size, h), e))
            })
            .collect()
    });
    shared.check()?;
    let mut samples = HashMap::<_, Vec<DedupEntry>>::new();
    for (key, e) in sampled {
        samples.entry(key).or_default().push(e);
    }
    let mut candidates: Vec<_> = samples
        .into_values()
        .filter(|v| v.len() > 1)
        .flatten()
        .collect();
    candidates.sort_unstable_by_key(|e| Reverse(e.identity.logical_size));
    let bytes_total = candidates
        .iter()
        .map(|e| e.identity.logical_size)
        .fold(0, u64::saturating_add);
    shared.stage(DedupStage::Hashing, candidates.len(), bytes_total);
    // Pull from the sorted iterator: splitting a slice could assign the second worker tiny files.
    let verified: Vec<_> = pool.install(|| {
        candidates
            .into_iter()
            .par_bridge()
            .filter_map(|e| {
                let hash = digest(&e, false, shared);
                shared.processed();
                hash.map(|h| (h, e))
            })
            .collect()
    });
    shared.check()?;
    let mut by_hash = HashMap::<_, Vec<DedupEntry>>::new();
    for (hash, e) in verified {
        by_hash.entry(hash).or_default().push(e);
    }
    let mut groups = Vec::new();
    for (digest, mut entries) in by_hash {
        shared.check()?;
        if entries.len() < 2 {
            continue;
        }
        entries.sort_by(|a, b| keep_key(a).cmp(&keep_key(b)));
        let reclaimable_bytes = entries
            .iter()
            .skip(1)
            .filter(|e| !e.shared_blocks)
            .map(|e| e.identity.alloc_size)
            .fold(0, u64::saturating_add);
        groups.push(DedupGroup {
            entries,
            recommended_keep_index: 0,
            digest,
            reclaimable_bytes,
        });
    }
    groups.sort_unstable_by_key(|g| (Reverse(g.reclaimable_bytes), *g.digest.as_bytes()));
    groups.truncate(options.max_groups);
    Ok(groups)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{fs, time::Duration};

    fn options() -> DedupOptions {
        DedupOptions {
            min_file_bytes: 1,
            ..Default::default()
        }
    }
    fn snapshot(dir: &Path) -> Tree {
        scan::scan(dir, scan::ScanOptions::default()).unwrap().tree
    }
    fn report(dir: &Path, opts: DedupOptions) -> Arc<DedupReport> {
        let mut session = DedupSession::start(Arc::new(snapshot(dir)), opts).unwrap();
        session.worker.take().unwrap().join().unwrap();
        let (progress, report) = session.poll();
        assert_eq!(progress.state, DedupState::Complete);
        report.unwrap()
    }
    #[test]
    fn aliases_collapse_by_live_inode() {
        let temp = tempfile::tempdir().unwrap();
        let dir = temp.path();
        fs::write(dir.join("source"), [1; 16000]).unwrap();
        fs::hard_link(dir.join("source"), dir.join("alias")).unwrap();
        let r = report(dir, options());
        assert!(r.groups.is_empty());
        assert_eq!(r.summary.ignored_hardlink_count, 1);
    }
    #[test]
    fn shared_hardlink_entry_contributes_no_reclaimable_bytes() {
        let temp = tempfile::tempdir().unwrap();
        let dir = temp.path();
        fs::write(dir.join("original"), [7; 16000]).unwrap();
        fs::write(dir.join("original copy"), [7; 16000]).unwrap();
        fs::hard_link(dir.join("original copy"), dir.join("another copy")).unwrap();
        let r = report(dir, options());
        assert_eq!(r.groups[0].entries.len(), 2);
        assert!(r.groups[0].entries[1].shared_blocks);
        assert_eq!(r.groups[0].reclaimable_bytes, 0);
    }
    #[test]
    fn sampling_collision_safety_and_smart_keep() {
        let temp = tempfile::tempdir().unwrap();
        let dir = temp.path().canonicalize().unwrap();
        let data = vec![42; 20000];
        for name in [
            "original",
            "newer",
            "name COPY",
            "Downloads/name",
            "A.app/file",
            "library.photoslibrary/file",
            ".git/file",
            "node_modules/file",
            "CloudKit/file",
            "Library/Application Support/Test/file",
            "excluded/file",
        ] {
            let path = dir.join(name);
            fs::create_dir_all(path.parent().unwrap()).unwrap();
            fs::write(&path, &data).unwrap();
            let age = if name == "newer" {
                300
            } else if name == "original" {
                200
            } else {
                100
            };
            fs::File::options()
                .write(true)
                .open(path)
                .unwrap()
                .set_modified(UNIX_EPOCH + Duration::from_secs(age))
                .unwrap();
        }
        let mut changed = data;
        changed[10000] = 0;
        fs::write(dir.join("different-middle"), changed).unwrap();
        let mut config = options();
        config
            .excluded_paths
            .push(dir.join("excluded").to_str().unwrap().to_owned());
        let r = report(&dir, config);
        assert_eq!(r.groups.len(), 1);
        let g = &r.groups[0];
        assert_eq!(g.entries.len(), 4);
        assert_eq!(r.summary.bytes_total, 4 * 20000);
        assert_eq!(r.summary.bytes_processed, r.summary.bytes_total);
        assert!(
            g.entries[g.recommended_keep_index]
                .path
                .ends_with("original")
        );
        assert_eq!(
            g.reclaimable_bytes,
            g.entries
                .iter()
                .skip(1)
                .map(|e| e.identity.alloc_size)
                .sum::<u64>()
        );
    }
    #[test]
    fn quarter_samples_reject_large_files_before_hashing() {
        let temp = tempfile::tempdir().unwrap();
        let mut data = vec![71; 16 << 20];
        let size = data.len();
        fs::write(temp.path().join("original"), &data).unwrap();
        fs::write(temp.path().join("duplicate"), &data).unwrap();
        for (name, offset) in [
            ("first-quarter", size / 4),
            ("third-quarter", (size / 4) * 3),
        ] {
            data[offset] = 72;
            fs::write(temp.path().join(name), &data).unwrap();
            data[offset] = 71;
        }
        let r = report(temp.path(), options());
        assert_eq!(r.summary.candidates_total, 2);
        assert_eq!(r.summary.bytes_total, 2 * size as u64);
        assert_eq!(r.summary.bytes_processed, r.summary.bytes_total);
        assert_eq!(r.groups.len(), 1);
    }
    #[test]
    fn smart_keep_ranking_and_markers() {
        fn entry(path: &str, mtime: u64) -> DedupEntry {
            DedupEntry {
                shared_blocks: false,
                node_id: 0,
                path: path.into(),
                identity: FileIdentityInfo {
                    dev: 0,
                    ino: 1,
                    nlink: 1,
                    logical_size: 1,
                    alloc_size: 1,
                    modified: UNIX_EPOCH + Duration::from_secs(mtime),
                },
            }
        }
        let good = entry("/users/me/Docs/file", 20);
        for other in [
            entry("/users/me/Downloads/file", 1),
            entry("/users/me/Desktop/file", 1),
            entry("/private/tmp/file", 1),
            entry("/tmp/file", 1),
            entry("/users/me/Docs/file (1)", 1),
            entry("/users/me/Docs/file", 0),
            entry("/users/me/Docs/file", 21),
            entry("/users/me/Docs/sub/file", 20),
            entry("/users/me/Docs/z", 20),
        ] {
            assert!(keep_key(&good) < keep_key(&other));
        }
        for marker in ["a COPY", "a 副本", "a (99)", "a-copy", "a_copy"] {
            assert!(copy_marker(marker));
        }
        for name in ["copywriter", "a (0)", "a (100)", "a (01)"] {
            assert!(!copy_marker(name));
        }
    }
    #[test]
    fn max_groups_retains_largest_reclaimable_group() {
        let temp = tempfile::tempdir().unwrap();
        for (name, size) in [("a", 8192), ("b", 8192), ("c", 48000), ("d", 48000)] {
            fs::write(temp.path().join(name), vec![33; size]).unwrap();
        }
        let mut opts = options();
        opts.max_groups = 1;
        let r = report(temp.path(), opts);
        assert_eq!(r.groups.len(), 1);
        assert_eq!(r.groups[0].entries[0].identity.logical_size, 48000);
    }
    #[cfg(target_os = "macos")]
    #[test]
    fn real_clones_exclude_whole_extent_clusters_only() {
        use std::io::Write;
        let temp = tempfile::tempdir().unwrap();
        let dir = temp.path().canonicalize().unwrap();
        let src = dir.join("original");
        let clone = dir.join("original copy");
        let data = vec![71; 512 * 1024];
        fs::write(&src, &data).unwrap();
        let output = std::process::Command::new("/bin/cp")
            .arg("-c")
            .arg(&src)
            .arg(&clone)
            .env("LC_ALL", "C")
            .output()
            .unwrap();
        if !output.status.success()
            && String::from_utf8_lossy(&output.stderr).contains("not supported")
        {
            return;
        }
        assert!(output.status.success(), "{:?}", output.stderr);
        let r = report(&dir, options());
        assert!(r.groups.is_empty());
        assert_eq!(r.summary.ignored_clone_count, 1);
        assert!(r.summary.ignored_clone_bytes > 0);
        fs::write(dir.join("independent"), &data).unwrap();
        let r = report(&dir, options());
        assert_eq!(r.groups.len(), 1);
        assert_eq!(r.groups[0].entries.len(), 2);
        assert!(r.groups[0].entries.iter().any(|e| e.path == src));
        assert_eq!(r.summary.ignored_clone_count, 1);
        // COW one middle block with the original bytes. Matching first/last extents alone are insufficient.
        let mut fd = fs::OpenOptions::new().write(true).open(&clone).unwrap();
        fd.seek(SeekFrom::Start(128 * 1024)).unwrap();
        fd.write_all(&[71; 4096]).unwrap();
        fd.sync_all().unwrap();
        assert!(!scan::files_share_all_physical_extents(&src, &clone, data.len() as u64).unwrap());
    }
    #[test]
    fn cancelled_work_returns_no_partial_report() {
        let tree = Arc::new(Tree::synthetic(200_000));
        let mut session = DedupSession::start(tree, options()).unwrap();
        session.cancel();
        session.worker.take().unwrap().join().unwrap();
        assert_eq!(session.poll().0.state, DedupState::Cancelled);
        assert!(session.poll().1.is_none());
    }
}
