#requires -Version 7.0
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\bundle-integrity.ps1"
$base = Join-Path (Split-Path $PSScriptRoot) 'build'
if (!(Test-Path -LiteralPath $base)) { New-Item -ItemType Directory -Path $base | Out-Null }
if ((Get-Item -LiteralPath $base -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw '拒绝临时目录链接' }
$fixturePath = Join-Path $base "flclash-mic-$([guid]::NewGuid().ToString('N'))"
$nested = Join-Path $fixturePath 'nested'
$leaf = Join-Path $nested 'sample.txt'
$link = Join-Path $fixturePath 'junction'
New-Item -ItemType Directory -Path $fixturePath | Out-Null
try {
    New-Item -ItemType Directory -Path $nested | Out-Null
    Set-Content -LiteralPath $leaf 'sample'
    $before = @{}
    foreach ($target in $fixturePath,$nested,$leaf) { $before[$target] = (Get-Acl -LiteralPath $target).Sddl }
    function Assert-Restored {
        foreach ($target in $before.Keys) {
            if ((Get-Acl -LiteralPath $target).Sddl -cne $before[$target]) { throw "权限未恢复 $target" }
        }
    }
    New-Item -ItemType Junction -Path $link -Target $nested | Out-Null
    try {
        Set-FlClashBundleIntegrity $fixturePath
        throw '联接未拒绝'
    } catch { if ("$_" -notmatch '拒绝链接') { throw } }
    finally { [IO.Directory]::Delete($link) }
    Assert-Restored
    foreach ($failAt in $fixturePath,$nested,$leaf) {
        try {
            Set-FlClashBundleIntegrity $fixturePath -AfterGrant {
                param($current)
                if ($current.Path -ne $failAt) { return }
                try { $current.Verify(); throw '未发现残留授权' }
                catch { if ("$_" -notmatch '显式 WRITE_OWNER' -or !"$($_)".Contains($failAt)) { throw } }
                try { [IO.Directory]::Move($fixturePath, "$fixturePath-renamed"); throw '允许替换目录' }
                catch [IO.IOException] { }
                throw '授权后注入失败'
            }
            throw '未触发异常'
        } catch { if ("$_" -notmatch '授权后注入失败') { throw } }
        Assert-Restored
    }
    Set-FlClashBundleIntegrity $fixturePath
    Assert-Restored
    $output = icacls $fixturePath /T
    if ($LASTEXITCODE -or ($output -match 'Medium Mandatory Level').Count -ne 3) { throw '标签异常' }
    Write-Host '联接拒绝、目录锁定、根及子项异常恢复、残留检测、Medium 均通过'
} finally {
    [IO.File]::Delete($leaf)
    if ([IO.Directory]::Exists($nested)) { [IO.Directory]::Delete($nested) }
    [IO.Directory]::Delete($fixturePath)
}
