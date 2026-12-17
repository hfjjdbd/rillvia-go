<div align="center">

<img src="assets/images/icon.png" alt="Rillvia Go" width="88">

# Rillvia Go (汐径 Go)

An extensible desktop proxy client built on **FlClash v0.9.5** (final Go-core generation) and **mihomo (Clash.Meta)**, featuring a zero-WebView QuickJS extension platform and opt-in native Go network modules.

**English** · [简体中文](README_zh_CN.md)

</div>

## Overview

**Rillvia Go** (`dev.rillvia.go`) is an independent GPL-3.0 derivative of [FlClash v0.9.5](https://github.com/concord-net/FlClash/tree/3a209900f81149df978c3daa5052bc05b38975d1) focused on preserving the pure Go **mihomo** core architecture while adding an extensible, security-first plugin platform for workflows that upstream clients do not cover natively.

- **Independent identity & data isolation**: App ID `dev.rillvia.go`, Windows data stored in `%APPDATA%\dev.rillvia.go`, URL scheme `rillviago://`, separate executables (`RillviaGo.exe`, `RillviaGoCore.exe`, `RillviaGoHelperService.exe`). Safe to install alongside FlClash or Clash Verge.
- **No WebView, Prism UI native**: Extension details, README rendering, settings forms, progress indicators, tables, and dashboard cards are rendered natively using Prism UI components.

## What Rillvia Go Adds Beyond FlClash 0.9.5

1. **Decentralized Extension Platform (`lib/extensions/`, `docs/EXTENSIONS.md`)**
   - Sandboxed JavaScript runtime powered by **QuickJS** (`rquickjs` inside `rust_api`), strict permission grants, ZIP32 & SHA-256 verification, and `originKey` trust binding.
   - Supports local directory / ZIP installation, GitHub Release installation, and decentralized JSON marketplace indexes (official showcase store: https://github.com/hfjjdbd/rillvia-go-extensions).
   - Safe mode switch to pause all extensions without losing settings or grants.
2. **Multi-Provider Probing & Filtering Infrastructure (V1.1–V1.2)**
   - External `proxy-providers` enumeration with anonymous `sourceRef` / `nodeRef`, automatic static `hosts`-alias expansion (`provider_importer.dart`), and transactional group write-back (`config.extensionSetup`).
   - Bounded concurrent batch probing for egress region, IP quality, and public service reachability with pause/resume/cancel and cascading local anonymous reports (showcased by **Egress Filter**).
3. **Native Per-Provider Traffic Ledger & Guarded Switching (V1.3)**
   - Continuous leaf-provider accounting directly inside mihomo's connection tracker (`core/extension_ledger.go`), graceful listener drain on shutdown, crash-gap detection (`unclean_shutdown`), remote `SubscriptionInfo` header display, and one-shot ticketed new-connection-only switching (showcased by **Quota Guard**).
4. **Opt-In Native Go Network Modules (V2.0, Default OFF, Zero Permanent Local Ports)**
   - **Smart Entry DNS (`core/entry_*.go`)**: Physical-NIC bound encrypted DoH/DoT entry resolution & TLS handshake ranking for selected providers while TUN is active, strict isolation for dedicated DoH upstreams, and private network-epoch invalidation.
   - **Per-Site Physical Direct Fallback (`core/direct_fallback.go`)**: Opt-in TCP hook on a user-chosen selector group's `DIRECT` path with IPv6-first / IPv4-fallback L7 probing (TLS verification on 443, HTTP HEAD on 80/8080), cross-midnight restricted-window scheduling, fail-closed SSRF blocking, and instant yield on manual selection (showcased by **Net Adapt**).

## Official Showcase Extensions

Add the showcase store index in **Extensions → Store Sources & Safe Mode**:

```text
https://raw.githubusercontent.com/hfjjdbd/rillvia-go-extensions/main/index.json
```

| Extension | Description |
| --- | --- |
| **Egress Filter** | Multi-provider egress, IP quality & public service batch prober with pause/resume, cascading filter workbench, and local reports |
| **Quota Guard** | Per-provider monthly traffic ledger & remote quota header viewer with threshold alerts and optional authorized new-connection switching |
| **Net Adapt** | Policy & schedule orchestrator for opt-in native Go Smart Entry DNS and Physical-NIC Direct Fallback |

## Build from Source (Windows x64)

Prerequisites: PowerShell 7 (`pwsh`), Visual Studio C++ desktop build tools, Go (`1.27+`), Rust MSVC (`stable`), and Flutter (`3.50+`).

```powershell
# 1. Run full L1 checks (Go vet/test, Rust helper & rust_api tests, Flutter analyze & tests)
pwsh -NoProfile -File tool\build-windows.ps1 -CheckOnly

# 2. Build Windows x64 Release bundle (outputs build\windows\x64\runner\Release)
pwsh -NoProfile -File tool\build-windows.ps1 -Mode Release

# 3. Optional: Run disposable Windows Sandbox L2 smoke check (requires wsb.exe)
pwsh -NoProfile -File tool\test-windows-sandbox.ps1
```

If Flutter is not on `PATH`, pass `-FlutterSdk <path>` or set `FLUTTER_ROOT` (the script also auto-detects `..\_sdk\flutter` and `.\.tmp\flutter`). See [UPSTREAM.md](UPSTREAM.md), [docs/EXTENSIONS.md](docs/EXTENSIONS.md), and [docs/UI_CONVENTIONS.md](docs/UI_CONVENTIONS.md) for engineering details.

## Acknowledgements & Inspiration

- **[FlClash](https://github.com/concord-net/FlClash)** (`v0.9.5+2026110401`, commit `3a209900f81149df978c3daa5052bc05b38975d1`) — Upstream proxy client base, Prism UI (`chen08209/prism_ui`), and cross-platform foundation (GPL-3.0).
- **[mihomo (Clash.Meta)](https://github.com/MetaCubeX/mihomo)** (`chen08209/Clash.Meta`, commit `fea29264f541cba170bb8b7dda84697aa1dbcc3b`) — Core Go proxy and routing engine (GPL-3.0).
- **[QuickJS](https://bellard.org/quickjs/) / [rquickjs](https://github.com/DelSkayn/rquickjs)** — Lightweight embedded JavaScript sandbox runtime for extensions.
- **[Gopeed](https://github.com/GopeedLab/gopeed)** — Inspiration for the extension marketplace's layered detail drawer, README, and settings interaction flow (independently designed and implemented from scratch; no Gopeed source code is used).

## License

This project is licensed under the **GNU General Public License v3.0 (GPL-3.0)** — see [LICENSE](LICENSE) and [UPSTREAM.md](UPSTREAM.md) for full license terms and upstream copyright attribution.
