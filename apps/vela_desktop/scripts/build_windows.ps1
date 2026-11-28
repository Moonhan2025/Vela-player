[CmdletBinding()]
param(
    [ValidateSet('Debug', 'Profile', 'Release')]
    [string]$Config = 'Debug',
    [string]$RuntimeRoot,
    [string]$FlutterBin,
    [switch]$Offline
)

$ErrorActionPreference = 'Stop'
$appRoot = (Resolve-Path -LiteralPath (Split-Path -Parent $PSScriptRoot)).Path

function Resolve-FlutterExecutable {
    param([string]$Explicit)

    if (-not [string]::IsNullOrWhiteSpace($Explicit) -and (Test-Path -LiteralPath $Explicit)) {
        return $Explicit
    }
    if ($env:FLUTTER_BIN -and (Test-Path -LiteralPath $env:FLUTTER_BIN)) {
        return $env:FLUTTER_BIN
    }
    if ($env:FLUTTER_ROOT) {
        $candidate = Join-Path $env:FLUTTER_ROOT 'bin\flutter.bat'
        if (Test-Path -LiteralPath $candidate) {
            return $candidate
        }
    }
    $cmd = Get-Command 'flutter.bat' -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $cmd) {
        $cmd = Get-Command 'flutter' -ErrorAction SilentlyContinue | Select-Object -First 1
    }
    if ($cmd) {
        return $cmd.Source
    }
    throw 'Flutter CLI not found. Add flutter/bin to PATH, set FLUTTER_ROOT, or pass -FlutterBin.'
}

$flutterExe = Resolve-FlutterExecutable -Explicit $FlutterBin

# Prevent LNK1168 file locks if an older vela_desktop instance is still open.
Get-Process -Name 'vela_desktop' -ErrorAction SilentlyContinue | ForEach-Object {
    Write-Output "Stopping running vela_desktop.exe (PID=$($_.Id)) before build..."
    Stop-Process -Id $_.Id -Force
}

Push-Location $appRoot
try {
    $pubArgs = @('pub', 'get')
    if ($Offline) {
        $pubArgs += '--offline'
    }
    & $flutterExe @pubArgs
    if ($LASTEXITCODE -ne 0) { throw "flutter pub get failed ($LASTEXITCODE)" }

    & (Join-Path $PSScriptRoot 'link_plugins.ps1') -ProjectRoot $appRoot

    $modeFlag = "--$($Config.ToLowerInvariant())"
    & $flutterExe build windows $modeFlag
    if ($LASTEXITCODE -ne 0) { throw "flutter build windows $modeFlag failed ($LASTEXITCODE)" }

    $injectArgs = @{ Config = $Config }
    if (-not [string]::IsNullOrWhiteSpace($RuntimeRoot)) {
        $injectArgs['RuntimeRoot'] = $RuntimeRoot
    }
    & (Join-Path $PSScriptRoot 'inject_runtime.ps1') @injectArgs
} finally {
    Pop-Location
}
