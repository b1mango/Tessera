# 方寸 · Tessera 开发约定

方寸是 macOS 磁盘空间工具，默认只读，遵循「看得清，删得稳」。`项目设计.md` 是项目设计的唯一依据；`项目设计.md`、`项目进度.md`、`对话记录.md` 为本地与 Agent-settings 归档的三件套，不提交到本仓库。

## 结构与命令

- `core/`：跨平台 Rust 核心与 C 接口；`mac/`：SwiftPM 原生界面及平台服务。
- `scripts/`：开发证书和应用打包脚本；`rules/`：建议规则及 zap 快照。
- `just build`：构建核心和界面；`just test`：格式、Clippy、测试和基准冒烟。
- `just bench`：运行基准，可在后面追加参数；`just app`：构建、签名并复制测试应用到桌面；`just cert`：创建开发签名证书；`just fmt`：格式化代码。

## 编码与安全

- Rust 使用 edition 2024、`cargo fmt` 和 `clippy -D warnings`；测试之外不用 `unwrap`，错误使用 `thiserror`。`unsafe` 仅限 `scan/macos.rs`、`watch/macos.rs`、`ffi.rs`，每处说明 `// SAFETY:`。
- 核心只读，只产生分析结果和删除计划；所有破坏性操作仅在 Swift `Services/` 执行，并记录操作日志。默认先复核、移入废纸篓，不绕过 SIP、不直接写 TCC.db。
- Swift 6 严格并发，最低 macOS 14；状态使用 `@Observable`，视图不写业务逻辑。SwiftPM 与 Command Line Tools 足以构建，不依赖完整 Xcode.app；Metal 源码运行时编译。
- UI 与交互（M3 及之后正式界面改动）可参考 `~/code/Agent-settings/skills/ui-guide/SKILL.md`（轨道 A 产品/工具 + Apple 原生参考卡与视觉验收清单）和 `code-primitives`，同时结合 macOS 原生体验与模型自身的判断灵活设计，不机械照搬；长期视觉约定归口 `项目设计.md` 并以多尺寸明暗主题截图验收。
- FFI 使用 `ts_` 前缀与 `#[repr(C)]`；`TsRect` 严格为 24 字节、无隐式填充，Rust、C、Swift、Metal 布局一致。句柄负责切片生命周期，创建或计算与释放配对，处理空指针。

## 分工与验收

按设计 §8 分工：主控负责统筹、集成、验收和文档；Rust 核心、Metal/Apple 交互、脚本与 CI 可按任务特长委派，里程碑由异模型交叉审查。M0 以 `just test`、`clippy -D warnings` 和 `just app` 生成可打开且绘制 Rust 返回矩形的应用为验收标准。后续里程碑按设计 §8 验收。
