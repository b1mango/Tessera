# 方寸 · Tessera

<p align="center">
  <img src="mac/Sources/Tessera/Resources/AppIcon.png" alt="方寸 · Tessera" width="112" height="112" />
</p>

<p align="center">macOS 原生精准空间清理、应用卸载、磁盘树图与隐私权限管理工具</p>

<p align="center">
  <img src="https://img.shields.io/badge/version-0.0.2-2ea043" alt="version 0.0.2" />
  <img src="https://img.shields.io/badge/platform-macOS%2014%2B-1f6feb" alt="macOS 14+" />
  <img src="https://img.shields.io/badge/core-Rust%20%C2%B7%20Swift%206%20%C2%B7%20Metal-6e7681" alt="Rust, Swift 6 and Metal" />
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-3fb950" alt="MIT License" /></a>
</p>

<p align="center"><strong>简体中文</strong> · <a href="README.en.md">English</a></p>

## 功能

- **精准清理**：区分安全可重建项与需确认项，支持旧构建产物、大文件、旧安装包与重复文件检测（原生感知 APFS 克隆与硬链接），支持排除白名单与规则阈值设置
- **应用卸载**：多列应用盘点与闲置大应用筛选，自动识别应用本体、关联数据与内嵌扩展容器，支持同团队共享数据保护、安装包收据清除、Homebrew Cask 卸载与默认收回隐私权限
- **残留与启动项**：识别已卸载应用残留并默认保护关键数据；汇总启动代理、守护进程、特权辅助工具与登录项，标出失效条目
- **空间树图**：目录 / 应用双视角 120Hz 矩形树图，支持缩放钻入、快照缓存、增量刷新、全树搜索、Quick Look、外接盘与 APFS 本地快照核对
- **隐私权限**：只读审计应用隐私授权，突出长期未用的敏感权限，支持单条或批量安全收回（键鼠控制类权限仅允许单独确认）
- **安全与原生体验**：默认经访达移入废纸篓并写入操作日志；支持浅色 / 深色主题、中英文界面与按需检查更新

## 安装

从 [Releases](https://github.com/b1mango/Tessera/releases/latest) 下载 `Tessera-0.0.2-mac-arm64.dmg`（Apple Silicon，macOS 14+），将 `Tessera.app` 拖入「应用程序」。开源构建未公证，首次打开请在访达中右键选择「打开」，或在「系统设置 › 隐私与安全性」中点击「仍要打开」。

完整扫描磁盘、统计应用数据与审计权限需一次性授予**完全磁盘访问权限**：在应用引导卡点击「去开启系统设置」并将方寸图标拖入列表即可。

## 开发

需要 macOS 14+、Command Line Tools（Swift 6，无需完整 Xcode）、Rust（edition 2024）与 [`just`](https://github.com/casey/just)。

```bash
just test             # 运行 Rust 检查/测试、基准冒烟与 Swift 测试
just cert             # 创建本机开发签名证书「Tessera Dev」（可选）
just app              # 构建 Release 测试版至 ~/Applications/方寸-测试.app（桌面建快捷入口）
just bench ~/code     # 运行扫描基准测试
```

## 代码结构

| 目录 | 职责 |
| --- | --- |
| `core/crates/tessera-core` | Rust 核心：扫描、分类、清理规则引擎、APFS 去重、树图布局、缓存、FSEvents 与 C FFI |
| `core/crates/tessera-bench` | 扫描与布局命令行基准工具 |
| `mac/Sources/CTesseraCore` | Rust 静态库与 C FFI 桥接模块 |
| `mac/Sources/Tessera` | SwiftUI + AppKit + Metal 原生界面与受保护删除服务 |
| `rules/` | 清理建议规则、安全例外与 Homebrew Cask `zap` 快照 |
| `scripts/` | 本地证书、应用打包与图标脚本 |

## License

采用 [MIT License](LICENSE) 开源；内置 Homebrew Cask `zap` 快照遵循 [BSD-2-Clause](rules/THIRD_PARTY_LICENSES.md)。

参考项目：[tobi/disktree](https://github.com/tobi/disktree)（MIT）、[Bulk Crap Uninstaller](https://github.com/BCUninstaller/Bulk-Crap-Uninstaller)（Apache-2.0）、[Homebrew/homebrew-cask](https://github.com/Homebrew/homebrew-cask)（BSD-2-Clause）。
