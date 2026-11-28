# link_plugins.ps1 - create per-plugin links for Windows builds without Developer Mode.
#
# Directory junctions need no elevation or Developer Mode, and Dart reports a
# junction as a Link whose targetSync() matches Flutter's expected symlink target.

[CmdletBinding()]
param(
    [string]$ProjectRoot = (Split-Path -Parent $PSScriptRoot)
)

$ErrorActionPreference = 'Stop'

$depsFile = Join-Path $ProjectRoot '.flutter-plugins-dependencies'
if (-not (Test-Path -LiteralPath $depsFile)) {
    throw "$depsFile not found - run 'flutter pub get' first."
}

$linkDir = Join-Path $ProjectRoot 'windows\flutter\ephemeral\.plugin_symlinks'
New-Item -ItemType Directory -Path $linkDir -Force | Out-Null

$deps = Get-Content -LiteralPath $depsFile -Raw | ConvertFrom-Json
$plugins = @()
if ($null -ne $deps.plugins -and $null -ne $deps.plugins.windows) {
    $plugins = @($deps.plugins.windows)
}

$preferSymlink = $false
$probe = Join-Path $linkDir '.symlink_probe'
try {
    if (Test-Path -LiteralPath $probe) { Remove-Item -LiteralPath $probe -Recurse -Force }
    New-Item -ItemType SymbolicLink -Path $probe -Target $ProjectRoot -ErrorAction Stop | Out-Null
    $preferSymlink = $true
    Remove-Item -LiteralPath $probe -Recurse -Force -ErrorAction SilentlyContinue
} catch {
    $preferSymlink = $false
}

$created = 0
$kept = 0
foreach ($p in $plugins) {
    $name = [string]$p.name
    $target = ([string]$p.path).TrimEnd('\', '/')
    if (-not $name -or -not $target) { continue }

    $link = Join-Path $linkDir $name
    $targetFull = (Resolve-Path -LiteralPath $target -ErrorAction Stop).Path

    if (Test-Path -LiteralPath $link) {
        $existing = $null
        try { $existing = (Get-Item -LiteralPath $link -Force).Target } catch { }
        $current = $null
        if ($existing -is [array]) { $current = $existing[0] } elseif ($existing) { $current = $existing }
        $currentFull = $null
        if ($current) {
            $currentFull = (Resolve-Path -LiteralPath $current -ErrorAction SilentlyContinue).Path
        }
        if ($currentFull -and ($currentFull -eq $targetFull)) {
            $kept++
            continue
        }
        Remove-Item -LiteralPath $link -Recurse -Force
    }

    if ($preferSymlink) {
        New-Item -ItemType SymbolicLink -Path $link -Target $targetFull | Out-Null
    } else {
        New-Item -ItemType Junction -Path $link -Target $targetFull | Out-Null
    }
    $created++
}

$mode = if ($preferSymlink) { 'symbolic link' } else { 'junction' }
Write-Host ("plugin links ({0}): {1} created, {2} already correct -> {3}" -f $mode, $created, $kept, $linkDir)
