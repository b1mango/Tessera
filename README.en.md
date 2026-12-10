# Tessera (方寸)

<p align="center">
  <img src="mac/Sources/Tessera/Resources/AppIcon.png" alt="Tessera" width="112" height="112" />
</p>

<p align="center">Native macOS precision cleaner, app uninstaller, disk treemap, and privacy permission auditor</p>

<p align="center">
  <img src="https://img.shields.io/badge/version-0.0.2-2ea043" alt="version 0.0.2" />
  <img src="https://img.shields.io/badge/platform-macOS%2014%2B-1f6feb" alt="macOS 14+" />
  <img src="https://img.shields.io/badge/core-Rust%20%C2%B7%20Swift%206%20%C2%B7%20Metal-6e7681" alt="Rust, Swift 6 and Metal" />
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-3fb950" alt="MIT License" /></a>
</p>

<p align="center"><a href="README.md">简体中文</a> · <strong>English</strong></p>

## Features

- **Precision Cleanup**: Separates safe rebuildable items from review-required items, with stale build artifacts, large files, old installers, APFS clone/hardlink-aware duplicate detection, exclusion whitelist, and rule thresholds
- **App Uninstaller**: Multi-column app inventory with idle large-app filter, high-confidence associated data & embedded extension matching, shared-team protection, `.pkg` receipt forgetting, Homebrew Cask uninstall, and default privacy permission revocation
- **Leftovers & Startup Items**: Surfaces orphaned app leftovers while protecting persistent user data; lists LaunchAgents, LaunchDaemons, PrivilegedHelperTools, and Login Items with broken-item indicators
- **Disk Space Treemap**: 120Hz Folder / App Metal treemap with pointer zoom, snapshot cache, incremental refresh, full-tree search, Quick Look, external volumes, and read-only APFS local snapshot reconciliation
- **Privacy Permissions**: Read-only audit of macOS privacy grants highlighting dormant sensitive permissions, with single and safe batch revocation (input-control permissions require individual confirmation)
- **Safe & Native**: Moves items via Finder Trash with write-ahead operation logging; supports Light / Dark appearance, Chinese / English UI, and on-demand update checks

## Installation

Download `Tessera-0.0.2-mac-arm64.dmg` (Apple Silicon, macOS 14+) from [Releases](https://github.com/b1mango/Tessera/releases/latest) and drag `Tessera.app` into **Applications**. Open-source builds are not notarized — on first launch, right-click the app in Finder and select **Open**, or click **Open Anyway** in **System Settings › Privacy & Security**.

Full disk scanning, complete app footprints, and privacy auditing require one-time **Full Disk Access**: click **Open System Settings** in the guide card and drag the Tessera icon into the list.

## Development

Requires macOS 14+, Command Line Tools (Swift 6, no full Xcode needed), Rust (edition 2024), and [`just`](https://github.com/casey/just).

```bash
just test             # Run Rust checks/tests, smoke benchmark, and Swift tests
just cert             # Create local dev cert "Tessera Dev" (optional)
just app              # Build Release test app to ~/Applications/方寸-测试.app (with Desktop link)
just bench ~/code     # Run scanner benchmark
```

## Structure

| Path | Responsibility |
| --- | --- |
| `core/crates/tessera-core` | Rust core: scanner, classifier, clean engine, APFS dedup, treemap layout, cache, FSEvents, and C FFI |
| `core/crates/tessera-bench` | CLI scanner and layout benchmark tool |
| `mac/Sources/CTesseraCore` | Rust staticlib and C FFI bridge module |
| `mac/Sources/Tessera` | SwiftUI + AppKit + Metal UI and guarded trash service |
| `rules/` | Cleanup rules, safety exclusions, and Homebrew Cask `zap` snapshot |
| `scripts/` | Local certificate, app assembly, and icon scripts |

## License

Licensed under the [MIT License](LICENSE). Bundled Homebrew Cask `zap` snapshot data follows [BSD-2-Clause](rules/THIRD_PARTY_LICENSES.md).

Acknowledgments: [tobi/disktree](https://github.com/tobi/disktree) (MIT), [Bulk Crap Uninstaller](https://github.com/BCUninstaller/Bulk-Crap-Uninstaller) (Apache-2.0), [Homebrew/homebrew-cask](https://github.com/Homebrew/homebrew-cask) (BSD-2-Clause).
