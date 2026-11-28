[CmdletBinding()]
param(
    [string]$DanmuApiDir
)

$ErrorActionPreference = 'Stop'

if ([string]::IsNullOrWhiteSpace($DanmuApiDir)) {
    $DanmuApiDir = if ($PSScriptRoot) {
        $PSScriptRoot
    } elseif ($MyInvocation.MyCommand.Path) {
        Split-Path -Parent $MyInvocation.MyCommand.Path
    } else {
        (Get-Location).Path
    }
}

$resolvedDir = (Resolve-Path -LiteralPath $DanmuApiDir).Path
$serverEntry = Join-Path $resolvedDir 'danmu_api\server.js'
if (-not (Test-Path -LiteralPath $serverEntry)) {
    throw "danmu_api entry not found: $serverEntry"
}

function Resolve-NodeLauncher {
    if ($env:VELA_NODE_BIN -and (Test-Path -LiteralPath $env:VELA_NODE_BIN)) {
        return $env:VELA_NODE_BIN
    }

    $nodeExe = Get-Command 'node.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($nodeExe) {
        return $nodeExe.Source
    }

    $nodeAny = Get-Command 'node' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($nodeAny) {
        return $nodeAny.Source
    }

    throw 'Node.js runtime not found. Install Node.js (>= 20) or set VELA_NODE_BIN.'
}

$nodeBin = Resolve-NodeLauncher
$psi = New-Object System.Diagnostics.ProcessStartInfo
$psi.WorkingDirectory = $resolvedDir
$psi.UseShellExecute = $false
$psi.CreateNoWindow = $true
$psi.WindowStyle = [System.Diagnostics.ProcessWindowStyle]::Hidden

if ($nodeBin -match '\.(cmd|bat)$') {
    $psi.FileName = 'cmd.exe'
    $psi.Arguments = "/c `"`"$nodeBin`" `"$serverEntry`"`""
} else {
    $psi.FileName = $nodeBin
    $psi.Arguments = "`"$serverEntry`""
}

[void][System.Diagnostics.Process]::Start($psi)
