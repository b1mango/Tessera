# Tessera (方寸)

[简体中文](README.md)

An open-source, local-first macOS application inventory, disk space treemap visualizer, and safe cleanup tool (MIT License).

> Current milestone: **v0.1** (multi-column app inventory, 120Hz Metal treemap visualizer, and guarded cleanup workflow). Full app uninstaller with leftover detection (v0.2) and read-only TCC privacy permission audit (v0.3) are planned next.

## Features (v0.1)

- **Apps Inventory (Default View)**
  - Native multi-column `NSTableView` displaying 14 fields: name, size, version, publisher, code-signing certificate, Team ID, Bundle ID, install source (Apple / App Store / Homebrew / Manual), architecture, install/modified/last-used dates, minimum OS, and location.
  - Show/hide any column, drag to resize/reorder, click to sort, real-time multi-keyword search, and source filters.
  - Fixed leftmost checkbox column for batch Move to Trash (asks running apps to quit gracefully first; uses Finder Trash so "Put Back" works).
  - Double-click any app to inspect its disk footprint in Space; press Spacebar for Quick Look.
- **Disk Space Visualization (Space)**
  - Parallel Rust scanner using `getattrlistbulk` + `rayon`, with APFS firmlink traversal, hardlink deduplication, and iCloud dataless placeholder handling (counted as 0 on disk).
  - Single-draw-call instanced Metal treemap at up to 120Hz with `⌘` + scroll wheel / pinch zoom anchored to the pointer and progressive drill-in / pop-out.
  - Binary snapshot cache + macOS FSEvents incremental replay for fast cold opens.
  - Full-tree multi-token search (`⌘F`), Spacebar Quick Look, 10-category classification with "Worth a Look" rules, and a volume space-check panel.
- **Safe Cleanup Flow**
  - Mark items for deletion with `⌘⌫` or context menu (parent marks automatically subsume marked descendants so sizes are never double-counted); persistent pending bar at the bottom of the inspector.
  - Review sheet defaults to Finder Trash (`NSWorkspace.shared.recycle`), preserving "Put Back" metadata; items needing admin privileges batch into a single Finder prompt.
  - Optional permanent delete behind an explicit second confirmation step; SIP/system paths, `/`, `~`, protected folders, and Tessera itself are always refused.
  - Every operation is appended as JSON Lines to `~/Library/Logs/Tessera/operations.jsonl`.

## First Launch & Full Disk Access

### Opening an Unsigned Public Build

Open-source builds are not Apple notarized. On first launch:

1. Right-click `Tessera.app` in Finder and choose **Open**; or
2. Click **Open Anyway** at the bottom of **System Settings › Privacy & Security**.

### Full Disk Access

Home (`~`) and Startup Disk (`/`) contain protected folders such as Desktop, Documents, Downloads, and Mail. Before scanning them, Tessera prompts once for **Full Disk Access** to avoid repeated per-folder macOS dialogs:

1. Click **Open System Settings** in the guide card to open **Privacy & Security › Full Disk Access**.
2. Toggle Tessera on if listed, or drag the Tessera icon chip from the guide card directly into the list.
3. Switch back to Tessera — access is re-checked automatically and scanning starts immediately. Scanning is strictly read-only.

> **Developer note**: `just app` resets TCC grants, preferences, and scan caches by default so every rebuilt test bundle starts clean and never leaves a stale ad-hoc CDHash entry toggled ON in System Settings. After creating a persistent `"Tessera Dev"` cert with `just cert`, use `TESSERA_KEEP_STATE=1 just app` if you want to keep permissions across rebuilds. To manually reset FDA at any time:
> ```bash
> tccutil reset SystemPolicyAllFiles com.b1mango.tessera
> ```

## Building & Testing Locally

Requirements: macOS 14+, Command Line Tools (Swift 6 — full `Xcode.app` is not required), Rust (edition 2024), and [`just`](https://github.com/casey/just).

```bash
# Run Rust tests, clippy -D warnings, smoke benchmark, and Swift tests
just test

# Create a local dev signing certificate (one-time, preserves Full Disk Access)
just cert

# Build Release bundle and copy to ~/Desktop/方寸-测试.app
just app

# Run scanner benchmark
just bench ~/code
```

## Architecture

- `core/`: Rust workspace (`tessera-core` staticlib + `tessera-bench`) implementing the 48-byte unified node tree, parallel scanner, classifier/rules, Squarified layout (packed 24-byte `TsRect`), binary cache, FSEvents replay, and full-tree search with `cbindgen`-generated C headers.
- `mac/`: SwiftPM app (Swift 6 strict concurrency) rendering `TsRect` zero-copy with Metal instancing; all destructive file operations are isolated in `Services/TrashService.swift`.
- `rules/`: TOML rules powering "Worth a Look" cleanup suggestions.

## License & Acknowledgments

Released under the **MIT License** — see [LICENSE](LICENSE).

- [tobi/disktree](https://github.com/tobi/disktree) (MIT): inspiration for treemap layout hierarchy and cleanable striping.
- [Bulk Crap Uninstaller](https://github.com/BCUninstaller/Bulk-Crap-Uninstaller) (Apache-2.0): inspiration for uninstaller leftover confidence concepts.
- [Homebrew/homebrew-cask](https://github.com/Homebrew/homebrew-cask) (BSD-2-Clause): planned data source for v0.2 zap rules with full license attribution.
