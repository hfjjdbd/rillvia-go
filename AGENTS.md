# AGENTS.md — Rillvia Go (`dev.rillvia.go`)

本仓库为 **汐径 Go（Rillvia Go）** 独立开源仓库（基于 FlClash v0.9.5 + mihomo + QuickJS 扩展平台 + V2.0 可选原生 Go 网络模块）。

## 工程边界与红线

- **严禁敏感凭据入库**：任何订阅 URL/token、节点密码/UUID、个人规则配置、私有域名、证书私钥或本机日志均不得进入本仓库或测试夹具；个人私密配置统一放在仓库外的 `..\_private\`。
- **16GB 内存防爆限并发**：Go 使用 `GOMAXPROCS=2` + `-p 2`；Rust 使用 `CARGO_BUILD_JOBS=2` + `CARGO_INCREMENTAL=0`；CMake/MSBuild/Ninja 限 2 路并行；重型构建、Windows 沙盒与 VM 实测必须串行执行。
- **严禁关闭宿主机活动 TUN**：日常开发与 L1 单测禁止关闭宿主机代理 TUN，也禁止在宿主机直接启动带 TUN 的隔离内核。
- **UI 风格红线**：扩展页面与仪表盘卡片严格使用原生 Prism UI 组件，禁止引入 WebView、直接 import `package:flutter/material.dart` 或硬编码颜色/圆角/阴影（详见 [docs/UI_CONVENTIONS.md](docs/UI_CONVENTIONS.md)）。
- **PowerShell 脚本安全**：脚本必须显式 `$ErrorActionPreference = 'Stop'`，严禁使用 `$home`/`$pwd`/`$host`/`$pid` 作为自定义变量名，递归删除前必须校验目标路径严格位于预期临时目录内。

## 常用构建与门禁命令（PowerShell 7）

- **L1 全量校验**：`pwsh -NoProfile -File tool\build-windows.ps1 -CheckOnly`
- **Windows x64 Release 构建**：`pwsh -NoProfile -File tool\build-windows.ps1 -Mode Release`
- **L2 一次性 Windows 沙盒冒烟**：`pwsh -NoProfile -File tool\test-windows-sandbox.ps1`
- **构建安全与产物完整性自测**：`pwsh -NoProfile -File tool\test-build-safety.ps1`、`pwsh -NoProfile -File tool\test-bundle-integrity.ps1`

## 关联文档

- [README_zh_CN.md](README_zh_CN.md) / [README.md](README.md)：项目介绍、功能清单与开源致谢。
- [UPSTREAM.md](UPSTREAM.md)：FlClash v0.9.5 / Clash.Meta / Prism UI 上游溯源与测试边界。
- [docs/EXTENSIONS.md](docs/EXTENSIONS.md)：扩展平台规范、权限模型与宿主原语。
- [docs/UI_CONVENTIONS.md](docs/UI_CONVENTIONS.md)：Prism UI 视觉与交互约定。
