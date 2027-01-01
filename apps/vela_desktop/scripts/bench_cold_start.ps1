[CmdletBinding()]
param(
    [string]$ExePath,
    [int]$Runs = 5,
    [int]$TimeoutSeconds = 20,
    [string]$MediaPath,
    [switch]$Warmup
)

$ErrorActionPreference = 'Stop'
$appRoot = (Resolve-Path -LiteralPath (Split-Path -Parent $PSScriptRoot)).Path
if ([string]::IsNullOrWhiteSpace($ExePath)) {
    $ExePath = Join-Path $appRoot 'build\windows\x64\runner\Release\vela_desktop.exe'
}
if (-not (Test-Path -LiteralPath $ExePath)) {
    throw "Executable not found"
}
if ($Runs -lt 1) {
    throw "Runs must be >= 1"
}

function Get-Median {
    param([double[]]$Values)
    if (-not $Values -or $Values.Count -eq 0) { return $null }
    $sorted = @($Values | Sort-Object)
    $mid = [int][Math]::Floor($sorted.Count / 2)
    if (($sorted.Count % 2) -eq 1) {
        return [double]$sorted[$mid]
    }
    return ([double]$sorted[$mid - 1] + [double]$sorted[$mid]) / 2.0
}

$logFile = Join-Path ([System.IO.Path]::GetTempPath()) ("vela_cold_bench_{0}.jsonl" -f ([Guid]::NewGuid().ToString('N')))
$records = @()

try {
    if ($MediaPath -and -not (Test-Path -LiteralPath $MediaPath -PathType Leaf)) {
        throw 'Media not found'
    }
    $start = if ($Warmup) { 0 } else { 1 }
    for ($i = $start; $i -le $Runs; $i++) {
        if (Get-Process -Name vela_desktop -ErrorAction SilentlyContinue) {
            throw 'Player already running'
        }

        if (Test-Path -LiteralPath $logFile) {
            Remove-Item -LiteralPath $logFile -Force
        }

        $env:VELA_STARTUP_BENCH = '1'
        $env:VELA_STARTUP_BENCH_LOG = $logFile

        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $launch = @{ FilePath = $ExePath; PassThru = $true }
        $env:VELA_BENCH_PLAYBACK = '0'
        if ($MediaPath) {
            $env:VELA_BENCH_PLAYBACK = '1'
            $launch.ArgumentList = '"{0}"' -f (Resolve-Path -LiteralPath $MediaPath).Path
        }
        $proc = Start-Process @launch

        $line = $null
        $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
        while ([DateTime]::UtcNow -lt $deadline) {
            if (Test-Path -LiteralPath $logFile) {
                $content = Get-Content -LiteralPath $logFile -Raw -ErrorAction SilentlyContinue
                if (-not [string]::IsNullOrWhiteSpace($content)) {
                    $first = ($content -split "`r?`n" | Where-Object { $_.Trim().Length -gt 0 } | Select-Object -First 1)
                    if ($first -and $first.Trim().EndsWith("}")) {
                        $line = $first.Trim()
                        break
                    }
                }
            }
            if ($proc.HasExited) {
                break
            }
            Start-Sleep -Milliseconds 30
        }
        $sw.Stop()

        if (-not $proc.HasExited) {
            if (-not ($proc.CloseMainWindow() -and $proc.WaitForExit(3000))) {
                Stop-Process -InputObject $proc -Force -ErrorAction SilentlyContinue
            }
            $proc.WaitForExit(3000) | Out-Null
        }

        if (-not $line) {
            throw "Run $i timed out waiting for VELA_STARTUP_BENCH_LOG ($TimeoutSeconds s)"
        }

        $parsed = $line | ConvertFrom-Json
        $parsed | Add-Member -NotePropertyName 'run' -NotePropertyValue $i
        $parsed | Add-Member -NotePropertyName 'processWallMs' -NotePropertyValue ([Math]::Round($sw.Elapsed.TotalMilliseconds, 1))
        $records += $parsed
        Write-Output ($parsed | ConvertTo-Json -Compress)
        if ($parsed.libraryFailure) { throw "Library failed on run $i" }
        if ($null -ne $parsed.sqliteOpenStartedMs -and
            $parsed.sqliteOpenStartedMs -lt $parsed.appFirstFrameMs) {
            throw 'Frame barrier violated'
        }
    }

    $warm = @($records | Select-Object -Skip 1)
    Write-Output ("Runs={0} WarmRuns={1}" -f $records.Count, $warm.Count)
    foreach ($field in 'gateReadyMs','appFirstFrameMs','historyReadyMs','sqliteOpenStartedMs',
        'sqliteOpenMs','initialMigrationMs','firstPlaybackMs','homePostersReadyMs',
        'splashFinishedMs','processWallMs') {
        $values = @($warm | Where-Object { $null -ne $_.$field } |
            ForEach-Object { [double]$_.$field } | Sort-Object)
        if (!$values.Count) {
            Write-Output "$field n=0 median=NA P95=NA"
            continue
        }
        $rank = [int][Math]::Ceiling(0.95 * $values.Count)
        Write-Output ("{0} n={1} median={2} P95={3}" -f $field, $values.Count,
            (Get-Median $values), $values[$rank - 1])
    }
} finally {
    Remove-Item Env:VELA_BENCH_PLAYBACK -ErrorAction SilentlyContinue
    Remove-Item Env:VELA_STARTUP_BENCH -ErrorAction SilentlyContinue
    Remove-Item Env:VELA_STARTUP_BENCH_LOG -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $logFile) {
        Remove-Item -LiteralPath $logFile -Force -ErrorAction SilentlyContinue
    }
}
