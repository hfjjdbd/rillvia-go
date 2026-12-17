#requires -Version 7.0
$ErrorActionPreference = 'Stop'
if (!$IsWindows -or ![Environment]::Is64BitProcess) { throw '需要 Windows x64 PowerShell 7' }
$project = Split-Path -Parent $PSScriptRoot
$cli = (Get-Command wsb.exe -CommandType Application).Source
$instance = $null

function Assert-RillviaGoDirectory([string]$Path) {
    $dir = Get-Item -LiteralPath $Path -Force
    if (!$dir.PSIsContainer -or $dir.LinkType -or ($dir.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "拒绝映射 $Path"
    }
}
function Invoke-RillviaGoSandbox([string[]]$Command, [int]$Seconds = 45) {
    $start = [Diagnostics.ProcessStartInfo]::new($cli)
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    foreach ($argument in ($Command + '--raw')) { $start.ArgumentList.Add($argument) }
    $process = [Diagnostics.Process]::Start($start)
    try {
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        if (!$process.WaitForExit(1000 * $Seconds)) {
            $process.Kill()
            throw "wsb $($Command[0]) 超时 $Seconds 秒"
        }
        if (!$stdout.Wait(3000) -or !$stderr.Wait(3000)) { throw "wsb $($Command[0]) 输出超时" }
        if ($process.ExitCode) { throw "wsb $($Command[0]) 失败 $($process.ExitCode) $($stderr.Result)" }
        if ($stdout.Result.Trim()) { ConvertFrom-Json -InputObject $stdout.Result -NoEnumerate }
    } finally { $process.Dispose() }
}
function Get-RillviaGoSandboxIds {
    $list = Invoke-RillviaGoSandbox @('list')
    if ($list.WindowsSandboxEnvironments -isnot [array]) { throw '沙盒列表格式异常' }
    foreach ($entry in $list.WindowsSandboxEnvironments) {
        if ($entry.Id -isnot [string]) { throw '沙盒列表缺少 ID' }
        [guid]::ParseExact($entry.Id,'D').ToString('D')
    }
}
function Test-RillviaGoLogin {
    try {
        $result = Invoke-RillviaGoSandbox @('exec','--id',$instance,'--run-as','ExistingLogin',
            '--command','cmd.exe /D /C "echo %USERNAME% > C:\Results\user.txt"') 10
    } catch { return $false }
    if ($result.ExitCode -ne 0) { return $false }
    $file = Join-Path $outbox 'user.txt'
    (Test-Path -LiteralPath $file) -and (Get-Content -LiteralPath $file -Raw).Trim() -eq 'WDAGUtilityAccount'
}

$bundle = $project
Assert-RillviaGoDirectory $bundle
foreach ($part in 'build','windows','x64','runner','Release') {
    $bundle = Join-Path $bundle $part
    Assert-RillviaGoDirectory $bundle
}
foreach ($entry in Get-ChildItem -LiteralPath $bundle -Force -Recurse) {
    if ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw '拒绝映射重解析点' }
    if (!$entry.PSIsContainer -and $entry.DirectoryName -eq $bundle -and
        $entry.Name -notmatch '^(RillviaGo(Core|HelperService)?|EnableLoopback)\.exe$|^[\w.-]+\.dll$|^manifest\.json$') {
        throw "Release 根目录存在未知文件 $($entry.Name)"
    }
    if ($entry.PSIsContainer -and $entry.Parent.FullName -eq $bundle -and $entry.Name -ne 'data') { throw '未知目录' }
}
foreach ($file in 'RillviaGo.exe','RillviaGoCore.exe','RillviaGoHelperService.exe','rust_api.dll','data\app.so') {
    if (!(Test-Path -LiteralPath "$bundle\$file" -PathType Leaf)) { throw "缺少 $file" }
}
$base = Join-Path $project 'build'
Assert-RillviaGoDirectory $base
$outbox = Join-Path $base "rillviago-l2-$([guid]::NewGuid().ToString('N'))"
# 仅交给 wsb exec。访客身份及计算机名检查通过前禁止运行客户端。
$guest = @'
$ErrorActionPreference = 'Stop'
if ($env:USERNAME -ne 'WDAGUtilityAccount' -or $env:COMPUTERNAME -eq 'HOST_NAME') { throw 'guest only' }
$report = [ordered]@{ stage='baseline'; ok=$false }
function Save-Report {
    $report | ConvertTo-Json | Set-Content -Encoding UTF8 -LiteralPath 'C:\Results\result.json'
}
function Get-ProxySnapshot {
    $item = Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
    if ($item.ProxyEnable -or $item.AutoConfigURL) { throw 'proxy enabled' }
    @($item.ProxyEnable,$item.ProxyServer,$item.ProxyOverride,$item.AutoConfigURL) | ConvertTo-Json -Compress
}

try {
    if (Get-Process 'RillviaGo*' -ErrorAction SilentlyContinue) { throw 'unexpected process' }
    $dataDir = "$env:APPDATA\dev.rillvia.go"
    if (Test-Path $dataDir) { throw 'not clean' }
    $baseline = Get-ProxySnapshot
    $release = 'C:\RillviaGoLab'
    if (Test-Path $release) { throw 'unexpected directory' }
    Copy-Item -LiteralPath 'C:\Release' -Destination $release -Recurse
    $exe = Join-Path $release 'RillviaGo.exe'
    $report.stage = 'launch'
    Save-Report
    Add-Type -AssemblyName System.Drawing
    Add-Type -MemberDefinition @"
[System.Runtime.InteropServices.DllImport("user32.dll")]
public static extern bool GetWindowRect(IntPtr h, out System.Drawing.Rectangle r);
[System.Runtime.InteropServices.DllImport("user32.dll")]
public static extern bool IsWindowVisible(IntPtr h);
[System.Runtime.InteropServices.DllImport("user32.dll")]
public static extern bool IsIconic(IntPtr h);
"@ -Name Window -Namespace RillviaGoLab -ReferencedAssemblies System.Drawing
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $start = New-Object Diagnostics.ProcessStartInfo
    $start.FileName = $exe
    $start.WorkingDirectory = $release
    $start.UseShellExecute = $false
    # 仅在离线访客的这个进程启用上游无人值守启动选项，否则声明页不会启动 Core。
    $start.EnvironmentVariables['RILLVIAGO_ACCEPT_DISCLAIMER'] = '1'
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $app = [Diagnostics.Process]::Start($start)
    $null = $app.Handle
    $outputText = $app.StandardOutput.ReadToEndAsync()
    $errorText = $app.StandardError.ReadToEndAsync()
    $deadline = [DateTime]::Now.AddSeconds(65)
    do {
        Start-Sleep -Milliseconds 400
        $app.Refresh()
        if ($app.HasExited) { $report.launchExit = $app.ExitCode; throw 'early exit' }
        $report.window = $app.MainWindowHandle -ne 0 -and $app.MainWindowTitle -eq 'Rillvia Go'
        $cores = @(Get-Process -Name RillviaGoCore -ErrorAction SilentlyContinue)
        $report.core = $cores.Count -eq 1
        $report.database = (Test-Path "$dataDir\database.sqlite") -and (Test-Path "$dataDir\RillviaGo.lock")
        if ((Get-ProxySnapshot) -ne $baseline) { throw 'startup proxy changed' }
        if ([DateTime]::Now -ge $deadline) { throw 'startup timeout' }
    } until ($report.window -and $report.database -and $report.core)
    $null = $cores[0].Handle
    $report.launchMs = $timer.ElapsedMilliseconds
    $report.stage = 'stability'
    Start-Sleep -Seconds 5
    $app.Refresh()
    $hwnd = $app.MainWindowHandle
    if ($app.HasExited -or $cores[0].HasExited -or !$app.Responding -or
        ![RillviaGoLab.Window]::IsWindowVisible($hwnd) -or [RillviaGoLab.Window]::IsIconic($hwnd)) {
        throw 'not stable'
    }
    $core = Get-CimInstance Win32_Process -Filter "ProcessId=$($cores[0].Id)"
    if ($core.ParentProcessId -ne $app.Id -or $core.ExecutablePath -ne "$release\RillviaGoCore.exe") {
        throw 'unexpected core'
    }
    $report.appPid = $app.Id
    $report.corePid = $core.ProcessId
    $report.title = $app.MainWindowTitle
    $rect = New-Object Drawing.Rectangle
    if (![RillviaGoLab.Window]::GetWindowRect($hwnd,[ref]$rect)) { throw 'window bounds' }
    $w = $rect.Width - $rect.X - 24
    $h = $rect.Height - $rect.Y - 56
    if ($w -lt 300 -or $h -lt 200) { throw 'window too small' }
    $image = New-Object Drawing.Bitmap($w,$h)
    $graphics = [Drawing.Graphics]::FromImage($image)
    try {
        $graphics.CopyFromScreen(($rect.X+12),($rect.Y+44),0,0,$image.Size)
        $colors = @{}
        for ($x=0; $x -lt $w; $x+=6) {
            for ($y=0; $y -lt $h; $y+=6) { $colors[$image.GetPixel($x,$y).ToArgb()] = $true }
        }
        $report.colors = $colors.Count
        if ($colors.Count -lt 20) { throw 'empty window' }
    } finally {
        $graphics.Dispose()
        $image.Dispose()
    }
    if ($app.HasExited -or $cores[0].HasExited -or (Get-ProxySnapshot) -ne $baseline) { throw 'unstable' }
    # 原版没有专用退出命令。采样后只结束访客内本次进程，等重定向管道关闭。
    $report.stage = 'logs'
    $app.Kill()
    if (!$app.WaitForExit(10000)) { throw 'app timeout' }
    if (!$cores[0].WaitForExit(5000)) { $cores[0].Kill() }
    if (!$outputText.Wait(5000) -or !$errorText.Wait(5000)) { throw 'logs unavailable' }
    if (($outputText.Result + $errorText.Result) -match 'errno\s*=\s*5\b|access is denied|unhandled exception|startup failed|panic:|fatal error') {
        throw 'runtime error'
    }
    if ((Test-Path "$env:APPDATA\com.follow\clash") -or (Test-Path "$env:APPDATA\dev.rillvia")) { throw 'foreign data' }
    $report.protocol = (Get-Item 'HKCU:\Software\Classes\rillviago\shell\open\command').GetValue('') -eq ('"' + $exe + '" "%1"')
    if (!$report.protocol) { throw 'protocol' }
    $report.stage = 'complete'
    $report.ok = $true
} catch {
    $report.line = $_.InvocationInfo.ScriptLineNumber
    $report.errorType = $_.Exception.GetType().Name
    if ($_.Exception.Message -match '^[A-Za-z ]{1,50}$') { $report.reason = $_.Exception.Message }
} finally { Save-Report }
if (!$report.ok) { exit 1 }
'@

function Remove-RillviaGoOutbox {
    # 只删除本次创建且名称已知的普通文件，不递归、不跟随链接。
    Assert-RillviaGoDirectory $base
    Assert-RillviaGoDirectory $outbox
    $dir = Get-Item -LiteralPath $outbox -Force
    if ($dir.Parent.FullName -ne $base -or $dir.Name -notmatch '^rillviago-l2-[0-9a-f]{32}$') {
        throw '拒绝清理非预期路径'
    }
    foreach ($entry in Get-ChildItem -LiteralPath $outbox -Force) {
        if ($entry.PSIsContainer -or ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
            $entry.Name -notin 'user.txt','guest.ps1','result.json') { throw '拒绝清理未知结果' }
        [IO.File]::Delete($entry.FullName)
    }
    [IO.Directory]::Delete($outbox)
    Write-Host '已清理临时结果目录'
}

$attempted = $false
$connection = $null
$failures = @()
New-Item -ItemType Directory -Path $outbox | Out-Null
try {
    Assert-RillviaGoDirectory $outbox
    $before = @(Get-RillviaGoSandboxIds)
    if ($before.Count) { throw '已有沙盒运行，请先结束后再串行验收' }
    $config = '<Configuration><VGpu>Disable</VGpu><Networking>Disable</Networking><ClipboardRedirection>Disable</ClipboardRedirection><AudioInput>Disable</AudioInput><VideoInput>Disable</VideoInput><PrinterRedirection>Disable</PrinterRedirection><MemoryInMB>3072</MemoryInMB></Configuration>'
    $attempted = $true
    $created = Invoke-RillviaGoSandbox @('start','--config',$config) 90
    if ($created -is [array] -or $created.Id -isnot [string]) { throw '无法确认新建沙盒 ID' }
    $id = [guid]::ParseExact($created.Id,'D')
    if ($id -eq [guid]::Empty -or $id.ToString('D') -in $before) { throw '沙盒 ID 无效' }
    $instance = $id.ToString('D')
    Invoke-RillviaGoSandbox @('share','--id',$instance,'-f',$bundle,'-s','C:\Release') | Out-Null
    Invoke-RillviaGoSandbox @('share','--id',$instance,'-f',$outbox,'-s','C:\Results','--allow-write') | Out-Null
    $connection = Start-Process -PassThru -FilePath $cli -ArgumentList @('connect','--id',$instance) -WindowStyle Hidden
    $deadline = [DateTime]::Now.AddSeconds(80)
    while (!(Test-RillviaGoLogin)) {
        if ([DateTime]::Now -ge $deadline) { throw '沙盒登录超时' }
        Start-Sleep -Milliseconds 800
    }
    # 冷启动脚本也用文件传入，避免 Base64 编码后超过 Windows 命令行长度。
    $guest.Replace('HOST_NAME',$env:COMPUTERNAME) | Set-Content -Encoding utf8BOM -LiteralPath "$outbox\guest.ps1"
    $command = 'powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File C:\Results\guest.ps1'
    $result = Invoke-RillviaGoSandbox @('exec','--id',$instance,'--run-as','ExistingLogin','--command',$command) 150
    $summary = Get-Content -LiteralPath "$outbox\result.json" -Raw | ConvertFrom-Json
    $summary | Format-List
    if ($result.ExitCode -ne 0 -or $summary.ok -ne $true) { throw "验收失败 $($summary.stage)" }
} catch {
    $failures += "验收异常 $_"
} finally {
    $stopped = !$attempted
    if ($instance) {
        try { Invoke-RillviaGoSandbox @('stop','--id',$instance) | Out-Null }
        catch { $failures += "停止沙盒失败 $_" }
    }
    if ($attempted) {
        try {
            $remaining = @(Get-RillviaGoSandboxIds)
            if ($instance) {
                $stopped = $instance -notin $remaining
                if ($stopped) { Write-Host "已确认本次沙盒 $instance 已销毁" }
            } else {
                Write-Warning "启动未返回可信 ID，不停止任何实例。现存 ID [$remaining]"
                $stopped = $remaining.Count -eq 0
            }
        } catch { $failures += "复查沙盒列表失败 $_" }
    }
    # connect 在登录期间异步运行，退出时只回收本次启动的 CLI 进程。
    if ($connection) {
        try {
            if (!$connection.WaitForExit(3000)) { $connection.Kill() }
        } catch { $failures += "清理连接进程失败 $_" }
        finally { $connection.Dispose() }
    }
    if ($stopped) {
        try { Remove-RillviaGoOutbox } catch { $failures += "清理结果目录失败 $outbox $_" }
    } else {
        $message = "未确认本次沙盒已停止，保留结果目录 $outbox"
        Write-Warning $message
        $failures += $message
    }
}
if ($failures) { throw ($failures -join [Environment]::NewLine) }
