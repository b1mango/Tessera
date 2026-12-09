use std::{
    io,
    path::PathBuf,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
        mpsc,
    },
    thread::{self, JoinHandle},
    time::Duration,
};

use crate::Tree;

use super::{Output, ScanError, ScanOptions, lock, scan_inner};

const INTERVAL: Duration = Duration::from_millis(100);

#[repr(u8)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum ScanState {
    #[default]
    Running = 0,
    Complete = 1,
    Cancelled = 2,
    Failed = 3,
}

#[derive(Clone, Default)]
pub struct ScanProgress {
    pub state: ScanState,
    pub generation: u64,
    pub files: u64,
    pub dirs: u64,
    pub alloc_bytes: u64,
    pub snapshot: Option<Arc<Tree>>,
    pub error: Option<Arc<str>>,
}

#[derive(Default)]
pub(super) struct Shared {
    pub(super) cancelled: AtomicBool,
    progress: Mutex<ScanProgress>,
}

impl Shared {
    pub(super) fn is_cancelled(&self) -> bool {
        self.cancelled.load(Ordering::Relaxed)
    }
}

pub struct ScanSession {
    shared: Arc<Shared>,
    worker: Option<JoinHandle<()>>,
}

impl ScanSession {
    pub fn poll(&self) -> ScanProgress {
        lock(&self.shared.progress).clone()
    }
    pub fn cancel(&self) {
        self.shared.cancelled.store(true, Ordering::Relaxed);
    }
}

impl Drop for ScanSession {
    fn drop(&mut self) {
        self.cancel();
        if let Some(worker) = self.worker.take() {
            // Dropping the handle synchronizes with the worker and any publisher.
            let _ = worker.join();
        }
    }
}

pub fn start_scan(path: impl Into<PathBuf>, options: ScanOptions) -> io::Result<ScanSession> {
    let path = path.into();
    let shared = Arc::new(Shared::default());
    let background = Arc::clone(&shared);
    let worker = thread::Builder::new()
        .name("tessera-scan".into())
        .spawn(move || {
            let result = scan_inner(&path, options, Some(&background));
            let mut progress = lock(&background.progress);
            progress.generation += 1;
            match result {
                Ok(result) => {
                    progress.state = ScanState::Complete;
                    progress.files = result.stats.files;
                    progress.dirs = result.stats.dirs;
                    progress.alloc_bytes = result.stats.alloc_bytes;
                    progress.snapshot = Some(Arc::new(result.tree));
                }
                Err(ScanError::Cancelled) => progress.state = ScanState::Cancelled,
                Err(error) => {
                    progress.state = ScanState::Failed;
                    progress.error = Some(error.to_string().into());
                }
            }
        })?;
    Ok(ScanSession {
        shared,
        worker: Some(worker),
    })
}

pub(super) fn during_scan(shared: &Shared, output: &Mutex<Output>, traverse: impl FnOnce()) {
    thread::scope(|scope| {
        let (done, interval) = mpsc::channel::<()>();
        scope.spawn(move || {
            let mut last_count = 0;
            let mut published = None::<std::time::Instant>;
            let mut cost = Duration::ZERO;
            while interval.recv_timeout(INTERVAL) == Err(mpsc::RecvTimeoutError::Timeout)
                && !shared.is_cancelled()
            {
                let started;
                let mut tree = {
                    let output = lock(output);
                    let count = output.tree.node_count();
                    {
                        let mut p = lock(&shared.progress);
                        p.files = output.stats.files;
                        p.dirs = output.stats.dirs;
                        p.alloc_bytes = output.stats.alloc_bytes;
                    }
                    let floor = if count > 200_000 {
                        Duration::from_millis(1500)
                    } else {
                        Duration::from_millis(250)
                    };
                    if count == last_count
                        || count > 500_000
                        || output.error.is_some()
                        || published.is_some_and(|p| p.elapsed() < floor.max(cost * 4))
                    {
                        continue;
                    }
                    last_count = count;
                    started = std::time::Instant::now();
                    output.tree.clone()
                };
                tree.incomplete = true;
                tree.metadata.event_id = 0;
                if !tree.finish_while(|| !shared.is_cancelled()) {
                    break;
                }
                let mut progress = lock(&shared.progress);
                progress.generation += 1;
                progress.snapshot = Some(Arc::new(tree));
                cost = started.elapsed();
                published = Some(std::time::Instant::now());
            }
        });
        traverse();
        drop(done);
    });
}

#[cfg(test)]
mod tests {
    use super::super::ScanStats;
    use super::*;
    use crate::{Node, NodeKind, cache, classify::Classification, tree::NONE};
    use std::{fs, time::Instant};

    fn wait_for(mut predicate: impl FnMut() -> bool) {
        let deadline = Instant::now() + Duration::from_secs(4);
        while !predicate() {
            assert!(
                Instant::now() < deadline,
                "timed out waiting for scan publication"
            );
            thread::sleep(Duration::from_millis(5));
        }
    }

    #[test]
    fn publishes_independent_partial_snapshots_until_cancelled() {
        let shared = Shared::default();
        let mut tree = Tree::default();
        tree.push_node(
            "root",
            Node::leaf(NodeKind::Directory, Classification::DEFAULT),
            NONE,
        )
        .unwrap();
        let output = Mutex::new(Output {
            tree,
            stats: ScanStats {
                dirs: 1,
                ..ScanStats::default()
            },
            error: None,
        });
        during_scan(&shared, &output, || {
            wait_for(|| lock(&shared.progress).generation == 1);
            let first = lock(&shared.progress).snapshot.clone().unwrap();
            {
                let mut output = lock(&output);
                let mut node = Node::leaf(NodeKind::File, Classification::DEFAULT);
                node.alloc_size = 4096;
                output.tree.push_node("file", node, 0).unwrap();
                output.stats.files = 1;
                output.stats.alloc_bytes = 4096;
            }
            wait_for(|| lock(&shared.progress).generation == 2);
            let progress = lock(&shared.progress).clone();
            assert_eq!(first.node_count(), 1);
            assert_eq!(first.node(0).unwrap().alloc_size, 0);
            assert_eq!(progress.state, ScanState::Running);
            assert_eq!(progress.files, 1);
            let second = progress.snapshot.unwrap();
            assert_eq!(second.node_count(), 2);
            assert_eq!(second.node(0).unwrap().alloc_size, 4096);
            assert!(second.incomplete);
            shared.cancelled.store(true, Ordering::Relaxed);
        });
    }

    #[test]
    fn background_scan_completes_and_reports_failures() {
        let temp = tempfile::tempdir().unwrap();
        fs::write(temp.path().join("sample"), [1; 1024]).unwrap();
        let session = start_scan(temp.path(), ScanOptions::default()).unwrap();
        wait_for(|| session.poll().state != ScanState::Running);
        let progress = session.poll();
        assert_eq!(progress.state, ScanState::Complete);
        let tree = progress.snapshot.unwrap();
        drop(session);
        assert!(!tree.incomplete);
        assert_eq!(tree.node_count(), 2);
        cache::save(&tree, temp.path().join("snapshot")).unwrap();
        let session = start_scan(temp.path().join("missing"), ScanOptions::default()).unwrap();
        wait_for(|| session.poll().state != ScanState::Running);
        assert_eq!(session.poll().state, ScanState::Failed);
        assert!(session.poll().error.is_some());
    }

    #[test]
    fn scan_inner_observes_cancellation_before_traversal() {
        let temp = tempfile::tempdir().unwrap();
        let shared = Shared::default();
        shared.cancelled.store(true, Ordering::Relaxed);
        assert!(matches!(
            scan_inner(temp.path(), ScanOptions::default(), Some(&shared)),
            Err(ScanError::Cancelled)
        ));
    }
}
