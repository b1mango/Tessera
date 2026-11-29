use std::{
    error::Error,
    path::Path,
    time::{Duration, Instant},
};

use tessera_core::{
    Layout, LayoutOptions, Tree, cache,
    scan::{ScanOptions, process_footprint_bytes, scan},
};

const CACHE_LIMIT: Duration = Duration::from_millis(500);
const FOOTPRINT_LIMIT: u64 = 400_000_000;
const LARGE_NODE_COUNT: u32 = 2_000_000;

pub fn run(root: &Path) -> Result<(), Box<dyn Error>> {
    let temp = tempfile::tempdir()?;
    let options = ScanOptions::default();
    let result = scan(root, options)?;
    println!(
        "verify-m2: {} ({} nodes)",
        result.tree.root_path().display(),
        result.tree.node_count()
    );
    verify_cache(result.tree, &temp.path().join("real.tsnap"), false)?;
    #[cfg(target_os = "macos")]
    verify_fsevents(temp.path(), options)?;
    #[cfg(not(target_os = "macos"))]
    println!("FSEvents and phys_footprint unavailable on this platform");
    verify_cache(
        Tree::synthetic(LARGE_NODE_COUNT),
        &temp.path().join("large.tsnap"),
        true,
    )?;
    println!("verify-m2 OK");
    Ok(())
}

fn verify_cache(tree: Tree, path: &Path, large: bool) -> Result<(), Box<dyn Error>> {
    let layout = |tree: &Tree| {
        Layout::compute_with_options(tree, Tree::ROOT, 1280.0, 720.0, LayoutOptions::default())
    };
    let started = Instant::now();
    cache::save(&tree, path)?;
    let save = started.elapsed();
    let expected_layout = layout(&tree)?;
    let count = tree.node_count();
    // Drop the reference tree for a one-snapshot footprint measurement. Rebuild
    // the synthetic fixture after measuring for an exact comparison including IDs.
    let original = if large {
        drop(tree);
        None
    } else {
        Some(tree)
    };
    let started = Instant::now();
    let loaded = cache::load_cold(path)?;
    let load = started.elapsed();
    let actual_layout = layout(&loaded)?;
    let first_layout = started.elapsed();
    let footprint = process_footprint_bytes();
    let original = original.unwrap_or_else(|| Tree::synthetic(count));
    if loaded.nodes() != original.nodes()
        || !loaded.same_contents(&original)
        || loaded.metadata() != original.metadata()
        || actual_layout.rects() != expected_layout.rects()
        || (0..actual_layout.rects().len())
            .any(|id| actual_layout.aggregate(id) != expected_layout.aggregate(id))
    {
        return Err("cache changed tree contents or layout".into());
    }
    println!(
        "  Cache ({count} nodes): save {:.2} ms, cold load {:.2} ms, load + first layout {:.2} ms, phys_footprint={}, tree + layout identical",
        save.as_secs_f64() * 1000.0,
        load.as_secs_f64() * 1000.0,
        first_layout.as_secs_f64() * 1000.0,
        footprint.map_or_else(
            || "unavailable".to_owned(),
            |bytes| format!("{:.2} MB ({bytes} B)", bytes as f64 / 1_000_000.0)
        )
    );
    if first_layout > CACHE_LIMIT || save > CACHE_LIMIT {
        return Err(format!("cache exceeded the 500 ms budget ({count} nodes)").into());
    }
    if large && footprint.is_some_and(|bytes| bytes > FOOTPRINT_LIMIT) {
        return Err("2-million-node snapshot exceeded the 400 MB physical footprint budget".into());
    }
    #[cfg(target_os = "macos")]
    if large && footprint.is_none() {
        return Err("could not measure macOS phys_footprint".into());
    }
    Ok(())
}

#[cfg(target_os = "macos")]
fn verify_fsevents(temp: &Path, options: ScanOptions) -> Result<(), Box<dyn Error>> {
    use std::{fs, thread};
    use tessera_core::watch::{ChangeSet, Watcher};

    fn wait_for_changes(watcher: &Watcher) -> Result<ChangeSet, Box<dyn Error>> {
        let deadline = Instant::now() + Duration::from_secs(5);
        while Instant::now() < deadline {
            let changes = watcher.poll(true);
            if changes.history_done && !changes.is_empty() {
                return Ok(changes);
            }
            thread::sleep(Duration::from_millis(25));
        }
        Err("timed out waiting for real FSEvents".into())
    }

    let root = temp.join("watched");
    let changed = root.join("nested").join("changed");
    let untouched = root.join("untouched");
    fs::create_dir_all(&changed)?;
    fs::create_dir(&untouched)?;
    fs::write(changed.join("modify.txt"), [1; 128])?;
    fs::write(changed.join("delete.txt"), [2; 256])?;
    fs::write(untouched.join("keep.txt"), [3; 1024])?;
    let primer = scan(&root, options)?.tree;
    // Finish processing the fixture's directory creation before taking the checkpoint.
    let primer_watcher = Watcher::start(primer.root_path(), primer.metadata().event_id)?;
    let deadline = Instant::now() + Duration::from_secs(5);
    while !primer_watcher.poll(true).history_done {
        if Instant::now() >= deadline {
            return Err("FSEvents history replay did not finish".into());
        }
        thread::sleep(Duration::from_millis(25));
    }
    let base = scan(&root, options)?.tree;
    drop(primer_watcher);
    if base.metadata().event_id == 0 || base.metadata().volume_uuid == [0; 16] {
        return Err("fixture scan did not record an FSEvents checkpoint and volume UUID".into());
    }
    let snapshot = temp.join("replay.tsnap");
    cache::save(&base, &snapshot)?;
    let delivery = Watcher::start(base.root_path(), base.metadata().event_id)?;
    fs::write(changed.join("modify.txt"), [4; 8192])?;
    fs::remove_file(changed.join("delete.txt"))?;
    fs::write(changed.join("new.rs"), [5; 4096])?;
    // Wait for daemon delivery before replaying from the on-disk checkpoint.
    let _ = wait_for_changes(&delivery)?;
    drop(delivery);
    let base = cache::load(&snapshot)?;
    let replay = Watcher::start(base.root_path(), base.metadata().event_id)?;
    let changes = wait_for_changes(&replay)?;
    let started = Instant::now();
    let refreshed = base.refresh(&changes, options)?;
    let refresh = started.elapsed();
    let started = Instant::now();
    let full = scan(&root, options)?.tree;
    let full_time = started.elapsed();
    if refreshed.full_rescan
        || refreshed.rescanned_subtrees == 0
        || !refreshed.tree.same_contents(&full)
    {
        return Err(format!("replayed FSEvents differ from full scan or refreshed too much: {changes:?}, full_rescan={}", refreshed.full_rescan).into());
    }
    println!(
        "  FSEvents replay: {} events, {} refreshed subtree(s), {:.2} ms incremental vs {:.2} ms full, identical",
        changes.changes.len(),
        refreshed.rescanned_subtrees,
        refresh.as_secs_f64() * 1000.0,
        full_time.as_secs_f64() * 1000.0
    );
    fs::write(changed.join("new.rs"), [6; 16_384])?;
    let changes = wait_for_changes(&replay)?;
    let live = refreshed.tree.refresh(&changes, options)?;
    if live.full_rescan || !live.tree.same_contents(&scan(&root, options)?.tree) {
        return Err("live FSEvents refresh differs from full scan".into());
    }
    println!(
        "  FSEvents live: {} events, {} refreshed subtree(s), identical",
        changes.changes.len(),
        live.rescanned_subtrees
    );
    Ok(())
}
