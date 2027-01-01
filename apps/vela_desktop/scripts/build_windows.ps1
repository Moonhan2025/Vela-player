[CmdletBinding()]
param(
    [ValidateSet('Debug', 'Profile', 'Release')]
    [string]$Config = 'Debug',
    [string]$RuntimeRoot,
    [string]$FlutterBin,
    [switch]$Offline,
    [string]$ReceiptPath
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

$runnerDir = Join-Path $appRoot "build/windows/x64/runner/$Config"
# Refuse a locked runner before pub. Only a missing process means an empty list.
$targetExe = [IO.Path]::GetFullPath((Join-Path $runnerDir 'vela_desktop.exe'))
try {
    $players = Get-Process -Name 'vela_desktop' -ErrorAction Stop
} catch {
    if ($_.FullyQualifiedErrorId -notlike 'NoProcessFoundForGivenName,*') {
        throw "vela_desktop process list unknown. Cannot safely build $targetExe. $_"
    }
    $players = @()
}
foreach ($player in $players) {
    try {
        $exe = $player.Path
        if (-not [IO.Path]::IsPathFullyQualified($exe)) { throw 'Expected an absolute executable path.' }
        $exe = [IO.Path]::GetFullPath($exe)
    } catch {
        throw "vela_desktop path unknown (PID=$($player.Id)). Cannot safely build $targetExe. $_"
    }
    if ([string]::Equals($exe, $targetExe, [StringComparison]::OrdinalIgnoreCase)) {
        throw "vela_desktop target busy (PID=$($player.Id)). Close $targetExe before building."
    }
}

Push-Location $appRoot
try {
    $pubArgs = @('pub', 'get')
    if ($Offline) {
        $pubArgs += '--offline'
    }
    if ($ReceiptPath) {
        if ($Config -cne 'Release' -or -not $Offline -or
            -not [IO.Path]::IsPathFullyQualified($ReceiptPath) -or
            (Test-Path -LiteralPath $ReceiptPath) -or (Test-Path -LiteralPath $runnerDir) -or
            (Test-Path -LiteralPath (Join-Path $appRoot '.dart_tool/flutter_build'))) {
            throw 'Receipt requires a fresh offline Release and an unused absolute output path.'
        }
        $checks = [IO.Path]::GetFullPath("$appRoot/../../tool/vela_qa_mcp/checks.mjs")
        $loadChecks = "import {pathToFileURL} from 'node:url';const c=await import(pathToFileURL(process.argv[1]));"
        & node --input-type=module -e ($loadChecks + 'await c.releaseSource(process.argv[2])') $checks $appRoot
        if ($LASTEXITCODE -ne 0) { throw 'Release source approval failed' }
        $pubArgs += '--enforce-lockfile'
    }
    & $flutterExe @pubArgs
    if ($LASTEXITCODE -ne 0) { throw "flutter pub get failed ($LASTEXITCODE)" }

    & (Join-Path $PSScriptRoot 'link_plugins.ps1') -ProjectRoot $appRoot

    $modeFlag = "--$($Config.ToLowerInvariant())"
    $buildArgs = @('build', 'windows', $modeFlag)
    if ($ReceiptPath) { $buildArgs += @('--no-pub', '--dart-define=VELA_TEST_BRIDGE=false') }
    & $flutterExe @buildArgs
    if ($LASTEXITCODE -ne 0) { throw "flutter build windows $modeFlag failed ($LASTEXITCODE)" }

    $injectArgs = @{ Config = $Config }
    if (-not [string]::IsNullOrWhiteSpace($RuntimeRoot)) {
        $injectArgs['RuntimeRoot'] = $RuntimeRoot
    }
    if ($ReceiptPath) { $injectArgs['SkipRuntimeConfig'] = $true }
    & (Join-Path $PSScriptRoot 'inject_runtime.ps1') @injectArgs
    if ($ReceiptPath) {
        $issue = 'console.log(await c.issueRelease(...process.argv.slice(2,5),process.argv.slice(5)))'
        $pin = & node --input-type=module -e ($loadChecks + $issue) $checks $appRoot $runnerDir $ReceiptPath @buildArgs
        if ($LASTEXITCODE -ne 0 -or $pin -cnotmatch '^[a-f0-9]{64}$') { throw 'Release receipt failed' }
        Write-Host "Release receipt SHA256=$pin"
    }
} finally {
    Pop-Location
}
