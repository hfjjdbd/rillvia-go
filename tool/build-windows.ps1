#requires -Version 7.0
param([string]$FlutterSdk, [switch]$Debug, [switch]$CheckOnly, [ValidateSet('Release','Debug')][string]$Mode)
if ($Mode -eq 'Release' -and $Debug) { throw '构建模式冲突' }
if ($Mode -eq 'Debug') { $Debug = $true }
$ErrorActionPreference = 'Stop'
if (!$IsWindows -or [Runtime.InteropServices.RuntimeInformation]::OSArchitecture -ne 'X64') {
    throw '需要 Windows x64'
}
$project = Split-Path -Parent $PSScriptRoot
if (!$FlutterSdk) {
    foreach ($candidate in @(
        (Join-Path (Split-Path -Parent $project) '_sdk\flutter'),
        (Join-Path $project '.tmp\flutter'),
        $env:FLUTTER_ROOT
    )) {
        if ($candidate -and (Test-Path -LiteralPath "$candidate\bin\flutter.bat")) {
            $FlutterSdk = $candidate
            break
        }
    }
}
$flutter = if ($FlutterSdk) { (Get-Item -LiteralPath "$FlutterSdk\bin\flutter.bat").FullName }
           else { (Get-Command flutter.bat -CommandType Application).Source }
$limits = @{
    PATH = "$(Split-Path $flutter);$env:USERPROFILE\.cargo\bin;$env:PATH"
    GOMAXPROCS = '2'
    GOFLAGS = '-p=2'
    CGO_ENABLED = '0'
    CARGO_BUILD_JOBS = '2'
    CARGO_INCREMENTAL = '0'
    CMAKE_BUILD_PARALLEL_LEVEL = '2'
    MSBUILDDISABLENODEREUSE = '1'
    NUMBER_OF_PROCESSORS = '2'
    CL_MPCount = '2'
    _CL_ = '/MP1'
    RUST_TEST_THREADS = '2'
    FLUTTER_SUPPRESS_ANALYTICS = 'true'
    ALL_PROXY = $null
}
. "$PSScriptRoot\build-safety.ps1"
$run = $null
$previous = @{}
$timer = [Diagnostics.Stopwatch]::StartNew()

function Initialize-FlClashPluginLinks {
    # 开发者模式关闭时，Flutter 生成的插件清单仍然可用。只在临时目录内创建目录联接。
    $manifest = if (Test-Path -LiteralPath '.flutter-plugins-dependencies') {
        Get-Content -Raw -LiteralPath '.flutter-plugins-dependencies' | ConvertFrom-Json
    }
    foreach ($platform in 'windows','linux') {
        $base = Join-Path $project "$platform\flutter\ephemeral\.plugin_symlinks"
        Invoke-FlClashDirectory $project $base -Create {
            foreach ($plugin in $manifest.plugins.$platform) {
                if ($plugin.name -notmatch '^\w+$') { throw '插件名无效' }
                $link = Join-Path $base $plugin.name
                $existing = Get-Item -LiteralPath $link -Force -ErrorAction SilentlyContinue
                $target = [IO.Path]::GetFullPath($plugin.path).TrimEnd('\')
                if ($existing) {
                    if ($existing.LinkType -notin 'Junction','SymbolicLink') { throw "插件路径冲突 $link" }
                    if ($existing.Target.TrimEnd('\') -eq $target) { continue }
                    if ($existing.LinkType -ne 'Junction') { throw "插件链接冲突 $link" }
                    [IO.Directory]::Delete($link)
                }
                New-Item -ItemType Junction -Path $link -Target $target | Out-Null
            }
        }
    }
}

# Flutter 会重写已入库的本地化代理和各平台注册表，退出时还原调用前的字节。
$generated = @('lib/l10n/l10n.dart','macos/Flutter/GeneratedPluginRegistrant.swift')
foreach ($platform in 'windows','linux') {
    foreach ($file in 'generated_plugin_registrant.cc','generated_plugin_registrant.h','generated_plugins.cmake') {
        $generated += "$platform/flutter/$file"
    }
}
$saved = @{}
foreach ($path in $generated) {
    $full = Join-Path $project $path
    Invoke-FlClashDirectory $project (Split-Path $full) {
        $saved[$full] = [FlClash.BundleHandle+Snapshot]::new($full)
    }
}
Push-Location $project
try {
    foreach ($key in $limits.Keys) {
        $previous[$key] = [Environment]::GetEnvironmentVariable($key)
        [Environment]::SetEnvironmentVariable($key, $limits[$key])
    }
    Get-Command go.exe,cargo.exe,rustc.exe -CommandType Application | Out-Null
    Initialize-FlClashPluginLinks
    $pub = & $flutter pub get --enforce-lockfile 2>&1
    if ($LASTEXITCODE -and "$pub" -match 'requires symlink support') {
        Initialize-FlClashPluginLinks
        $pub = & $flutter pub get --enforce-lockfile 2>&1
    }
    if ($LASTEXITCODE) { $pub | Select-Object -Last 12 | Out-Host; throw 'flutter pub get 失败' }
    Initialize-FlClashPluginLinks
    if ($CheckOnly) {
        function Invoke-FlClashCheck([string]$Tool, [string[]]$Arguments) {
            Write-Host "L1 $([IO.Path]::GetFileName($Tool)) $Arguments"
            & $Tool @Arguments
            if ($LASTEXITCODE) { throw "检查失败 $Tool $Arguments" }
        }
        $run = New-FlClashCheckDirectory
        $suite = $run.Directory.Path
        $previous['TEMP'] = $env:TEMP
        $previous['TMP'] = $env:TMP
        $env:TEMP = $env:TMP = $suite
        Push-Location core
        try {
            Invoke-FlClashCheck go @('vet','-p','2','./...')
            Invoke-FlClashCheck go @('test','-p','2','-count=1','./...')
        } finally { Pop-Location }
        $cargoTemp = Join-Path $suite 'cargo-temp'
        [FlClash.BundleHandle]::CreateCheckDirectory($cargoTemp,$true)
        $env:TEMP = $env:TMP = $cargoTemp
        Invoke-FlClashCheck cargo @('test','--jobs','2','--locked','--manifest-path','services/helper/Cargo.toml')
        Invoke-FlClashCheck cargo @('test','--jobs','2','--locked','--manifest-path','services/helper/Cargo.toml','--features','windows-service')
        # rquickjs-sys 的 C 源在 MSVC /Z7 下会触发 D8050，仅关闭桥接库测试调试符号。
        $previous['CARGO_PROFILE_TEST_DEBUG'] = $env:CARGO_PROFILE_TEST_DEBUG
        $env:CARGO_PROFILE_TEST_DEBUG = '0'
        Invoke-FlClashCheck cargo @('+stable','test','--jobs','2','--locked','--manifest-path','plugins/rust_api/rust/Cargo.toml')
        $env:TEMP = $previous['TEMP']
        $env:TMP = $previous['TMP']
        Invoke-FlClashCheck $flutter @('analyze','--no-pub')
        # 平台适配已进入测试本身，直接运行原件。
        $tests = @('test/main_test.dart','test/pages/error_test.dart','test/common/window_test.dart',
            'test/common/tray_test.dart','test/common/launch_test.dart','test/common/lock_test.dart',
            'test/common/protocol_test.dart','test/common/path_test.dart','test/common/proxy_test.dart',
            'test/common/task_tun_override_test.dart','test/common/task_dns_override_test.dart',
            'test/common/task_general_override_test.dart','test/core/protocol_contract_test.dart',
            'test/models/config_test.dart','test/core/desktop/helper_client_test.dart','test/manager/window_manager_test.dart')
        $tests += 'test/common/font_test.dart','test/common/link_test.dart','test/common/release_asset_test.dart','test/common/app_update_test.dart'
        $extensionTests = @(Get-ChildItem test/extensions -File -Recurse -Filter '*_test.dart')
        foreach ($name in 'installer_test.dart','catalog_test.dart','runtime_test.dart','native_test.dart','page_test.dart','provider_test.dart','batch_test.dart','ledger_test.dart','quota_safety_test.dart','smart_entry_test.dart','direct_fallback_test.dart','showcase_e2e_test.dart') {
            if ($name -notin $extensionTests.Name) { throw "缺少扩展测试 $name" }
        }
        $extensionUi = @(Get-ChildItem lib/views/extensions -Recurse -File -Filter '*.dart') +
            @(Get-ChildItem lib/providers -File -Filter 'extensions*.dart') +
            @(Get-Item -LiteralPath 'lib/extensions/smart_entry.dart','lib/extensions/direct_fallback.dart','lib/manager/connectivity_manager.dart','test/extensions/smart_entry_test.dart','test/extensions/direct_fallback_test.dart','extensions/net-adapt/manifest.json','extensions/net-adapt/dist/index.js','extensions/net-adapt/README.md','lib/views/dashboard/widgets/extension_cards.dart','plugins/prism_ui/lib/linear_progress.dart')
        if (!$extensionUi.Count -or ($extensionUi | Select-String -CaseSensitive '(?i:webview)|package:flutter/material\.dart|Color\s*\(\s*0x|Colors\.|BorderRadius\.|BoxShadow\(')) {
            throw '扩展页缺失或含硬编码样式'
        }
        Invoke-FlClashCheck $flutter (@('test','--no-pub','--concurrency=1','--reporter=expanded',
            'test/widgets/update_dialog_test.dart') + $extensionTests.FullName)
        Invoke-FlClashCheck $flutter @('test','--no-pub','--concurrency=1','--reporter=expanded',
            '--name','静态来源失败保留活动配置','test/providers/setup_action_test.dart')
        $tests += Get-ChildItem test/core/desktop -Filter '*_test.dart' |
            Where-Object Name -ne 'helper_client_test.dart' | ForEach-Object FullName
        Invoke-FlClashCheck $flutter (@('test','--no-pub','--concurrency=2','--reporter=expanded') + $tests)
        Invoke-FlClashCheck $flutter @('test','--no-pub','--concurrency=2','--reporter=expanded',
            '--name','about view',
            'test/widgets/uncovered_views_test.dart')
        return
    }
    $mode = if ($Debug) { 'Debug' } else { 'Release' }
    $flag = '--' + $mode.ToLowerInvariant()
    $defines = @()
    if (!$Debug) { $defines += '--dart-define=APP_ENV=stable' }
    & $flutter build windows $flag --no-pub @defines
    if ($LASTEXITCODE) { throw "Windows $mode 构建失败" }

    $bundle = Join-Path $project "build\windows\x64\runner\$mode"
    $files = @('RillviaGo.exe','RillviaGoCore.exe','RillviaGoHelperService.exe','rust_api.dll',
        'flutter_windows.dll','EnableLoopback.exe','manifest.json','data\icudtl.dat','data\flutter_assets\AssetManifest.bin')
    if (!$Debug) {
        $files += 'data\app.so','data\flutter_assets\NativeAssetsManifest.json','sqlite3.dll',
            'msvcp140.dll','vcruntime140.dll','vcruntime140_1.dll','dartjni.dll',
            'dynamic_color_plugin.dll','file_selector_windows_plugin.dll','url_launcher_windows_plugin.dll'
    }
    foreach ($file in $files) {
        $item = Get-Item -LiteralPath (Join-Path $bundle $file)
        if (!$item.Length -or $item.LinkType) { throw "无效产物 $file" }
        Write-Host "$file $($item.Length) B"
    }
    . "$PSScriptRoot\bundle-integrity.ps1"
    Set-FlClashBundleIntegrity -Directory $bundle
    $icacls = "$env:SystemRoot\System32\icacls.exe"
    $tree = @(& $icacls $bundle /T)
    $count = 1 + @(Get-ChildItem -LiteralPath $bundle -Force -Recurse).Count
    $medium = @($tree -match 'Medium Mandatory Level|S-1-16-8192\b').Count
    $low = @($tree -match 'Low Mandatory Level|S-1-16-4096\b').Count
    if ($LASTEXITCODE -or $medium -ne $count -or $low) { throw "完整性异常 Medium=$medium/$count Low=$low" }
    # 上面的 Set-FlClashBundleIntegrity 已逐项 Verify，发现显式 WRITE_OWNER 即抛错。
    Write-Host "Medium=$medium/$count Low=$low explicit WRITE_OWNER=0"
    foreach ($name in 'RillviaGo.exe','RillviaGoCore.exe','RillviaGoHelperService.exe','EnableLoopback.exe') {
        $labels = & $icacls (Join-Path $bundle $name)
        if ($LASTEXITCODE -or $labels -match 'Low Mandatory Level|S-1-16-4096\b' -or
            !($labels -match 'Medium Mandatory Level|S-1-16-8192\b')) {
            throw "$name 未确认 Medium 完整性"
        }
        Write-Host "$name Medium Mandatory Level"
    }
    if ((Get-FileHash "$bundle\EnableLoopback.exe").Hash -ne '0CCF6F4B2F6E89DDB50B3075FD6B604EF7C0D6B13CE377781D898DCD8F9C91D7') {
        throw 'EnableLoopback 摘要异常'
    }
    $manifest = Get-Content -Raw -LiteralPath "$bundle\manifest.json" | ConvertFrom-Json
    if ((Get-FileHash "$bundle\RillviaGoCore.exe").Hash -ne $manifest.coreSha256) { throw 'Core 摘要异常' }
    foreach ($name in 'RillviaGoCore.exe','RillviaGoHelperService.exe','manifest.json') {
        if ((Get-FileHash "$bundle\$name").Hash -ne (Get-FileHash "$project\libclash\windows\$name").Hash) {
            throw "安装副本摘要不一致 $name"
        }
    }
    $version = [Diagnostics.FileVersionInfo]::GetVersionInfo("$bundle\RillviaGo.exe")
    $expected = @{CompanyName='dev.rillvia.go'; ProductName='Rillvia Go'; FileDescription='汐径 Go (Rillvia Go)'; ProductVersion='0.9.5+2026110401'
                  InternalName='rillvia_go'; OriginalFilename='RillviaGo.exe'}
    foreach ($field in $expected.Keys) {
        if ($version.$field -cne $expected[$field]) { throw "版本资源不匹配 $field $($version.$field)" }
        Write-Host "$field = $($version.$field)"
    }
    Write-Host "Core SHA256 $($manifest.coreSha256)"
    Write-Host "产物 $bundle"
} finally {
    foreach ($key in $previous.Keys) { [Environment]::SetEnvironmentVariable($key, $previous[$key]) }
    Pop-Location
    $failures = @()
    try { Restore-FlClashFiles $project $saved } catch { $failures += "$_" }
    if ($run) {
        try { Remove-FlClashCheckDirectory $run } catch { $failures += "$_" }
    }
    if ($failures) { throw ($failures -join [Environment]::NewLine) }
    Write-Host "构建用时 $($timer.Elapsed)"
}
