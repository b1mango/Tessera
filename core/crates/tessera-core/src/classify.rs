//! Fast category heuristics and the bundled, read-only suggestion rules.

use std::{path::Path, sync::LazyLock};

use serde::Deserialize;

use crate::{TS_RECT_FLAG_CLEANABLE, Tree};

#[repr(u8)]
#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize)]
#[serde(try_from = "u8")]
pub enum Category {
    Code,
    Build,
    Cache,
    Toolchain,
    Application,
    Media,
    Document,
    Sync,
    System,
    Other,
}

impl TryFrom<u8> for Category {
    type Error = &'static str;

    fn try_from(value: u8) -> Result<Self, Self::Error> {
        [
            Self::Code,
            Self::Build,
            Self::Cache,
            Self::Toolchain,
            Self::Application,
            Self::Media,
            Self::Document,
            Self::Sync,
            Self::System,
            Self::Other,
        ]
        .get(usize::from(value))
        .copied()
        .ok_or("unknown category")
    }
}

#[derive(Clone, Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Rule {
    pub id: String,
    pub name_zh: String,
    pub name_en: String,
    pub category: Category,
    pub match_patterns: Vec<String>,
    pub reason_zh: String,
    pub reason_en: String,
    pub regenerable: bool,
    pub regenerate_how_zh: String,
    pub regenerate_how_en: String,
    pub cleanable: bool,
}

#[derive(Deserialize)]
struct RuleFile {
    rules: Vec<Rule>,
}

// Positional rule IDs are persisted in legacy space snapshots.
const RULE_SOURCE: &str = include_str!("../../../../rules/space-hints.toml");
static RULES: LazyLock<Vec<Rule>> = LazyLock::new(|| {
    toml::from_str::<RuleFile>(RULE_SOURCE).map_or_else(
        |error| panic!("invalid bundled suggestion rules: {error}"),
        |file| file.rules,
    )
});

pub fn rules() -> &'static [Rule] {
    &RULES
}

#[derive(Clone, Copy)]
pub(crate) struct Classification {
    pub category: Category,
    pub rule: u8,
    pub cleanable: bool,
}

impl Classification {
    pub const DEFAULT: Self = Self {
        category: Category::Other,
        rule: 0,
        cleanable: false,
    };
}

fn pattern_matches(pattern: &str, parent: &Path, name: &str) -> bool {
    let mut path =
        std::iter::once(name).chain(parent.iter().rev().map(|part| part.to_str().unwrap_or("")));
    pattern.rsplit('/').all(|part| {
        path.next()
            .is_some_and(|value| value.eq_ignore_ascii_case(part))
    })
}

fn path_category(path: &Path, name: &str) -> Option<Category> {
    use Category::*;
    if path.starts_with("/System")
        || path.starts_with("/usr")
        || path.starts_with("/bin")
        || path.starts_with("/sbin")
        || path.starts_with("/private/var/db")
        || (path == Path::new("/") && matches!(name, "system" | "usr" | "bin" | "sbin"))
        || (path == Path::new("/private/var") && name == "db")
    {
        return Some(System);
    }
    if [
        "cloudstorage",
        "dropbox",
        "onedrive",
        "mobile documents",
        "icloud drive",
    ]
    .contains(&name)
    {
        return Some(Sync);
    }
    None
}

pub(crate) fn classify(
    parent: &Path,
    name: &str,
    dir: bool,
    inherited: Classification,
) -> Classification {
    use Category::*;
    let lower = if name.bytes().any(|b| b.is_ascii_uppercase()) {
        std::borrow::Cow::Owned(name.to_ascii_lowercase())
    } else {
        std::borrow::Cow::Borrowed(name)
    };
    let name = lower.as_ref();
    let category = |category| Classification {
        category,
        ..Classification::DEFAULT
    };
    if dir {
        // Files in system and sync locations should never inherit cleanup hints.
        if matches!(inherited.category, System | Sync) {
            return category(inherited.category);
        }
        if let Some(kind) = path_category(parent, name) {
            return category(kind);
        }
        if let Some((index, rule)) = rules().iter().enumerate().find(|(_, rule)| {
            rule.match_patterns
                .iter()
                .any(|pattern| pattern_matches(pattern, parent, name))
        }) {
            return Classification {
                category: rule.category,
                rule: (index + 1) as u8,
                cleanable: rule.cleanable,
            };
        }
    }
    if matches!(
        inherited.category,
        Build | Cache | Toolchain | Application | Sync | System
    ) {
        return Classification {
            rule: 0,
            ..inherited
        };
    }
    let kind = if dir {
        match name {
            ".git" | "src" | "repos" | "developer" => Code,
            "build" | "dist" | "out" | "release" => Build,
            ".rustup" | ".cargo" | ".sdkman" | ".nvm" | "toolchains" | "xcode" => Toolchain,
            "applications" => Application,
            "pictures" | "music" | "movies" | "videos" | "photos" => Media,
            "documents" => Document,
            _ if name.ends_with(".app") => Application,
            _ if name.ends_with(".photoslibrary") => Media,
            _ => inherited.category,
        }
    } else {
        match name.rsplit_once('.').map(|(_, extension)| extension) {
            Some(
                "rs" | "swift" | "c" | "cpp" | "h" | "py" | "js" | "jsx" | "ts" | "tsx" | "go"
                | "java" | "kt" | "rb" | "sh" | "html" | "css" | "json" | "toml" | "yaml" | "yml"
                | "lock",
            ) => Code,
            Some("a" | "o" | "dylib" | "so" | "class" | "wasm") => Build,
            Some("app" | "dmg" | "pkg" | "exe" | "msi") => Application,
            Some(
                "jpg" | "jpeg" | "png" | "gif" | "heic" | "webp" | "svg" | "mp4" | "mov" | "mkv"
                | "mp3" | "m4a" | "wav" | "flac" | "aiff",
            ) => Media,
            Some(
                "pdf" | "md" | "txt" | "doc" | "docx" | "xls" | "xlsx" | "ppt" | "pptx" | "pages"
                | "numbers" | "key" | "rtf" | "epub" | "csv",
            ) => Document,
            _ if matches!(name, "makefile" | "dockerfile") => Code,
            _ => inherited.category,
        }
    };
    category(kind)
}

// Seed scans rooted inside a categorized directory (including incremental scans).
pub(crate) fn classify_root(path: &Path) -> Classification {
    let mut parent = std::path::PathBuf::new();
    let mut inherited = Classification::DEFAULT;
    for component in path.components() {
        inherited = classify(
            &parent,
            &component.as_os_str().to_string_lossy(),
            true,
            inherited,
        );
        parent.push(component.as_os_str());
    }
    inherited
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Suggestion {
    pub rule: &'static Rule,
    pub node_ids: Vec<u32>,
    pub alloc_size: u64,
}

// Equality is by stable rule ID, not presentation text.
impl PartialEq for Rule {
    fn eq(&self, other: &Self) -> bool {
        self.id == other.id
    }
}
impl Eq for Rule {}

pub(crate) fn suggestions(tree: &Tree) -> Vec<Suggestion> {
    let mut results: Vec<_> = rules()
        .iter()
        .map(|rule| Suggestion {
            rule,
            node_ids: Vec::new(),
            alloc_size: 0,
        })
        .collect();
    for (index, node) in tree.nodes().iter().enumerate() {
        if node.rule == 0 || node.alloc_size == 0 {
            continue;
        }
        let Some(suggestion) = results.get_mut(usize::from(node.rule - 1)) else {
            continue;
        };
        let mut ancestor = node.parent();
        let mut covered = false;
        while let Some(parent) = ancestor.and_then(|id| tree.node(id)) {
            if parent.rule == node.rule {
                covered = true;
                break;
            }
            ancestor = parent.parent();
        }
        if !covered {
            suggestion.node_ids.push(index as u32);
            suggestion.alloc_size = suggestion.alloc_size.saturating_add(node.alloc_size);
        }
    }
    results.retain(|suggestion| !suggestion.node_ids.is_empty());
    results.sort_unstable_by(|a, b| {
        let releasable = |s: &Suggestion| if s.rule.cleanable { s.alloc_size } else { 0 };
        releasable(b)
            .cmp(&releasable(a))
            .then_with(|| b.alloc_size.cmp(&a.alloc_size))
            .then_with(|| a.rule.id.cmp(&b.rule.id))
    });
    results
}

pub(crate) fn cleanable_flag(classification: Classification) -> u8 {
    if classification.cleanable {
        TS_RECT_FLAG_CLEANABLE
    } else {
        0
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn categorizes_all_ten_groups() {
        for (path, name, dir, expected) in [
            ("/tmp", "hello.RS", false, Category::Code),
            ("/workspace", "target", true, Category::Build),
            ("/Users/a/Library", "Caches", true, Category::Cache),
            ("/Users/a", ".rustup", true, Category::Toolchain),
            ("/tmp", "Test.app", true, Category::Application),
            ("/tmp", "clip.MOV", false, Category::Media),
            ("/tmp", "Agenda.pdf", false, Category::Document),
            ("/Users/a/Library", "CloudStorage", true, Category::Sync),
            ("/", "System", true, Category::System),
            ("/tmp", "opaque", false, Category::Other),
        ] {
            let parent = Path::new(path);
            assert_eq!(
                classify(parent, name, dir, classify_root(parent)).category,
                expected
            );
        }
        for path in [
            "/Projects/a/target",
            "/Users/a/Library/Caches/Homebrew",
            "/Projects/a/.build",
            "/Projects/node_modules",
        ] {
            assert!(classify_root(Path::new(path)).cleanable, "{path}");
        }
        assert!(!classify_root(Path::new("/System/Library/Caches")).cleanable);
        assert!(!classify_root(Path::new("/Users/a/Dropbox/target")).cleanable);
        assert!(!classify_root(Path::new("/Users/a/MyLibrary/Caches")).cleanable);
    }

    #[test]
    fn bundled_toml_has_unique_complete_rules() {
        let mut ids = std::collections::HashSet::new();
        assert!(!rules().is_empty() && rules().len() <= u8::MAX as usize);
        for rule in rules() {
            assert!(ids.insert(&rule.id));
            assert!(!rule.match_patterns.is_empty());
            for text in [
                &rule.id,
                &rule.name_en,
                &rule.name_zh,
                &rule.reason_en,
                &rule.reason_zh,
                &rule.regenerate_how_en,
                &rule.regenerate_how_zh,
            ] {
                assert!(!text.trim().is_empty());
            }
        }
    }
}
