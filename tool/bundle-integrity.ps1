#requires -Version 7.0
$ErrorActionPreference = 'Stop'
if (!('FlClash.BundleHandle' -as [type])) { Add-Type -Path "$PSScriptRoot\BundleHandle.cs" }

function Set-FlClashBundleIntegrity {
    param([Parameter(Mandatory)][string]$Directory, [scriptblock]$AfterGrant)
    $root = [IO.DirectoryInfo]::new([IO.Path]::GetFullPath($Directory))
    $project = Split-Path -Parent $PSScriptRoot
    $runner = Join-Path $project 'build\windows\x64\runner'
    $temp = Join-Path $project 'build'
    $fixture = $root.Parent.FullName -eq $temp -and $root.Name -match '^flclash-mic-[a-f0-9]{32}$'
    if (!$fixture -and ($AfterGrant -or $root.Parent.FullName -ne $runner -or $root.Name -notin 'Release','Debug')) {
        throw "非预期产物目录 $Directory"
    }
    $parents = [Collections.Generic.Stack[string]]::new()
    for ($d = $root.Parent; $d; $d = $d.Parent) { $parents.Push($d.FullName) }
    $locks = [Collections.Generic.Stack[IDisposable]]::new()
    $items = [Collections.Generic.List[FlClash.BundleHandle]]::new()
    $pending = [Collections.Generic.Queue[string]]::new()
    $pending.Enqueue($root.FullName)
    try {
        foreach ($path in $parents) { $locks.Push([FlClash.BundleHandle]::new($path,$true)) }
        while ($pending.Count) {
            $path = $pending.Dequeue()
            $item = [FlClash.BundleHandle]::new($path,$false)
            $locks.Push($item)
            $items.Add($item)
            if ($item.Directory) {
                foreach ($child in [IO.Directory]::EnumerateFileSystemEntries($path)) { $pending.Enqueue($child) }
            } elseif ($items.Count -eq 1) { throw "不是目录 $path" }
        }

        $errors = [Collections.Generic.List[string]]::new()
        foreach ($item in $items) {
            try {
                $item.Grant()
                if ($AfterGrant) { & $AfterGrant $item }
                $item.Medium()
            } catch {
                $errors.Add("设置失败 $($item.Path) $_")
            } finally {
                try { $item.Restore() } catch { $errors.Add("恢复失败 $($item.Path) $_") }
            }
            if ($errors.Count) { break }
        }
        foreach ($item in $items) {
            try { $item.Verify() } catch { $errors.Add("恢复核验失败 $($item.Path) $_") }
        }
        if ($errors.Count) { throw ($errors -join [Environment]::NewLine) }
        Write-Host "Medium $($items.Count) 项，逐项 DACL 核验通过"
    } finally {
        while ($locks.Count) { $locks.Pop().Dispose() }
    }
}
