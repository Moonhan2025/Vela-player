[CmdletBinding()]
param(
    [string]$ExePath,
    [int]$Runs = 5,
    [int]$TimeoutSeconds = 20
)

$ErrorActionPreference = 'Stop'
$appRoot = (Resolve-Path -LiteralPath (Split-Path -Parent $PSScriptRoot)).Path
if ([string]::IsNullOrWhiteSpace($ExePath)) {
    $ExePath = Join-Path $appRoot 'build\windows\x64\runner\Release\vela_desktop.exe'
}
if (-not (Test-Path -LiteralPath $ExePath)) {
    throw "Executable not found: $ExePath"
}
if ($Runs -lt 1) {
    throw "Runs must be >= 1"
}

function Get-Median {
    param([double[]]$Values)
    if (-not $Values -or $Values.Count -eq 0) { return $null }
    $sorted = $Values | Sort-Object
    $mid = [int]($sorted.Count / 2)
    if (($sorted.Count % 2) -eq 1) {
        return [double]$sorted[$mid]
    }
    return ([double]$sorted[$mid - 1] + [double]$sorted[$mid]) / 2.0
}

$logFile = Join-Path ([System.IO.Path]::GetTempPath()) ("vela_cold_bench_{0}.jsonl" -f ([Guid]::NewGuid().ToString('N')))
$records = @()

try {
    for ($i = 1; $i -le $Runs; $i++) {
        Get-Process -Name 'vela_desktop' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
        Start-Sleep -Milliseconds 150

        if (Test-Path -LiteralPath $logFile) {
            Remove-Item -LiteralPath $logFile -Force
        }

        $env:VELA_STARTUP_BENCH = '1'
        $env:VELA_STARTUP_BENCH_LOG = $logFile

        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $proc = Start-Process -FilePath $ExePath -PassThru

        $line = $null
        $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
        while ([DateTime]::UtcNow -lt $deadline) {
            if (Test-Path -LiteralPath $logFile) {
                $content = Get-Content -LiteralPath $logFile -Raw -ErrorAction SilentlyContinue
                if (-not [string]::IsNullOrWhiteSpace($content)) {
                    $first = ($content -split "`r?`n" | Where-Object { $_.Trim().Length -gt 0 } | Select-Object -First 1)
                    if ($first) {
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
            Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
            $proc.WaitForExit(3000) | Out-Null
        }

        if (-not $line) {
            throw "Run $i timed out waiting for VELA_STARTUP_BENCH_LOG ($TimeoutSeconds s)"
        }

        $parsed = $line | ConvertFrom-Json
        $parsed | Add-Member -NotePropertyName 'run' -NotePropertyValue $i
        $parsed | Add-Member -NotePropertyName 'processWallMs' -NotePropertyValue ([Math]::Round($sw.Elapsed.TotalMilliseconds, 1))
        $records += $parsed
        Write-Output ("Run {0}: gate={1}ms firstFrame={2}ms posters={3}ms splash={4}ms fastPass={5} wall={6}ms" -f `
            $i, $parsed.gateReadyMs, $parsed.appFirstFrameMs, $parsed.homePostersReadyMs, $parsed.splashFinishedMs, $parsed.fastPass, $parsed.processWallMs)
    }

    $warm = if ($records.Count -gt 1) { $records | Select-Object -Skip 1 } else { $records }
    Write-Output ""
    Write-Output ("=== Summary (Runs={0}, WarmRuns={1}) ===" -f $records.Count, $warm.Count)
    Write-Output ("Median (warm) gateReadyMs={0}ms appFirstFrameMs={1}ms homePostersReadyMs={2}ms splashFinishedMs={3}ms processWallMs={4}ms" -f `
        (Get-Median ($warm | ForEach-Object { [double]$_.gateReadyMs })), `
        (Get-Median ($warm | ForEach-Object { [double]$_.appFirstFrameMs })), `
        (Get-Median ($warm | ForEach-Object { [double]$_.homePostersReadyMs })), `
        (Get-Median ($warm | ForEach-Object { [double]$_.splashFinishedMs })), `
        (Get-Median ($warm | ForEach-Object { [double]$_.processWallMs })))
} finally {
    Remove-Item Env:VELA_STARTUP_BENCH -ErrorAction SilentlyContinue
    Remove-Item Env:VELA_STARTUP_BENCH_LOG -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $logFile) {
        Remove-Item -LiteralPath $logFile -Force -ErrorAction SilentlyContinue
    }
}
