<div align="center">

<img src="assets/images/icon.png" alt="汐径 Go (Rillvia Go)" width="88">

# 汐径 Go（Rillvia Go）

基于 **FlClash v0.9.5**（Go 内核最终代）与 **mihomo（Clash.Meta）** 深度衍生的可扩展桌面代理客户端，内置零 WebView 的 QuickJS 扩展平台与默认关闭的原生 Go 网络自适应模块。

[English](README.md) · **简体中文**

</div>

## 项目简介

**汐径 Go（Rillvia Go，`dev.rillvia.go`）** 是基于 [FlClash v0.9.5](https://github.com/concord-net/FlClash/tree/3a209900f81149df978c3daa5052bc05b38975d1) 的独立 GPL-3.0 开源衍生分支。项目保留纯 Go **mihomo** 内核架构，并在其上补齐了一套安全、可控的扩展平台与可选原生网络能力，专门解决原版客户端未覆盖的复杂网络与多源治理场景。

- **完全独立的应用身份与数据隔离**：应用标识 `dev.rillvia.go`，Windows 数据目录 `%APPDATA%\dev.rillvia.go`，仅注册 `rillviago://` 协议，独立可执行文件（`RillviaGo.exe`、`RillviaGoCore.exe`、`RillviaGoHelperService.exe`），可与 FlClash / Clash Verge 安全共存。
- **零 WebView，原生 Prism UI 体验**：扩展详情抽屉、README 渲染、结构化设置页、任务进度、表格与仪表盘卡片全部使用原生 Prism UI 渲染。

## 相对 FlClash 0.9.5 的核心新增能力

1. **去中心化扩展平台（[docs/EXTENSIONS.md](docs/EXTENSIONS.md)）**
   - 基于 **QuickJS**（`rust_api` 内嵌 `rquickjs`）的隔离 JS 运行时，严格权限授权、ZIP32/SHA-256 校验与 `originKey` 来源信任绑定。
   - 支持本地目录 / ZIP 安装、GitHub Release 安装与去中心化 JSON 商店源（官方示范商店：https://github.com/hfjjdbd/rillvia-go-extensions）。
   - 提供全局「安全模式」开关，一键暂停全部扩展同时保留设置与授权。
2. **多来源批量探测与筛选底座（V1.1–V1.2）**
   - 支持外部 `proxy-providers` 匿名展开（`sourceRef` / `nodeRef`）、静态 `hosts` 别名自动展开（`provider_importer.dart`）与事务化策略组回写（`config.extensionSetup`）。
   - 支持多轮并发出口地区、IP 质量与 13 项公开服务批量探测、暂停/续跑/取消，以及级联筛选工作台与本地匿名报告（示范扩展：**Egress Filter · 烂代理净化器**）。
3. **内核原生按来源月度账本与受控切线（V1.3）**
   - 直接在 mihomo 连接追踪器内按真实叶子来源持续记账（`core/extension_ledger.go`），支持优雅停机排空、强杀缺口识别（`unclean_shutdown`）、远程流量头展示与一次性票据化新连接切线（示范扩展：**月度配额守卫**）。
4. **本体可选原生 Go 网络模块（V2.0，默认关闭，零常驻本地端口）**
   - **智能入口 DNS（`core/entry_*.go`）**：在开启 TUN 时绕过虚拟网卡走物理网卡加密解析与 TLS 握手优选；严格隔离专用 DoH 上游（绝不回退公共 DNS）；监听物理网络变化自动推进私密网络代次。
   - **物理网卡逐站直连回退（`core/direct_fallback.go`）**：仅拦截用户显式指定的选择组当前指向 `DIRECT` 的 TCP 流量，支持 IPv6 优先 / IPv4 兜底真应用层探针（443 完整 TLS 校验、80/8080 HTTP HEAD 校验）、跨午夜受限时段窗口、SSRF 严格拒连与人工手动选线自动让位（示范扩展：**网络自适应 Net Adapt**）。

## 官方示范扩展商店

在 **扩展 → 商店源与安全模式** 中添加官方示范索引：

```text
https://raw.githubusercontent.com/hfjjdbd/rillvia-go-extensions/main/index.json
```

| 扩展 | 功能说明 |
| --- | --- |
| **Egress Filter（烂代理净化器）** | 多来源 `proxy-providers` 出口、IP 质量与公开服务分轮批测，支持暂停续跑、级联复筛与本地匿名报告 |
| **月度配额守卫（Quota Guard）** | 按来源展示本机月度流量账本与远程流量头，支持独立重置日、预警提醒及授权后新连接受控切换 |
| **网络自适应（Net Adapt）** | 为本体可选的智能入口 DNS 与物理网卡直连回退提供策略、受限时段编排与健康状态卡片 |

## 从源码构建（Windows x64）

环境依赖：PowerShell 7（`pwsh`）、Visual Studio C++ 桌面工具链、Go（`1.27+`）、Rust MSVC（`stable`）与 Flutter（`3.50+`）。构建与检查默认限两路并发以兼容 16GB 内存环境。

```powershell
# 1. 运行全量 L1 检查（Go vet/test、Rust helper 与 rust_api 单测、Flutter analyze 与测试）
pwsh -NoProfile -File tool\build-windows.ps1 -CheckOnly

# 2. 构建 Windows x64 Release 产物（输出至 build\windows\x64\runner\Release）
pwsh -NoProfile -File tool\build-windows.ps1 -Mode Release

# 3. 可选：运行一次性 Windows 沙盒 L2 启动验证（需系统开启 wsb.exe）
pwsh -NoProfile -File tool\test-windows-sandbox.ps1
```

若 `flutter.bat` 不在系统 `PATH` 中，可传入 `-FlutterSdk <路径>` 或设置 `FLUTTER_ROOT`（脚本亦会自动探测 `..\_sdk\flutter` 与 `.\.tmp\flutter`）。更多细节见 [UPSTREAM.md](UPSTREAM.md)、[docs/EXTENSIONS.md](docs/EXTENSIONS.md) 与 [docs/UI_CONVENTIONS.md](docs/UI_CONVENTIONS.md)。

## 开源致谢与灵感来源

- **[FlClash](https://github.com/concord-net/FlClash)**（`v0.9.5+2026110401`，提交 `3a209900f81149df978c3daa5052bc05b38975d1`）—— 上游客户端底座、Prism UI（`chen08209/prism_ui`）与跨平台基础架构（GPL-3.0）。
- **[mihomo（Clash.Meta）](https://github.com/MetaCubeX/mihomo)**（`chen08209/Clash.Meta`，提交 `fea29264f541cba170bb8b7dda84697aa1dbcc3b`）—— 核心 Go 代理与分流内核（GPL-3.0）。
- **[QuickJS](https://bellard.org/quickjs/) / [rquickjs](https://github.com/DelSkayn/rquickjs)** —— 嵌入式轻量级 JavaScript 扩展沙盒运行时。
- **[Gopeed](https://github.com/GopeedLab/gopeed)** —— 扩展商店的详情抽屉、README 展示与设置分层交互设计灵感参考（扩展平台全部由本项目从零独立实现，未复用 Gopeed 源码）。

## 开源协议

本项目遵循 **GNU General Public License v3.0（GPL-3.0）** 开源发布，完整协议与上游版权声明见 [LICENSE](LICENSE) 与 [UPSTREAM.md](UPSTREAM.md)。
