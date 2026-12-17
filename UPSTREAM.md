# 汐径 Go（Rillvia Go）上游溯源与工程约定

感谢 concord-net/FlClash 0.9.5 及各子项目作者。此仓库为基于 FlClash 0.9.5 的独立开源衍生分支，按 GPL-3.0 分发，保留上游版本号与版权声明。独立标识为 `dev.rillvia.go`，Windows 数据位于 `%APPDATA%\dev.rillvia.go`，只注册 `rillviago://`。主程序、内核与服务分别为 RillviaGo.exe、RillviaGoCore.exe 和 RillviaGoHelperService.exe。默认关闭上游自动更新，全部扩展与 V2.0 原生网络模块均遵循默认关闭、显式授权与零常驻本地端口原则。

来源为 [concord-net/FlClash](https://github.com/concord-net/FlClash/tree/3a209900f81149df978c3daa5052bc05b38975d1)，版本 `0.9.5+2026110401`，提交 `3a209900f81149df978c3daa5052bc05b38975d1`。保留 [GPL-3.0 许可证](LICENSE)、版权声明和子项目各自的许可文件。

| 展开目录 | 上游 | 提交 |
| --- | --- | --- |
| `core/Clash.Meta` | chen08209/Clash.Meta | `fea29264f541cba170bb8b7dda84697aa1dbcc3b` |
| `plugins/prism_ui` | chen08209/prism_ui | `cae9a43572bddb9b20b9350ef7fde3f434a758c7` |

从本机已核对的参考副本按 Git 跟踪清单复制，排除嵌套 Git 元数据和上游 Agent（含顶层配置及 `plugins/rust_api/CLAUDE.md`）、IDE 及预提交配置。上游跟踪的 `windows/EnableLoopback.exe` 的 SHA-256 为 `0CCF6F4B2F6E89DDB50B3075FD6B604EF7C0D6B13CE377781D898DCD8F9C91D7`。

根目录 `.gitignore` 只放行 Clash.Meta 的两个公开 TLS 测试夹具 `test/config/example.org.pem` 和 `test/config/example.org-key.pem`，摘要见对应规则。不要用本地证书替换它们。上游 `07-flclash-go/.gitignore` 的 `docs/` 规则仍会忽略 `core/Clash.Meta/docs/config.yaml` 和 `logo.png`，本地参考副本有这两个文件，普通 Git 克隆不包含它们。

## 扩展包与调用约定

M1 仅安装和管理文件，不执行 JS。宿主在单个写入 isolate 内使用 `ExtensionInstaller.forAppData(appDataDir)`，目录默认为 `<appDataDir>/extensions`。注册表与每个扩展的 KV 独立写入。KV 上限按整份 JSON 编成 UTF-8 后的字节数计算。

最小包把 `manifest.json` 和 `main.js` 放在同一目录。ZIP 支持直接打包或套一层根目录，限单卷 ZIP32、STORE 或 DEFLATE、256 项、输入与解包各 16 MiB。摘要针对原始 ZIP 字节，本地目录则对按相对路径排序的文件摘要表做 SHA-256。

```json
{
  "id": "org.example.demo",
  "name": "示例",
  "description": "扩展包格式示例",
  "version": "1.0.0",
  "apiVersion": "1",
  "entry": "main.js",
  "permissions": ["storage:kv"],
  "settings": [{"key": "show", "type": "boolean", "label": "显示", "defaultValue": true}],
  "actions": [{"id": "reset", "label": "重置", "confirmText": "重置设置？"}]
}
```

- 商店索引与包独立，见 `lib/extensions/store_index.dart`。用 `fetchStoreIndex(url, subscribe: true)` 订阅；刷新会更新同一 URL 的时间。GitHub 仓库取最新 Release 的首个 ZIP，多平台包可直接指定资产地址。
- 所有安装入口支持 `previewOnly: true`。核对来源、摘要和新增权限后，调用 `installPreview(preview, grantedPermissions: approved, settings: values)`，直接提交已预览的字节。首次缺权限时保持禁用，升级缺权限时抛错。必填且无默认值的设置须在提交时提供。
- 下载器在首跳和每次跳转时检查 URL 和全部 DNS 地址。Mihomo Fake-IP 网段只允许出现在域名解析结果中。直连和 HTTP 代理 CONNECT 都固定已校验地址，TLS 按原域名验证。
- 同 ID 更新还要核对 `originKey`。GitHub 绑定仓库及包内发布者信息，商店绑定实际索引 URL、下载源、仓库与作者。本地目录、ZIP、无索引地址和旧版无来源记录均不自动继承信任。摘要校验不能证明发布者身份。
- 若预览的 `originChanged` 为真，提交时须同时传入 `allowOriginChange: true` 和完整的 `grantedPermissions`。换源成功后重置设置、清除旧 KV 并保持禁用。卸载保留的 KV 也核对来源。注册表提交失败时回滚旧包及 KV，断电中断不保证跨文件事务恢复。
- 通过 `registry.configure` 调整授权、设置和启用状态。宿主只从 `activeExtensions` 读取运行清单，安全模式不改写单包开关。`uninstall` 默认保留 KV，指定 `purgeKv: true` 才清除。

## Windows x64

在仓库根目录用 PowerShell 7 依次执行。需要 Visual Studio C++ 桌面工具链、Go、Rust MSVC 和 Flutter。脚本会自动探测 `..\_sdk\flutter`、`.\.tmp\flutter`、`$env:FLUTTER_ROOT` 或 `PATH` 中的 Flutter，也可用 `-FlutterSdk` 显式指定 SDK 根目录。构建和测试限两路并发，关闭开发者模式时脚本会为插件建立目录联接。

```powershell
pwsh -NoProfile -File tool\test-bundle-integrity.ps1
pwsh -NoProfile -File tool\test-build-safety.ps1
pwsh -NoProfile -File tool\build-windows.ps1 -CheckOnly
pwsh -NoProfile -File tool\build-windows.ps1 -Mode Release
pwsh -NoProfile -File tool\test-windows-sandbox.ps1
```

### L1 测试边界

`-CheckOnly` 运行 Windows 兼容适配套件。原版直跑不带覆盖层，也不替换测试文件。原版在本机遇到以下差异，适配仅用于检查，不进入 Release。

- Go 直接运行 `go vet`。原版 `core` 测试遇到 Bolt 文件占用和分隔符断言失败。仅 `go test` 使用 `-overlay` 管理独立缓存生命周期，并在断言中调用 `filepath.ToSlash`。此处没有运行嵌套的 Clash.Meta 集成测试。
- Helper 默认及 Windows 服务特性、Rust API 均直接运行上游测试。仅本次 Rust 临时目录在创建时标记为 Low，供测试程序写入样本。Rust API 测试关闭调试符号以避免 MSVC D8050。
- Flutter 直接运行 analyze 和全部 test/extensions/ 测试与选定桌面测试（含深链、发布资产、更新命名、关于页和手动检查更新），两个文件使用临时副本。Helper 模拟客户端显式传入模拟地址，避免访问未初始化的注册表桥接。窗口特效断言核对 `mica → blur → mica`，上游预期四次。每处替换必须恰好命中一次。

检查脚本生成的临时文件放在 `build/flclash-go-check-<GUID>/`，退出时仅清理本次目录。SDK 和编译缓存保留。

### Release 与 L2

默认构建 `build/windows/x64/runner/Release`，加 `-Debug` 可切换 Debug。脚本还原 Flutter 重写的跟踪文件，核对产物、Core 清单及辅助程序摘要。`bundle-integrity.ps1` 仅在目标产物树内设置 Medium 标签。正常执行和进入脚本异常处理时，通过 `finally` 恢复临时 DACL 并核验。强杀进程或断电可能打断恢复。

L2 需要支持 `wsb.exe` 的 Windows Sandbox。只读映射 Release，在离线访客内复制后仅给测试进程设置 `RILLVIAGO_ACCEPT_DISCLAIMER=1`。验证窗口绘制、响应、Core 子进程、数据库、启动日志和访客代理状态。只停止本次启动返回的可信实例，复查列表后清理结果。无法确认停止时告警并保留目录。此检查不验证联网、接管或正常退出。禁止直接在宿主机运行产物。
