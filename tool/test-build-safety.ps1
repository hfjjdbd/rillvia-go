#requires -Version 7.0
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\build-safety.ps1"

function Assert-Rejected([scriptblock]$Action, [string]$Pattern) {
    try { & $Action } catch {
        if ("$_" -notmatch $Pattern) { throw }
        return
    }
    throw "未拒绝 $Pattern"
}

$fixture = New-FlClashCheckDirectory
$root = $fixture.Directory.Path
try {
    $cargoTemp = Join-Path $root 'cargo-temp'
    [FlClash.BundleHandle]::CreateCheckDirectory($cargoTemp,$true)
    Assert-Rejected { [FlClash.BundleHandle]::CreateCheckDirectory($cargoTemp,$true) } 'CreateCheckDirectory'
    if (!(icacls $cargoTemp | Select-String 'Low Mandatory Level|S-1-16-4096')) { throw 'Rust 临时目录标签异常' }
    $outside = Join-Path $root 'other'
    $project = Join-Path $root 'project'
    New-Item -ItemType Directory -Path $outside,$project | Out-Null
    Assert-Rejected { Invoke-FlClashDirectory $project $outside {} } '目录越界'
    foreach ($platform in 'windows','linux') {
        $link = Join-Path $project $platform
        New-Item -ItemType Junction -Path $link -Target $outside | Out-Null
        try {
            Assert-Rejected {
                Invoke-FlClashDirectory $project "$link\flutter\ephemeral\.plugin_symlinks" -Create {}
            } '拒绝链接'
            if (Test-Path "$outside\flutter") { throw '联接外部被改写' }
        } finally { [IO.Directory]::Delete($link) }
    }

    $saved = [ordered]@{}
    foreach ($name in 'missing','changed','hardlink','lost','last') {
        $path = Join-Path $project $name
        Write-FlClashNewFile $path 'original'
        $saved[$path] = [FlClash.BundleHandle+Snapshot]::new($path)
    }
    [IO.File]::Delete("$project\missing")
    [IO.File]::Move("$project\changed","$outside\old")
    Write-FlClashNewFile "$project\changed" 'replacement'
    New-Item -ItemType HardLink -Path "$outside\alias" -Target "$project\hardlink" | Out-Null
    Assert-Rejected { Write-FlClashNewFile "$project\hardlink" 'wrong' } 'CreateNew|Open'
    $saved["$project\lost"] = $null
    [IO.File]::WriteAllText("$project\last",'modified')
    Assert-Rejected { Restore-FlClashFiles $project $saved } '(?s)原文件缺失.*文件已替换.*拒绝链接.*缺少内存备份'
    foreach ($name in 'missing','last','hardlink') {
        if ([IO.File]::ReadAllText("$project\$name") -ne 'original') { throw "还原失败 $name" }
    }
    if ([IO.File]::ReadAllText("$project\changed") -ne 'replacement') { throw '误写替换文件' }
    Assert-Rejected { Replace-FlClashOnce 'abc' 'z' 'x' } '实际 0'
    Assert-Rejected { Replace-FlClashOnce 'aa' 'a' 'x' } '实际 2'
} finally { Remove-FlClashCheckDirectory $fixture }
if (Test-Path -LiteralPath $root) { throw '夹具残留' }
Write-Host '目录越界、双平台祖先联接、独占写、硬链接、丢失及替换、继续恢复、唯一匹配与清理通过'
