# 方寸 · Tessera

[English](README.en.md)

开源、本地优先的 macOS 应用盘点、磁盘空间可视化与安全清理工具（MIT 许可）。

> 当前里程碑：**v0.1**（应用多列盘点、磁盘空间矩形树图与安全清理闭环）。完整应用残留卸载（v0.2）与隐私权限 TCC 只读审计（v0.3）按规划迭代。

## 功能概览（v0.1）

- **应用盘点（默认主界面）**
  - 原生多列数据表，展示程序名、大小、版本、发布者、代码签名证书、Team ID、Bundle ID、安装来源（Apple / App Store / Homebrew / 普通安装）、架构、安装/修改/上次使用日期、安装位置等 14 个字段；
  - 自由选择显示或隐藏任意列、拖拽调宽与排序、实时多词搜索与来源筛选；
  - 左侧固定勾选框支持批量移入废纸篓（自动先请求运行中应用退出，并保留访达「放回原处」）；
  - 双击应用或点击按钮直接跳转至空间树图查看实际磁盘占用；空格键 Quick Look 预览。
- **磁盘空间可视化（空间）**
  - Rust 核心 + `getattrlistbulk` + `rayon` 多线程并行扫描，支持 APFS firmlink 去重、硬链接去重与 iCloud 占位文件识别（按 0 计）；
  - Metal 实例化渲染 120Hz 矩形树图，支持 `⌘` + 鼠标滚轮 / 触控板双指捏合围绕指针丝滑缩放并渐进钻入/回退；
  - 二进制快照缓存 + macOS FSEvents 增量刷新，再次打开秒出首帧；
  - 全树多词搜索（`⌘F`）、空格键 Quick Look 预览、10 类文件自动分类与「值得一看」清理建议、卷空间核对面板。
- **安全清理闭环**
  - 在树图中使用 `⌘⌫` 或右键标记待删文件/目录（自动合并父子路径避免重复计数），检视器底部常驻待删统计栏；
  - 复核页默认通过 `NSWorkspace.shared.recycle` 交由访达移入废纸篓，完整保留「放回原处」元数据；需要管理员权限的项目由访达合并请求一次授权；
  - 提供独立二次确认的「永久删除」入口；所有删除路径强制校验 SIP/系统路径、根目录、主目录与自身保护；
  - 每笔操作均以 JSON Lines 记录至 `~/Library/Logs/Tessera/operations.jsonl`。

## 首次打开与完全磁盘访问权限

### 未公证公开版的首次打开

开源构建未经过 Apple Developer ID 公证。首次下载解压后，如果 macOS 提示无法验证开发者：

1. 在访达中右键点击 `方寸.app` → 选择「打开」；或
2. 在「系统设置 › 隐私与安全性」底部点击「仍要打开」。

### 完全磁盘访问权限（Full Disk Access）

主目录与启动盘包含桌面、文稿、下载、邮件等受保护目录。方寸在进入「空间」扫描主目录/启动盘前会引导一次性授予**完全磁盘访问权限**，避免 macOS 逐个弹出文件夹授权框：

1. 点击应用内「去开启系统设置」，打开「系统设置 › 隐私与安全性 › 完全磁盘访问权限」；
2. 若列表中已有「方寸」，打开开关；若尚未列出，将引导卡片上的方寸图标直接拖进列表即可；
3. 切回方寸窗口后会自动检测权限并开始扫描。方寸对磁盘扫描和权限审计均为**只读**，不会擅自修改文件或系统设置。

> **开发测试提示**：`just app` 默认会重置测试版的 TCC 授权、偏好与扫描缓存，避免临时签名（ad-hoc）重编后系统设置里残留旧哈希的已勾选幽灵条目；每次打包打开桌面 `方寸-测试.app` 都是全新开始。如需在运行 `just cert` 后跨构建保留权限与偏好，可使用 `TESSERA_KEEP_STATE=1 just app`。随时手动重置权限也可执行：
> ```bash
> tccutil reset SystemPolicyAllFiles com.b1mango.tessera
> ```

## 本地构建与测试

环境要求：macOS 14+、Command Line Tools（Swift 6，无需安装完整 Xcode.app）、Rust（edition 2024）、[`just`](https://github.com/casey/just)。

```bash
# 运行全部 Rust 测试、clippy、基准冒烟与 Swift 测试
just test

# 创建本机开发签名证书（只需执行一次，避免每次重编丢 FDA 权限）
just cert

# 构建 Release 版本并生成 ~/Desktop/方寸-测试.app
just app

# 运行扫描基准测试（可选指定目录）
just bench ~/code
```

## 架构简述

- `core/`：Rust workspace（`tessera-core` 静态库 + `tessera-bench`），负责文件树（48 字节定长节点）、并行扫描、分类与规则、Squarified 树图布局（24 字节紧凑 `TsRect`）、二进制缓存、FSEvents 增量回放与全树搜索，经 `cbindgen` 自动生成 C 头文件。
- `mac/`：SwiftPM 工程（Swift 6 严格并发），通过零拷贝指针把 `TsRect` 直接上传 Metal 实例化绘制，所有破坏性操作统一收口在 `Services/TrashService.swift`。
- `rules/`：TOML 格式的「值得一看」清理建议规则。

## 致谢与许可声明

本项目采用 **MIT License** 开源，见 [LICENSE](LICENSE)。

- [tobi/disktree](https://github.com/tobi/disktree)（MIT）：参考磁盘树图的信息结构与可清理斜纹表达；
- [Bulk Crap Uninstaller](https://github.com/BCUninstaller/Bulk-Crap-Uninstaller)（Apache-2.0）：参考应用卸载与残留置信度设计思路；
- [Homebrew/homebrew-cask](https://github.com/Homebrew/homebrew-cask)（BSD-2-Clause）：后续 v0.2 将参考并附带其 zap 规则数据与许可声明。
