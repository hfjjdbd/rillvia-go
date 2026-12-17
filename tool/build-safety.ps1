#requires -Version 7.0
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\bundle-integrity.ps1"

# 逐级打开真实目录，操作结束前不共享删除。只允许在已校验的父目录下补建下一层。
function Invoke-FlClashDirectory([string]$Root, [string]$Path, [scriptblock]$Action, [switch]$Create) {
    $current = [IO.Path]::GetFullPath($Root)
    $relative = [IO.Path]::GetRelativePath($current,[IO.Path]::GetFullPath($Path))
    if ([IO.Path]::IsPathRooted($relative) -or $relative -match '^\.\.(\\|$)') { throw "目录越界 $Path" }
    $locks = [Collections.Generic.Stack[IDisposable]]::new()
    try {
        $locks.Push([FlClash.BundleHandle]::new($current,$true))
        foreach ($part in $relative.Split('\')) {
            if ($part -eq '.') { continue }
            $current = Join-Path $current $part
            if ($Create -and ![IO.Directory]::Exists($current)) {
                New-Item -ItemType Directory -Path $current | Out-Null
            }
            $locks.Push([FlClash.BundleHandle]::new($current,$true))
        }
        & $Action
    } finally {
        while ($locks.Count) { $locks.Pop().Dispose() }
    }
}

function Restore-FlClashFiles([string]$Root, [Collections.IDictionary]$Saved) {
    $errors = @()
    foreach ($file in $Saved.Keys) {
        try {
            Invoke-FlClashDirectory $Root (Split-Path $file) {
                if (!$Saved[$file]) { throw '缺少内存备份' }
                $Saved[$file].Restore($file)
            }
        } catch { $errors += "$file $_" }
    }
    if ($errors) { throw ($errors -join [Environment]::NewLine) }
}

function New-FlClashCheckDirectory {
    $projectRoot = Split-Path $PSScriptRoot
    $base = Join-Path $projectRoot 'build'
    Invoke-FlClashDirectory $projectRoot $base -Create {}
    $path = Join-Path $base "flclash-go-check-$([guid]::NewGuid().ToString('N'))"
    $parentLock = [FlClash.BundleHandle]::new($base,$true)
    try {
        [FlClash.BundleHandle]::CreateCheckDirectory($path,$false)
        $lock = [FlClash.BundleHandle]::new($path,$true)
        return [pscustomobject]@{ Directory=$lock; Parent=$parentLock }
    } catch { $parentLock.Dispose(); throw }
}

function Remove-FlClashCheckDirectory($Run) {
    $base = Join-Path (Split-Path $PSScriptRoot) 'build'
    $dir = [IO.DirectoryInfo]::new($Run.Directory.Path)
    try {
        if ($dir.Parent.FullName -ne $base -or $dir.Name -notmatch '^flclash-go-check-[a-f0-9]{32}$' -or
            $Run.Parent.Path -ne $base -or $dir.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw "拒绝清理非预期目录 $dir"
        }
        foreach ($item in Get-ChildItem -LiteralPath $dir.FullName -Force -Recurse) {
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "拒绝清理重解析点 $item" }
        }
        # 父目录和本次目录仍由句柄锁定，只递归清理其中的内容。
        Get-ChildItem -LiteralPath $dir.FullName -Force | Remove-Item -Force -Recurse
        $Run.Directory.Dispose()
        $dir.Delete()
    } finally {
        $Run.Directory.Dispose()
        $Run.Parent.Dispose()
    }
}

function Write-FlClashNewFile([string]$Path, [string]$Content) {
    $stream = [IO.File]::Open($Path,'CreateNew','Write','None')
    try {
        $bytes = [Text.Encoding]::UTF8.GetBytes($Content)
        $stream.Write($bytes,0,$bytes.Length)
    } finally { $stream.Dispose() }
}

function Replace-FlClashOnce([string]$Source, [string]$Needle, [string]$Replacement) {
    $count = [regex]::Matches($Source,[regex]::Escape($Needle)).Count
    if ($count -ne 1) { throw "预期唯一匹配，实际 $count 项 $Needle" }
    $Source.Replace($Needle,$Replacement)
}
