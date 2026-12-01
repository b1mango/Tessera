# Tessera (方寸)

<p align="center">
  <img src="mac/Sources/Tessera/Resources/AppIcon.png" alt="Tessera" width="112" height="112" />
</p>

<p align="center">Local-first macOS app inventory &amp; deep uninstaller, 120Hz Metal disk treemap, and TCC privacy permission auditor</p>

<p align="center">
  <img src="https://img.shields.io/badge/version-0.0.1-2ea043" alt="version 0.0.1" />
  <img src="https://img.shields.io/badge/platform-macOS%2014%2B-1f6feb" alt="macOS 14+" />
  <img src="https://img.shields.io/badge/core-Rust%20%C2%B7%20Swift%206%20%C2%B7%20Metal-6e7681" alt="Rust, Swift 6 and Metal" />
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-3fb950" alt="MIT License" /></a>
</p>

<p align="center"><a href="README.md">简体中文</a> · <strong>English</strong></p>

## Features

- **App Inventory & Complete Uninstall**: Native multi-column table displaying name, real footprint (bundle + associated data), version, publisher, code-signing certificate, Team ID, Bundle ID, install source (App Store / Homebrew Cask / `.pkg` / drag-and-drop), architecture, and dates; includes "Large & Unused" filtering, 3-tier leftover confidence grouping, bundled Homebrew Cask `zap` rules, `.pkg` receipt forgetting, bundled uninstaller launch, and opt-in pre-uninstall TCC permission reset
- **App Leftovers & Startup Audit**: Detects removable artifacts left by uninstalled apps while keeping persistent data roots and ambiguous entries read-only; lists LaunchAgents, LaunchDaemons, PrivilegedHelperTools, embedded Login Items, and System Extensions, highlighting broken entries with one-click System Settings access
- **Disk Space Treemap**: Parallel Rust scanner (`getattrlistbulk` + `rayon`) with **By Folder / By App** aggregation, APFS firmlink traversal, hardlink deduplication, and iCloud dataless handling; single-draw-call 120Hz Metal rendering (Frosted Glass / Classic styles) with `⌘` + scroll / pinch zoom and progressive drill-in
- **Instant Open & Full-Tree Search**: Binary snapshot cache with macOS FSEvents incremental replay; `⌘F` full-tree search, 10-category classification, "Worth a Look" rules, Spacebar Quick Look, and volume space reconciliation
- **Privacy Permission Audit (TCC)**: In-memory read-only audit of user and system `TCC.db` (zero temp files on disk, never writes `TCC.db`) with By-Service / By-App views, high-risk dormant detection, and leftover grant auditing; resets run strictly via `tccutil reset` with System Settings deep links and double-confirmed whole-service resets
- **Guarded Cleanup Flow**: Defaults to Finder Trash (keeping "Put Back") with double confirmation for permanent deletion; enforces SIP/system/home/self/audit-log guards, POSIX file-identity checks, and write-ahead JSONL logging (`~/Library/Logs/Tessera/operations.jsonl`)
- **Native macOS Craft**: System / Dark / Light themes and Simplified Chinese + English localization

## Installation & Permissions

Download `Tessera-0.0.1-mac-arm64.dmg` (Apple Silicon, macOS 14+) from [Releases](https://github.com/b1mango/Tessera/releases/latest) and drag `Tessera.app` into **Applications**. Open-source builds are not notarized — on first launch, right-click the app in Finder and choose **Open** (or click **Open Anyway** in **System Settings › Privacy & Security**).

Scanning Home or Startup Disk, measuring complete app footprints, or auditing the **Permissions** section requires one-time **Full Disk Access** (strictly read-only): open the **Space** or **Permissions** guide card, click **Open System Settings**, enable Tessera (or drag its icon into the list), and switch back to resume automatically.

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
