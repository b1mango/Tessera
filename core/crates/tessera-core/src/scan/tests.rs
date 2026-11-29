use std::{
    fs::File,
    io::Write,
    sync::atomic::{AtomicU64, Ordering},
    time::SystemTime,
};

use super::*;

struct Fixture(PathBuf);

impl Fixture {
    fn new() -> Self {
        static ID: AtomicU64 = AtomicU64::new(0);
        #[cfg(unix)]
        let base = Path::new("/tmp");
        #[cfg(not(unix))]
        let base = std::env::temp_dir();
        let path = base.join(format!(
            "tessera-scan-{}-{}-{}",
            std::process::id(),
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos(),
            ID.fetch_add(1, Ordering::Relaxed)
        ));
        fs::create_dir(&path).unwrap();
        Self(path)
    }

    fn scan(&self, private: bool) -> ScanResult {
        scan(
            &self.0,
            ScanOptions {
                threads: Some(2),
                use_private_size: private,
                ..ScanOptions::default()
            },
        )
        .unwrap()
    }

    #[cfg(unix)]
    fn write_mib(&self) -> PathBuf {
        let path = self.0.join("original");
        let mut file = File::create(&path).unwrap();
        let block = [42; 8192];
        for _ in 0..128 {
            file.write_all(&block).unwrap();
        }
        file.sync_all().unwrap();
        path
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

#[cfg(unix)]
#[test]
fn hardlinks_count_the_allocation_and_logical_size_once() {
    use std::os::unix::fs::MetadataExt;

    let fixture = Fixture::new();
    let original = fixture.write_mib();
    let sub = fixture.0.join("sub");
    fs::create_dir(&sub).unwrap();
    fs::hard_link(&original, fixture.0.join("second")).unwrap();
    fs::hard_link(&original, sub.join("third")).unwrap();
    let result = fixture.scan(false);
    assert_eq!(result.stats.files, 3);
    assert_eq!(result.stats.hardlink_deduped, 2);
    assert_eq!(result.stats.logical_bytes, 1 << 20);
    assert_eq!(
        result
            .tree
            .nodes()
            .iter()
            .filter(|node| node.flags & HARDLINK_DUPLICATE != 0)
            .count(),
        2
    );
    let file_alloc: u64 = result
        .tree
        .nodes()
        .iter()
        .filter(|node| node.kind() == NodeKind::File)
        .map(|node| node.alloc_size)
        .sum();
    assert_eq!(file_alloc, fs::metadata(original).unwrap().blocks() * 512);
}

#[cfg(target_os = "macos")]
#[test]
fn apfs_full_clones_keep_allocation_and_have_zero_private_size() {
    use std::process::Command;

    let fixture = Fixture::new();
    if !macos::volume(&fixture.0).unwrap().1 {
        eprintln!("Skipping clone test: /tmp is not APFS");
        return;
    }
    let original = fixture.write_mib();
    let baseline = fixture.scan(true);
    assert_eq!(
        baseline.stats.private_bytes,
        Some(baseline.stats.alloc_bytes)
    );
    assert!(
        Command::new("/bin/cp")
            .arg("-c")
            .arg(&original)
            .arg(fixture.0.join("clone"))
            .status()
            .unwrap()
            .success()
    );
    let off = fixture.scan(false);
    let on = fixture.scan(true);
    assert_eq!(off.stats.logical_bytes, 2 << 20);
    assert_eq!(off.stats.alloc_bytes, on.stats.alloc_bytes);
    assert_eq!(off.stats.private_bytes, None);
    assert_eq!(
        on.stats.private_bytes,
        Some(on.stats.alloc_bytes - (2 << 20))
    );
    assert_eq!(on.stats.private_size_fallbacks, 0);
    assert_eq!(
        on.tree
            .nodes()
            .iter()
            .filter(|node| node.flags & CLONE != 0)
            .count(),
        2
    );
}

#[cfg(unix)]
#[test]
fn permission_denied_directory_is_a_flagged_leaf() {
    use std::os::unix::fs::PermissionsExt;

    let fixture = Fixture::new();
    let locked = fixture.0.join("locked");
    fs::create_dir(&locked).unwrap();
    File::create(locked.join("hidden")).unwrap();
    let original = fs::metadata(&locked).unwrap().permissions();
    fs::set_permissions(&locked, fs::Permissions::from_mode(0o000)).unwrap();
    let can_read = fs::read_dir(&locked).is_ok();
    let result = scan(
        &fixture.0,
        ScanOptions {
            threads: Some(2),
            ..ScanOptions::default()
        },
    );
    fs::set_permissions(&locked, original).unwrap();
    if can_read {
        eprintln!("Skipping permission assertions: this process can read mode 000 directories");
        return;
    }
    let result = result.unwrap();
    assert_eq!(result.stats.permission_denied_dirs, 1);
    assert_eq!(result.stats.nodes, 2);
    let (id, node) = result.tree.children(0).next().unwrap();
    assert_ne!(node.flags & NO_PERMISSION, 0);
    assert_eq!(result.tree.children(id).count(), 0);
}

#[cfg(unix)]
#[test]
fn directory_symlink_does_not_recurse() {
    let fixture = Fixture::new();
    let dir = fixture.0.join("a");
    fs::create_dir(&dir).unwrap();
    std::os::unix::fs::symlink("..", dir.join("loop")).unwrap();
    let result = fixture.scan(false);
    assert_eq!(result.stats.nodes, 3);
    assert_eq!(result.stats.dirs, 2);
    assert_eq!(result.stats.symlinks, 1);
    let (dir, _) = result.tree.children(0).next().unwrap();
    let (link, node) = result.tree.children(dir).next().unwrap();
    assert_eq!(node.kind(), NodeKind::Symlink);
    assert_eq!(result.tree.children(link).count(), 0);
}

#[test]
fn nodes_fit_the_memory_budget_and_children_are_sorted() {
    assert!(size_of::<ScannedNode>() <= 48);
    let fixture = Fixture::new();
    let dir = fixture.0.join("目录");
    fs::create_dir(&dir).unwrap();
    File::create(dir.join("large"))
        .unwrap()
        .write_all(&[1; 8192])
        .unwrap();
    File::create(fixture.0.join("empty")).unwrap();
    let result = fixture.scan(false);
    let children: Vec<_> = result.tree.children(ScannedTree::ROOT).collect();
    assert_eq!(children.len(), 2);
    assert_eq!(result.tree.name(children[0].0), Some("目录"));
    assert_eq!(children[0].1.parent(), Some(0));
    assert_eq!(children[0].1.logical_size, 8192);
    assert_eq!(children[0].1.file_count, 1);
    assert!(children[0].1.alloc_size > children[1].1.alloc_size);
    assert_eq!(result.tree.nodes()[0].file_count, 2);
}
