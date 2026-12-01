# 方寸 · Tessera

<p align="center">
  <img src="mac/Sources/Tessera/Resources/AppIcon.png" alt="方寸 · Tessera" width="112" height="112" />
</p>

<p align="center">本地优先的 macOS 应用盘点与完整卸载、120Hz 磁盘空间树图及隐私权限审计工具</p>

<p align="center">
  <img src="https://img.shields.io/badge/version-0.0.1-2ea043" alt="version 0.0.1" />
  <img src="https://img.shields.io/badge/platform-macOS%2014%2B-1f6feb" alt="macOS 14+" />
  <img src="https://img.shields.io/badge/core-Rust%20%C2%B7%20Swift%206%20%C2%B7%20Metal-6e7681" alt="Rust, Swift 6 and Metal" />
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-3fb950" alt="MIT License" /></a>
</p>

<p align="center"><strong>简体中文</strong> · <a href="README.en.md">English</a></p>

## 功能

- **应用盘点与完整卸载**：原生多列数据表展示程序名、真实占用（本体 + 关联数据）、版本、发布者、代码签名证书、Team ID、Bundle ID、安装来源（App Store / Homebrew Cask / `.pkg` / 拖拽）、架构与日期；支持「又大又不用」筛选、三档置信度残留分组、内置 Homebrew Cask `zap` 规则快照、`.pkg` 收据忘记、自带卸载器调起与卸载前可选重置 TCC 权限
- **卸载残留与启动项审计**：识别已卸载应用留下的可清理残留（持久化数据根目录与归属不明项默认只读保护）；统一列出 LaunchAgents、LaunchDaemons、PrivilegedHelperTools、应用内嵌登录项与系统扩展，标出失效项并支持跳转系统设置
- **空间矩形树图**：Rust `getattrlistbulk` + `rayon` 并行扫描，支持「按目录 / 按应用」双视角、APFS firmlink 去重、硬链接去重与 iCloud 占位识别；Metal 单次实例化 120Hz 渲染（支持磨砂玻璃 / 经典双质感），`⌘` + 滚轮 / 双指捏合围绕指针平滑缩放并渐进钻入
- **瞬时加载与全树搜索**：二进制快照缓存 + macOS FSEvents 增量刷新；`⌘F` 全树多词搜索、10 类文件分类、「值得一看」清理建议、空格键 Quick Look 与卷空间核对
- **隐私权限审计（TCC）**：纯内存只读审计用户与系统 `TCC.db`（零磁盘临时文件、不写 `TCC.db`），按权限类型或按应用双视图定位高危久未用与已卸载应用的残留授权；支持受控 `tccutil reset` 单应用重置、系统设置跳转及强确认整服务重置
- **受保护清理闭环**：默认经访达移入废纸篓（保留「放回原处」），永久删除二次确认；强制保护系统/SIP/主目录/自身与审计日志，校验 POSIX 文件身份并先写意图日志（`~/Library/Logs/Tessera/operations.jsonl`）
- **原生体验**：跟随系统 / 深色 / 浅色双主题，简体中文与英文界面

## 安装与权限

前往 [Releases](https://github.com/b1mango/Tessera/releases/latest) 下载 `Tessera-0.0.1-mac-arm64.dmg`（Apple Silicon，macOS 14+），打开后将 `Tessera.app` 拖入「应用程序」。开源构建未公证，首次打开请在访达中右键应用选择「打开」，或在「系统设置 › 隐私与安全性」中点击「仍要打开」。

扫描主目录 / 启动盘、统计完整应用关联数据或只读审计「权限」板块需要一次性授予**完全磁盘访问权限**（只读，不修改系统设置）：在「空间」或「权限」引导卡点击「去开启系统设置」，打开开关或将应用图标拖入列表，返回窗口即自动生效。

## 开发

需要 macOS 14+、Command Line Tools（Swift 6，无需安装完整 Xcode.app）、Rust（edition 2024）与 [`just`](https://github.com/casey/just)。

```bash
just test             # 运行 Rust 测试、clippy -D warnings、基准冒烟与 Swift 测试
just cert             # 创建本机开发签名证书「Tessera Dev」（可选，跨重编保留 FDA 权限）
just app              # 构建 Release 并生成 ~/Desktop/方寸-测试.app（默认重置测试态）
just bench ~/code     # 运行扫描基准测试
```

> `just app` 默认重置测试版的 TCC 授权、偏好与扫描缓存，避免临时签名重编后残留旧哈希幽灵条目；使用 `just cert` 后若需保留状态，可运行 `TESSERA_KEEP_STATE=1 just app`。

## 代码结构

| 目录 | 职责 |
| --- | --- |
| `core/crates/tessera-core` | Rust 核心：48B 节点树、并行扫描、分类与建议规则、Squarified 布局（24B `TsRect`）、缓存、FSEvents 增量、全树搜索及 `cbindgen` 头文件 |
| `core/crates/tessera-bench` | 命令行扫描与布局基准工具 |
| `mac/Sources/CTesseraCore` | Rust 静态库与 C FFI 桥接模块 |
| `mac/Sources/Tessera` | SwiftUI + AppKit + Metal 原生界面；所有破坏性操作统一收口于 `Services/TrashService.swift` |
| `rules/` | TOML「值得一看」规则、Homebrew Cask `zap` 规则快照与更新脚本（BSD-2-Clause） |
| `scripts/` | 本地签名证书与 `.app` 组装脚本 |

## License

本项目采用 [MIT License](LICENSE) 开源；内置的 Homebrew Cask `zap` 规则快照遵循 [BSD-2-Clause](rules/THIRD_PARTY_LICENSES.md)。

参考项目：[tobi/disktree](https://github.com/tobi/disktree)（MIT）、[Bulk Crap Uninstaller](https://github.com/BCUninstaller/Bulk-Crap-Uninstaller)（Apache-2.0）、[Homebrew/homebrew-cask](https://github.com/Homebrew/homebrew-cask)（BSD-2-Clause）。
