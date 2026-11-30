# Tessera (方寸)

<p align="center">
  <img src="mac/Sources/Tessera/Resources/AppIcon.png" alt="Tessera" width="112" height="112" />
</p>

<p align="center">Local-first macOS app inventory, 120Hz Metal disk treemap, and guarded cleanup tool</p>

<p align="center">
  <img src="https://img.shields.io/badge/version-0.1.0-2ea043" alt="version 0.1.0" />
  <img src="https://img.shields.io/badge/platform-macOS%2014%2B-1f6feb" alt="macOS 14+" />
  <img src="https://img.shields.io/badge/core-Rust%20%C2%B7%20Swift%206%20%C2%B7%20Metal-6e7681" alt="Rust, Swift 6 and Metal" />
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-3fb950" alt="MIT License" /></a>
</p>

<p align="center"><a href="README.md">简体中文</a> · <strong>English</strong></p>

## Features

- **App Inventory**: Native 14-column table displaying name, size, version, publisher, code-signing certificate, Team ID, Bundle ID, install source, architecture, dates, and location; customizable columns, sorting, multi-keyword search, Spacebar Quick Look, and one-click jump to Space
- **Guarded Batch Removal**: Checkboxes and review sheet moving apps via Finder Trash (keeping "Put Back"); prompts before stopping running apps and escalates administrator-owned apps through native macOS authentication
- **Disk Space Treemap**: Parallel Rust scanner (`getattrlistbulk` + `rayon`) with APFS firmlink traversal, hardlink deduplication, and iCloud dataless handling; single-draw-call 120Hz Metal rendering with `⌘` + scroll / pinch zoom and progressive drill-in
- **Instant Open & Full-Tree Search**: Binary snapshot cache with macOS FSEvents incremental replay; `⌘F` full-tree search, 10-category classification, "Worth a Look" rules, and volume space reconciliation
- **Safe Cleanup Flow**: Mark items with `⌘⌫`, default to Finder Trash, require double confirmation for permanent deletion; enforces SIP/system/home/self/audit-log guards, POSIX file-identity checks, and write-ahead JSONL logging (`~/Library/Logs/Tessera/operations.jsonl`)
- **Native macOS Craft**: System / Dark / Light themes and Simplified Chinese + English localization

## Installation & Permissions

Build locally using the commands below. Open-source builds are not notarized — on first launch, right-click the app in Finder and choose **Open** (or click **Open Anyway** in **System Settings › Privacy & Security**).

Scanning Home or Startup Disk requires one-time **Full Disk Access** (strictly read-only): open the **Space** tab, click **Open System Settings**, enable Tessera (or drag its icon into the list), and switch back to start scanning automatically.

## Development

Requires macOS 14+, Command Line Tools (Swift 6 — full `Xcode.app` is not needed), Rust (edition 2024), and [`just`](https://github.com/casey/just).

```bash
just test             # Run Rust tests, clippy -D warnings, smoke benchmark, and Swift tests
just cert             # Create local dev cert "Tessera Dev" (optional; preserves FDA across rebuilds)
just app              # Build Release bundle to ~/Desktop/方寸-测试.app (resets test state by default)
just bench ~/code     # Run scanner benchmark
```

> `just app` resets TCC grants, preferences, and scan caches by default so ad-hoc rebuilds never leave stale ghost rows in System Settings. Use `TESSERA_KEEP_STATE=1 just app` to preserve state when using `just cert`.

## Structure

| Path | Responsibility |
| --- | --- |
| `core/crates/tessera-core` | Rust core: 48B node tree, parallel scanner, classifier & rules, Squarified layout (24B `TsRect`), cache, FSEvents replay, full-tree search, and `cbindgen` C headers |
| `core/crates/tessera-bench` | CLI scanner and layout benchmark tool |
| `mac/Sources/CTesseraCore` | Rust staticlib and C FFI bridge target |
| `mac/Sources/Tessera` | SwiftUI + AppKit + Metal app; all destructive operations isolated in `Services/TrashService.swift` |
| `rules/` | TOML "Worth a Look" rules, Homebrew Cask `zap` snapshot & updater script (BSD-2-Clause) |
| `scripts/` | Local signing certificate and `.app` assembly scripts |

## License

Released under the [MIT License](LICENSE). Bundled Homebrew Cask `zap` snapshot data is licensed under [BSD-2-Clause](rules/THIRD_PARTY_LICENSES.md).

Acknowledgments: [tobi/disktree](https://github.com/tobi/disktree) (MIT), [Bulk Crap Uninstaller](https://github.com/BCUninstaller/Bulk-Crap-Uninstaller) (Apache-2.0), [Homebrew/homebrew-cask](https://github.com/Homebrew/homebrew-cask) (BSD-2-Clause).
