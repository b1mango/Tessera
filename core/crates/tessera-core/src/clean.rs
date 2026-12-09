//! Read-only cleanup eligibility. Snapshot IDs remain stable for the life of the tree.
use crate::{
    NodeKind, Tree,
    classify::{Category, Rule},
    tree::{DATALESS, HARDLINK_DUPLICATE, NO_PERMISSION},
};
use serde::Deserialize;
use std::{
    cmp::Reverse,
    collections::{BinaryHeap, HashMap},
    path::{Component, Path, PathBuf},
    sync::LazyLock,
    time::{SystemTime, UNIX_EPOCH},
};

#[derive(Deserialize)]
pub struct CleanRule {
    #[serde(flatten)]
    pub base: Rule,
    pub tier: u8,
    pub anchor_siblings: Vec<String>,
    pub min_dormant_days: u32,
    pub expand_children: bool,
    pub consequence_zh: String,
    pub consequence_en: String,
}
#[derive(Deserialize)]
struct Catalog {
    version: u8,
    rules: Vec<CleanRule>,
}
pub static RULES: LazyLock<Vec<CleanRule>> = LazyLock::new(|| {
    let file: Catalog = toml::from_str(include_str!("../../../../rules/suggestions.toml"))
        .expect("bundled cleanup rules");
    assert_eq!(file.version, 2);
    file.rules
});
#[derive(Deserialize)]
struct Safety {
    names: Vec<String>,
    prefixes: Vec<String>,
    persistent: Vec<String>,
    review_only: Vec<String>,
    browser_roots: Vec<String>,
}
static SAFETY: LazyLock<Safety> = LazyLock::new(|| {
    toml::from_str(&include_str!("../../../../rules/safety-exclusions.toml").to_lowercase())
        .expect("bundled safety exclusions")
});

pub struct CleanOptions {
    pub now_unix: u32,
    pub dormant_days_override: Option<u32>,
    pub large_file_min_bytes: u64,
    pub large_file_limit: usize,
    pub excluded_paths: Vec<String>,
}
impl Default for CleanOptions {
    fn default() -> Self {
        Self {
            now_unix: SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .map_or(0, |d| d.as_secs().min(u64::from(u32::MAX)) as u32),
            dormant_days_override: None,
            large_file_min_bytes: 500 << 20,
            large_file_limit: 200,
            excluded_paths: vec![],
        }
    }
}
#[derive(Debug)]
pub struct CleanItem {
    pub node_id: u32,
    pub rule_index: usize,
    pub alloc_size: u64,
    pub dormant_days: u32,
    pub min_dormant_days: u32,
    pub anchor: Option<String>,
}
#[derive(Debug)]
pub struct LargeFileEntry {
    pub node_id: u32,
    pub alloc_size: u64,
    pub mtime: u32,
}
#[derive(Default)]
pub struct CleanPlan {
    pub items: Vec<CleanItem>,
    pub large_files: Vec<LargeFileEntry>,
    pub skipped_active_count: u64,
    pub skipped_active_bytes: u64,
}

pub(crate) fn normalized(path: &Path) -> PathBuf {
    let mut out = PathBuf::new();
    for part in path.components() {
        match part {
            Component::ParentDir => {
                out.pop();
            }
            Component::CurDir => {}
            _ => out.push(part.as_os_str().to_string_lossy().to_lowercase()),
        }
    }
    out
}
fn inside(path: &Path, patterns: &[String]) -> bool {
    path.ancestors()
        .any(|p| patterns.iter().any(|s| p.ends_with(s)))
}
fn protected_name(name: &str) -> bool {
    SAFETY.names.iter().any(|n| n == name) || SAFETY.prefixes.iter().any(|p| name.starts_with(p))
}
fn package(name: &str) -> bool {
    name == ".git"
        || [
            ".app",
            ".photoslibrary",
            ".musiclibrary",
            ".tvlibrary",
            ".xcodeproj",
            ".xcworkspace",
            ".framework",
            ".bundle",
            ".kext",
            ".pkg",
        ]
        .iter()
        .any(|s| name.ends_with(s))
}
/// Supplemental sources (e.g. M6 leftovers) do not get the narrowly scoped VM exception.
pub(crate) fn supplemental_allowed(path: &Path) -> bool {
    let p = normalized(path);
    p.is_absolute()
        && !p
            .iter()
            .any(|c| protected_name(&c.to_string_lossy()) || package(&c.to_string_lossy()))
        && !inside(&p, &SAFETY.persistent)
        && !browser_region(&p)
}
fn browser_region(path: &Path) -> bool {
    inside(path, &SAFETY.browser_roots)
        || SAFETY.browser_roots.iter().any(|root| {
            Path::new(root)
                .ancestors()
                .take_while(|p| *p != Path::new("library/caches"))
                .any(|p| path.ends_with(p))
        })
}
// Index literal final components once. A typical file matches no safety suffix,
// irrespective of how deep its directory is.
#[derive(Default)]
struct RegionSuffixes {
    persistent: Vec<&'static Path>,
    vm: Vec<&'static Path>,
    browser: Vec<&'static Path>,
    browser_parent: Vec<&'static Path>,
}
static REGION_SUFFIXES: LazyLock<HashMap<&'static str, RegionSuffixes>> = LazyLock::new(|| {
    let mut index = HashMap::<&str, RegionSuffixes>::new();
    for root in &SAFETY.persistent {
        let p = Path::new(root);
        if let Some(name) = p.file_name().and_then(|s| s.to_str()) {
            index.entry(name).or_default().persistent.push(p);
        }
    }
    for root in &SAFETY.review_only {
        let p = Path::new(root);
        if let Some(name) = p.file_name().and_then(|s| s.to_str()) {
            index.entry(name).or_default().vm.push(p);
        }
    }
    for root in &SAFETY.browser_roots {
        let p = Path::new(root);
        if let Some(name) = p.file_name().and_then(|s| s.to_str()) {
            index.entry(name).or_default().browser.push(p);
        }
        for parent in p
            .ancestors()
            .skip(1)
            .take_while(|p| *p != Path::new("library/caches"))
        {
            if let Some(name) = parent.file_name().and_then(|s| s.to_str()) {
                index.entry(name).or_default().browser_parent.push(parent);
            }
        }
    }
    index
});

fn matches(path: &Path, pattern: &str) -> bool {
    let mut parts = path.iter().rev();
    pattern.rsplit('/').all(|s| {
        parts
            .next()
            .is_some_and(|p| s == "*" || p.eq_ignore_ascii_case(s))
    })
}
fn rule_for(path: &Path) -> Option<usize> {
    // All catalog patterns end in a literal component. Avoid testing every rule for every file.
    static BY_NAME: LazyLock<HashMap<String, Vec<(usize, &'static str)>>> = LazyLock::new(|| {
        let mut index = HashMap::<String, Vec<(usize, &'static str)>>::new();
        for (i, rule) in RULES.iter().enumerate() {
            for pattern in &rule.base.match_patterns {
                if let Some(name) = pattern.rsplit('/').next() {
                    index
                        .entry(name.to_ascii_lowercase())
                        .or_default()
                        .push((i, pattern));
                }
            }
        }
        index
    });
    BY_NAME
        .get(path.file_name()?.to_str()?)?
        .iter()
        .find_map(|&(i, pattern)| matches(path, pattern).then_some(i))
}
/// Policy uses the reviewed path even when I/O targets its renamed sibling.
pub(crate) struct DirectoryCheck<'a> {
    pub original: &'a Path,
    pub rule_id: &'a str,
    pub expected_anchor: Option<&'a str>,
    pub min_days: u32,
    pub now: u32,
    pub identity: (u64, u64),
}

#[cfg(unix)]
pub(crate) fn directory_is_safe(
    root: &Path,
    excludes: &[String],
    check: DirectoryCheck<'_>,
) -> bool {
    use rustix::fs::{AtFlags, Dir, FileType, Mode, OFlags, open, openat, statat};
    use std::{fs::File, os::unix::fs::MetadataExt};
    const DIRECTORY: OFlags = OFlags::RDONLY
        .union(OFlags::CLOEXEC)
        .union(OFlags::NOFOLLOW)
        .union(OFlags::DIRECTORY);
    let original = check.original;
    if !root.is_absolute()
        || root.parent().is_none()
        || root.parent() != original.parent()
        || root.canonicalize().as_deref().ok() != Some(root)
    {
        return false;
    }
    let norm = normalized(original);
    let exact = rule_for(&norm).map(|i| &RULES[i]);
    let vm = check.rule_id == "vm-data"
        && exact.is_some_and(|r| r.base.id == check.rule_id)
        && SAFETY.review_only.iter().any(|p| norm.ends_with(p));
    let pure =
        check.rule_id == "browser-cache" && exact.is_some_and(|r| r.base.id == check.rule_id);
    let installer = check.rule_id == "download-installer"
        && norm.parent().is_some_and(|p| p.ends_with("downloads"))
        && norm.extension().is_some_and(|e| e == "pkg" || e == "mpkg");
    if excludes
        .iter()
        .map(|p| normalized(Path::new(p)))
        .any(|p| p.starts_with(&norm) || norm.starts_with(p))
        || norm.ancestors().any(|p| {
            p.file_name().is_some_and(|s| {
                s.to_str()
                    .is_none_or(|n| protected_name(n) || (package(n) && !(installer && p == norm)))
            })
        })
        || (!vm && (inside(&norm, &SAFETY.persistent) || inside(&norm, &SAFETY.review_only)))
        || (!pure && browser_region(&norm))
    {
        return false;
    }
    let anchor_ok = || match check.expected_anchor {
        Some(name) => {
            Path::new(name).file_name().and_then(|s| s.to_str()) == Some(name)
                && exact
                    .is_some_and(|rule| rule.base.id == check.rule_id && anchor_matches(rule, name))
                && root
                    .with_file_name(name)
                    .symlink_metadata()
                    .is_ok_and(|m| m.is_file() && !dataless(&m))
        }
        None => !exact.is_some_and(|r| r.base.id == check.rule_id && !r.anchor_siblings.is_empty()),
    };
    if !anchor_ok() {
        return false;
    }
    let Ok(fd) = open(root, DIRECTORY, Mode::empty()) else {
        return false;
    };
    let file = File::from(fd);
    if !file
        .metadata()
        .is_ok_and(|m| (m.dev(), m.ino()) == check.identity && !dataless(&m))
    {
        return false;
    }

    fn walk(file: &File, path: &Path, depth: usize, budget: &mut usize) -> Option<u32> {
        let before = file.metadata().ok()?;
        let mut newest = before.mtime().clamp(0, i64::from(u32::MAX)) as u32;
        if depth > 128 {
            return None;
        }
        for entry in Dir::read_from(file).ok()? {
            let entry = entry.ok()?;
            let name = entry.file_name().to_str().ok()?;
            if name == "." || name == ".." {
                continue;
            }
            *budget = budget.checked_sub(1)?;
            let lower = name.to_lowercase();
            let child = path.join(&lower);
            // Inherited VM/browser regions were checked at the root. A new region
            // boundary below it is never part of that exception.
            if protected_name(&lower)
                || REGION_SUFFIXES.get(lower.as_str()).is_some_and(|s| {
                    s.persistent
                        .iter()
                        .chain(&s.vm)
                        .chain(&s.browser)
                        .chain(&s.browser_parent)
                        .any(|p| child.ends_with(p))
                })
            {
                return None;
            }
            let st = statat(file, name, AtFlags::SYMLINK_NOFOLLOW).ok()?;
            let kind = FileType::from_raw_mode(st.st_mode);
            let flags = match kind {
                FileType::Directory if !package(&lower) => DIRECTORY,
                FileType::RegularFile => {
                    OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC
                }
                _ => return None,
            };
            let opened = File::from(openat(file, name, flags, Mode::empty()).ok()?);
            let m = opened.metadata().ok()?;
            if m.dev() != before.dev()
                || m.ino() != st.st_ino
                || dataless(&m)
                || (m.is_dir() != (kind == FileType::Directory))
                || (!m.is_dir() && !m.is_file())
            {
                return None;
            }
            let mtime = if m.is_dir() {
                walk(&opened, &child, depth + 1, budget)?
            } else {
                m.mtime().clamp(0, i64::from(u32::MAX)) as u32
            };
            newest = newest.max(mtime);
        }
        (before.modified().ok()? == file.metadata().ok()?.modified().ok()?).then_some(newest)
    }
    walk(&file, &norm, 0, &mut 250_000)
        .is_some_and(|mtime| dormant(check.now, mtime, check.min_days))
        && anchor_ok()
        && root
            .symlink_metadata()
            .is_ok_and(|m| (m.dev(), m.ino()) == check.identity)
}
#[cfg(target_os = "macos")]
fn dataless(meta: &std::fs::Metadata) -> bool {
    use std::os::macos::fs::MetadataExt;
    meta.st_flags() & crate::scan::SF_DATALESS != 0
}
#[cfg(all(unix, not(target_os = "macos")))]
fn dataless(_: &std::fs::Metadata) -> bool {
    false
}
#[cfg(not(unix))]
pub(crate) fn directory_is_safe(_: &Path, _: &[String], _: DirectoryCheck<'_>) -> bool {
    false
}

fn dormant(now: u32, newest: u32, threshold: u32) -> bool {
    threshold == 0 || (newest > 0 && now.saturating_sub(newest) / 86400 >= threshold)
}

fn anchor_matches(rule: &CleanRule, name: &str) -> bool {
    rule.anchor_siblings.iter().any(|p| {
        p.strip_prefix('*').map_or_else(
            || name.eq_ignore_ascii_case(p),
            |ext| {
                name.get(name.len().saturating_sub(ext.len())..)
                    .is_some_and(|s| s.eq_ignore_ascii_case(ext))
            },
        )
    })
}

fn anchor(tree: &Tree, id: u32, rule: &CleanRule) -> Option<String> {
    let parent = tree.node(id)?.parent()?;
    tree.children(parent).find_map(|(_, n)| {
        let name = tree.node_name(n)?;
        (n.kind() == NodeKind::File
            && n.flags & (DATALESS | NO_PERMISSION) == 0
            && anchor_matches(rule, name))
        .then(|| name.to_owned())
    })
}

pub fn analyze(tree: &Tree, options: &CleanOptions) -> CleanPlan {
    let nodes = tree.nodes();
    let mut plan = CleanPlan::default();
    if nodes.is_empty() || tree.incomplete || tree.names_lossy || !tree.root_path().is_absolute() {
        return plan;
    }
    let excludes: Vec<_> = options
        .excluded_paths
        .iter()
        .filter(|p| Path::new(p).is_absolute())
        .map(|p| normalized(Path::new(p)))
        .collect();
    let mut newest: Vec<_> = nodes.iter().map(|n| n.mtime).collect();
    for (id, n) in nodes.iter().enumerate().rev() {
        if let Some(parent) = n.parent() {
            newest[parent as usize] = newest[parent as usize].max(newest[id]);
        }
    }
    let mut blocked = vec![false; nodes.len()];
    let mut shadow = vec![false; nodes.len()];
    let mut review_only = vec![false; nodes.len()];
    let mut in_persistent = vec![false; nodes.len()];
    let mut in_vm = vec![false; nodes.len()];
    let mut under_browser_root = vec![false; nodes.len()];
    let mut candidates = HashMap::new();
    let mut large = BinaryHeap::new();
    // DFS maintains one normalized path, even on multi-million-node snapshots.
    enum Visit {
        Enter(u32),
        Leave,
    }
    let mut path = normalized(tree.root_path());
    let mut stack = vec![Visit::Enter(0)];
    while let Some(visit) = stack.pop() {
        let Visit::Enter(id) = visit else {
            path.pop();
            continue;
        };
        let n = &nodes[id as usize];
        if id != 0 {
            let name = tree.name(id).unwrap_or("");
            if name.is_empty() || name == "." || name == ".." || name.contains('/') {
                blocked[id as usize] = true;
                continue;
            }
            path.push(name.to_lowercase());
            stack.push(Visit::Leave);
        }
        let name = path.file_name().and_then(|s| s.to_str()).unwrap_or("");
        let invalid = n.flags & (DATALESS | NO_PERMISSION) != 0
            || !matches!(n.kind(), NodeKind::File | NodeKind::Directory)
            || matches!(
                Category::try_from(n.category),
                Ok(Category::System | Category::Sync)
            )
            || protected_name(name)
            || (n.kind() == NodeKind::Directory && package(name))
            || excludes.iter().any(|p| path.starts_with(p))
            || (id == 0
                && path.iter().any(|c| {
                    protected_name(&c.to_string_lossy()) || package(&c.to_string_lossy())
                }));
        if invalid {
            blocked[id as usize] = true;
            continue;
        }
        let dir = n.kind() == NodeKind::Directory;
        if !dir && n.alloc_size == 0 {
            continue;
        }
        // Persistent roots only admit the explicitly catalogued, confirm-only VM subtree.
        let suffixes = REGION_SUFFIXES.get(name);
        let ends_with = |patterns: &[&Path]| patterns.iter().any(|p| path.ends_with(p));
        let index = id as usize;
        let (persistent, vm, browser) = if let Some(parent) = n.parent() {
            let parent = parent as usize;
            (
                in_persistent[parent] || suffixes.is_some_and(|s| ends_with(&s.persistent)),
                in_vm[parent] || suffixes.is_some_and(|s| ends_with(&s.vm)),
                under_browser_root[parent] || suffixes.is_some_and(|s| ends_with(&s.browser)),
            )
        } else {
            (
                inside(&path, &SAFETY.persistent),
                inside(&path, &SAFETY.review_only),
                inside(&path, &SAFETY.browser_roots),
            )
        };
        in_persistent[index] = persistent;
        in_vm[index] = vm;
        under_browser_root[index] = browser;
        if persistent && !vm {
            blocked[id as usize] = true;
            if !SAFETY.review_only.iter().any(|s| {
                Path::new(s)
                    .ancestors()
                    .take_while(|p| !p.as_os_str().is_empty())
                    .any(|p| path.ends_with(p))
            }) {
                continue;
            }
        }
        if dir {
            stack.extend(tree.children(id).map(|(child, _)| Visit::Enter(child)));
        }
        if n.alloc_size == 0 || (persistent && !vm) {
            continue;
        }
        // A browser root protects all descendants. A prefix such as Caches/Google
        // protects only that exact path (including a regular file at that path).
        let in_browser = browser || suffixes.is_some_and(|s| ends_with(&s.browser_parent));
        if !dir
            && !persistent
            && !in_browser
            && n.flags & HARDLINK_DUPLICATE == 0
            && n.alloc_size >= options.large_file_min_bytes
            && options.large_file_limit > 0
        {
            large.push(Reverse((n.alloc_size, Reverse(id))));
            if large.len() > options.large_file_limit {
                large.pop();
            }
        }
        let exact = dir.then(|| rule_for(&path)).flatten();
        let inherited_review = n.parent().map_or_else(
            || {
                path.ancestors()
                    .skip(1)
                    .any(|p| rule_for(p).is_some_and(|i| RULES[i].tier == 2))
            },
            |p| review_only[p as usize],
        );
        review_only[id as usize] = inherited_review || exact.is_some_and(|i| RULES[i].tier == 2);
        if inherited_review {
            continue;
        }
        if exact.is_some_and(|i| RULES[i].expand_children) {
            continue;
        }
        let selected = exact.or_else(|| {
            path.parent()
                .and_then(rule_for)
                .filter(|&i| RULES[i].expand_children)
        });
        let Some(index) = selected else { continue };
        let rule = &RULES[index];
        if (in_browser && rule.base.id != "browser-cache")
            || (persistent
                && !(rule.base.id == "vm-data"
                    && SAFETY.review_only.iter().any(|p| path.ends_with(p))))
        {
            continue;
        }
        if excludes.iter().any(|p| p.starts_with(&path)) {
            blocked[id as usize] = true;
            continue;
        }
        let anchored = !rule.anchor_siblings.is_empty();
        let evidence = anchored.then(|| anchor(tree, id, rule)).flatten();
        if anchored && evidence.is_none() {
            blocked[id as usize] = true;
            continue;
        }
        let days = options.now_unix.saturating_sub(newest[id as usize]) / 86400;
        let threshold = if anchored && rule.min_dormant_days > 0 {
            options
                .dormant_days_override
                .unwrap_or(rule.min_dormant_days)
        } else {
            rule.min_dormant_days
        };
        if !dormant(options.now_unix, newest[id as usize], threshold) {
            blocked[id as usize] = true;
            shadow[id as usize] = true;
            if anchored {
                plan.skipped_active_count += 1;
                plan.skipped_active_bytes = plan.skipped_active_bytes.saturating_add(n.alloc_size);
            }
            continue;
        }
        candidates.insert(
            id,
            CleanItem {
                node_id: id,
                rule_index: index,
                alloc_size: n.alloc_size,
                dormant_days: days,
                min_dormant_days: threshold,
                anchor: evidence,
            },
        );
    }
    // A protected descendant vetoes enclosing candidates, including broad cache expansions.
    for (id, n) in nodes.iter().enumerate().rev() {
        if let Some(p) = n.parent()
            && (blocked[id]
                || candidates
                    .get(&(id as u32))
                    .is_some_and(|c| RULES[c.rule_index].tier == 2))
        {
            blocked[p as usize] = true;
        }
    }
    for (id, n) in nodes.iter().enumerate() {
        if n.parent().is_some_and(|p| shadow[p as usize]) {
            shadow[id] = true;
            continue;
        }
        if !blocked[id]
            && let Some(c) = candidates.remove(&(id as u32))
        {
            shadow[id] = true;
            plan.items.push(c);
        }
    }
    plan.large_files = large
        .into_sorted_vec()
        .into_iter()
        .map(|Reverse((alloc_size, Reverse(node_id)))| LargeFileEntry {
            node_id,
            alloc_size,
            mtime: nodes[node_id as usize].mtime,
        })
        .collect();
    plan
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::TreeBuilder;
    const NOW: u32 = 100 * 86400;
    #[cfg(unix)]
    #[test]
    fn staged_directory_uses_original_rules_and_live_descendants() -> std::io::Result<()> {
        use std::{fs, os::unix::fs::MetadataExt};
        let temp = tempfile::tempdir()?;
        let base = temp.path().canonicalize()?;
        for (relative, id) in [
            ("Library/Containers/com.docker.docker/Data/vms", "vm-data"),
            ("Downloads/Vendor.pkg", "download-installer"),
            ("Downloads/Vendor.mpkg", "download-installer"),
            (
                "Library/Caches/Google/Chrome/Default/Cache/Cache_Data",
                "browser-cache",
            ),
            ("repo/target", "project-builds"),
        ] {
            let original = base.join(relative);
            let staged = original.with_file_name(".tessera-test");
            fs::create_dir_all(&original)?;
            fs::rename(&original, &staged)?;
            let pkg = staged.join("installer.pkg");
            fs::write(&pkg, b"fixture")?;
            let meta = staged.metadata()?;
            let anchored = id == "project-builds";
            let anchor = original.with_file_name("Cargo.toml");
            let now = meta.mtime() as u32 + 15 * 86400;
            let safe = || {
                directory_is_safe(
                    &staged,
                    &[],
                    DirectoryCheck {
                        original: &original,
                        rule_id: id,
                        expected_anchor: anchored.then_some("Cargo.toml"),
                        min_days: if anchored { 14 } else { 0 },
                        now,
                        identity: (meta.dev(), meta.ino()),
                    },
                )
            };
            if anchored {
                fs::write(&anchor, b"")?;
            }
            assert!(safe(), "{relative}");
            for name in ["Bookmarks", "CloudKit", "Nested.app"] {
                let denied = staged.join(name);
                fs::create_dir(&denied)?;
                assert!(!safe(), "{relative}/{name}");
                fs::remove_dir(denied)?;
            }
            if anchored {
                fs::remove_file(&anchor)?;
                assert!(!safe());
                fs::write(anchor, b"")?;
                fs::File::open(pkg)?
                    .set_modified(UNIX_EPOCH + std::time::Duration::from_secs(u64::from(now)))?;
                assert!(!safe());
            }
            fs::remove_dir_all(staged)?;
        }
        Ok(())
    }
    struct Fixture(TreeBuilder);
    impl Fixture {
        fn new(root: &str) -> Self {
            Self(TreeBuilder::new(root.into(), "root").unwrap())
        }
        fn dir(&mut self, parent: u32, name: &str) -> u32 {
            self.0
                .add_node(parent, name, 0, 0, 0, 86400, NodeKind::Directory, 9, false)
                .unwrap()
        }
        fn file(&mut self, parent: u32, name: &str, size: u64, mtime: u32) -> u32 {
            self.0
                .add_node(parent, name, size, size, 1, mtime, NodeKind::File, 9, false)
                .unwrap()
        }
    }
    fn options() -> CleanOptions {
        CleanOptions {
            now_unix: NOW,
            ..Default::default()
        }
    }
    #[test]
    fn inherited_regions_preserve_nested_files_and_browser_siblings() {
        let mut f = Fixture::new("/u/Library");
        let mut expected_large = Vec::new();
        let mut vm = None;
        let mut dirs = HashMap::new();
        for components in [
            "Caches/Google/Chrome/Profile",
            "Caches/Google/Other/Profile",
            "Application Support/Tool/data",
            "Containers/com.docker.docker/Data/vms/nested",
        ] {
            let mut parent = 0;
            for part in components.split('/') {
                // Share ancestor nodes, as a real filesystem would.
                parent = *dirs
                    .entry((parent, part))
                    .or_insert_with(|| f.dir(parent, part));
                if part == "vms" {
                    vm = Some(parent);
                }
            }
            let file = f.file(parent, "file", 1024, 1);
            let path = normalized(&Path::new("/u/Library").join(components).join("file"));
            if !inside(&path, &SAFETY.persistent) && !browser_region(&path) {
                expected_large.push(file);
            }
        }
        let plan = analyze(
            &f.0.finish(),
            &CleanOptions {
                large_file_min_bytes: 1,
                ..options()
            },
        );
        assert_eq!(
            plan.large_files
                .iter()
                .map(|f| f.node_id)
                .collect::<Vec<_>>(),
            expected_large
        );
        assert!(
            plan.items
                .iter()
                .any(|i| Some(i.node_id) == vm && RULES[i.rule_index].base.id == "vm-data")
        );
    }

    #[test]
    fn anchors_and_max_descendant_mtime() {
        let mut f = Fixture::new("/home/me");
        for (i, anchor, mtime) in [
            ("plain", None, 1),
            ("idle", Some("cArGo.ToMl"), 1),
            ("active", Some("pom.xml"), NOW),
        ] {
            let p = f.dir(0, i);
            if let Some(a) = anchor {
                f.file(p, a, 1, 1);
            }
            let t = f.dir(p, "target");
            let sub = f.dir(t, "nested");
            f.file(sub, "file", 77, mtime);
        }
        let t = f.0.finish();
        let plan = analyze(&t, &options());
        assert_eq!(plan.items.len(), 1);
        assert_eq!(plan.items[0].anchor.as_deref(), Some("cArGo.ToMl"));
        assert_eq!(
            (plan.skipped_active_count, plan.skipped_active_bytes),
            (1, 77)
        );
        assert_eq!(
            analyze(
                &t,
                &CleanOptions {
                    dormant_days_override: Some(0),
                    ..options()
                }
            )
            .items
            .len(),
            2
        );
    }
    #[test]
    fn expanded_cache_respects_descendant_exclusions() {
        let mut f = Fixture::new("/home/me/Library/Caches");
        let good = f.dir(0, "Tool");
        f.file(good, "cache", 9, 1);
        for name in [
            "com.apple.Foo",
            "CloudKit",
            "com.spotify.client",
            "secret",
            "Secret2",
        ] {
            let d = f.dir(0, name);
            f.file(d, "data", 8, 1);
        }
        let parent = f.dir(0, "outer");
        f.file(parent, "WeChat", 10, 1);
        let tree = f.0.finish();
        let p = analyze(
            &tree,
            &CleanOptions {
                excluded_paths: vec!["/HOME/me/Library/Caches/../Caches/SECRET/data".into()],
                ..options()
            },
        );
        let names: Vec<_> = p
            .items
            .iter()
            .map(|i| tree.name(i.node_id).unwrap())
            .collect();
        assert_eq!(names, ["Tool", "Secret2"]);
    }
    #[test]
    fn browser_expands_only_pure_caches() {
        let mut f = Fixture::new("/u/Library/Caches");
        let google = f.dir(0, "Google");
        let chrome = f.dir(google, "Chrome");
        let profile = f.dir(chrome, "Default");
        f.file(profile, "Bookmarks", 20, 1);
        let cache = f.dir(profile, "Cache");
        let data = f.dir(cache, "Cache_Data");
        f.file(data, "a", 8, 1);
        let code = f.dir(profile, "Code Cache");
        f.file(code, "b", 6, 1);
        let p = analyze(&f.0.finish(), &options());
        assert_eq!(
            p.items.iter().map(|i| i.node_id).collect::<Vec<_>>(),
            [data, code]
        );
    }
    #[test]
    fn large_files_ignore_packages_protected_nodes_and_sort_before_limit() {
        let mut f = Fixture::new("/u");
        for name in [
            "Editor.app",
            "p.photoslibrary",
            ".git",
            "CloudStorage",
            "exclude",
        ] {
            let dir = f.dir(0, name);
            f.file(dir, "data", 300, 1);
        }
        let a = f.file(0, "A", 90, 1);
        f.file(0, "B", 80, 1);
        let c = f.file(0, "C", 100, 1);
        let dup = f.file(0, "hardlink", 200, 1);
        let mut tree = f.0.finish();
        tree.nodes[dup as usize].flags |= HARDLINK_DUPLICATE;
        let p = analyze(
            &tree,
            &CleanOptions {
                large_file_min_bytes: 80,
                large_file_limit: 2,
                excluded_paths: vec!["/u/EXCLUDE".into()],
                ..options()
            },
        );
        assert_eq!(
            p.large_files.iter().map(|i| i.node_id).collect::<Vec<_>>(),
            [c, a]
        );
    }
    #[test]
    fn review_only_subtree_cannot_supply_rebuildable_items() {
        let mut f = Fixture::new("/u/Library/Caches");
        let tool = f.dir(0, "tool");
        let ollama = f.dir(tool, ".ollama");
        let models = f.dir(ollama, "models");
        let target = f.dir(models, "target");
        f.file(models, "Cargo.toml", 1, 1);
        f.file(target, "output", 44, 1);
        f.file(models, "CloudKit", 1, 1);
        let pkg = f.file(0, "installer.pkg", 100, 1);
        let p = analyze(
            &f.0.finish(),
            &CleanOptions {
                large_file_min_bytes: 80,
                ..options()
            },
        );
        assert!(
            !p.items
                .iter()
                .any(|i| [models, target, tool].contains(&i.node_id))
        );
        assert!(p.large_files.iter().any(|i| i.node_id == pkg));
    }
    #[test]
    fn logs_and_l2() {
        let mut f = Fixture::new("/u/Library/Logs");
        let diag = f.dir(0, "DiagnosticReports");
        let old = f.file(diag, "old", 22, 1);
        f.file(diag, "recent", 33, NOW);
        let p = analyze(
            &f.0.finish(),
            &CleanOptions {
                dormant_days_override: Some(0),
                ..options()
            },
        );
        assert_eq!(p.items.len(), 1);
        assert_eq!(p.items[0].node_id, old);
        let mut f = Fixture::new("/u/Library/Containers/com.docker.docker/Data");
        let vm = f.dir(0, "vms");
        f.file(vm, "disk", 800, 1);
        let p = analyze(&f.0.finish(), &options());
        assert_eq!(p.items.len(), 1);
        assert_eq!(RULES[p.items[0].rule_index].tier, 2);
    }
}
