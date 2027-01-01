#Requires -Version 7.0
<#
.SYNOPSIS
  Stage and smoke-test a local danmu_api checkout in a disposable sandbox.
.PARAMETER SourceRoot
  Installed sidecar checkout. Defaults to VELA_DANMU_API_ROOT.
.PARAMETER LegacyStage
  Optional prior staged danmu_api directory for a measured before/after comparison.
.PARAMETER NodePath
  Node.js 20+ executable. Defaults to VELA_NODE_BIN or PATH.
#>
[CmdletBinding()]
param(
    [string]$SourceRoot = $env:VELA_DANMU_API_ROOT,
    [string]$LegacyStage,
    [string]$NodePath
)

. (Join-Path $PSScriptRoot 'package_windows.ps1')

if (-not $SourceRoot) {
    throw 'Provide -SourceRoot or VELA_DANMU_API_ROOT for an installed danmu_api checkout.'
}
$source = (Resolve-Path -LiteralPath $SourceRoot).Path
$node = Resolve-ToolPath -Explicit $NodePath -EnvName 'VELA_NODE_BIN' -CandidateNames @('node.exe', 'node')
if ($node) {
    $version = & $node --version
    if ($LASTEXITCODE -ne 0 -or $version -notmatch '^v(\d+)\.' -or [int]$Matches[1] -lt 20) {
        throw 'The sidecar smoke test requires Node.js 20 or newer.'
    }
}

function Assert-BudgetRejects {
    param([string]$Root, [int]$MaxDanmuApiFiles, [double]$MaxDanmuApiSizeMB)

    try {
        Assert-StagedDanmuBudget -Root $Root
    } catch {
        if ($_.Exception.Message -eq 'staged danmu_api exceeds the danmu_api packaging budget.') { return }
        throw
    }
    throw 'The over-budget payload was accepted.'
}

function Test-SidecarLoad {
    param([string]$Root, [string]$Executable, [string]$Sandbox)

    $start = [System.Diagnostics.ProcessStartInfo]::new($Executable)
    $start.ArgumentList.Add('danmu_api/server.js')
    $start.WorkingDirectory = $Root
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.Environment.Clear()
    $start.Environment['SystemRoot'] = $env:SystemRoot
    $start.Environment['TEMP'] = $Sandbox
    $start.Environment['TMP'] = $Sandbox
    $start.Environment['USERPROFILE'] = $Sandbox
    $start.Environment['DANMU_API_HOST'] = '127.0.0.1'
    $start.Environment['DANMU_API_PORT'] = '0'
    $start.Environment['DANMU_API_ENABLE_PROXY'] = '0'
    $start.Environment['PROXY_URL'] = ''
    $start.Environment['USE_BANGUMI_DATA'] = 'false'
    # Exercise real imports and HTTP without enabling desktop background services.
    $start.Environment['SPACE_ID'] = 'vela-packaging-test'

    $process = [System.Diagnostics.Process]::Start($start)
    try {
        $errors = $process.StandardError.ReadToEndAsync()
        $deadline = [DateTime]::UtcNow.AddSeconds(15)
        while ([DateTime]::UtcNow -lt $deadline) {
            $line = $process.StandardOutput.ReadLineAsync().WaitAsync($deadline - [DateTime]::UtcNow).GetAwaiter().GetResult()
            if ($null -eq $line) { throw "Sidecar exited before listening: $($errors.GetAwaiter().GetResult())" }
            if ($line -match '^Server running on http://127\.0\.0\.1:(\d+)$') {
                $base = "http://127.0.0.1:$($Matches[1])"
                $response = Invoke-WebRequest -Uri "$base/" -NoProxy -TimeoutSec 5
                if ($response.StatusCode -ne 200) { throw "Unexpected loopback HTTP status $($response.StatusCode)." }
                Write-Host "Sidecar node.exe load check: PASS ($version, loopback HTTP 200)"
                # Unmapped local IDs consume quota without contacting providers.
                # Drain Node logs so the child cannot block on a full output pipe.
                $logs = $process.StandardOutput.ReadToEndAsync()
                foreach ($i in 1..13) {
                    $reply = Invoke-WebRequest -Uri "$base/api/v2/comment/$($i + 100000)?segmentflag=1" `
                        -NoProxy -TimeoutSec 5 -SkipHttpErrorCheck
                    $expected = if ($i -le 12) { 404 } else { 429 }
                    if ($reply.StatusCode -ne $expected) {
                        throw "Managed comment request $i returned HTTP $($reply.StatusCode), expected $expected."
                    }
                }
                Write-Host 'Managed loopback quota: PASS (12 uncached misses, 13th request HTTP 429)'
                return
            }
        }
        throw 'Timed out waiting for the staged sidecar to listen.'
    } finally {
        if (-not $process.HasExited) { $process.Kill($true) }
        $process.WaitForExit()
        $process.Dispose()
    }
}

if ($LegacyStage) {
    $legacy = (Resolve-Path -LiteralPath $LegacyStage).Path
    $legacyNode = Join-Path $legacy 'node.exe'
    $before = Get-ChildItem -LiteralPath $legacy -Recurse -File -Force |
        Where-Object { $_.FullName -ne $legacyNode } | Measure-Object -Property Length -Sum
    Write-Host ('Before prune: {0} files / {1:F3} MiB (legacy staging, excludes node.exe)' -f
        $before.Count, ($before.Sum / 1MB))
}

$sandbox = Join-Path $PSScriptRoot ".danmu-prune-$([guid]::NewGuid()).tmp"
New-Item -ItemType Directory -Path $sandbox | Out-Null
try {
    $payload = Join-Path $sandbox 'Vela'
    $staged = Join-Path $payload 'danmu_api'
    $sourceEntry = Join-Path $source 'danmu_api/server.js'
    $sourceEntryHash = (Get-FileHash -LiteralPath $sourceEntry).Hash
    $sourceFiles = @(Get-DanmuCopyFiles -Root $source)
    if ($sourceFiles | Where-Object { $_.Relative -match '^danmu_api[/\\]tests[/\\]' }) {
        throw 'Upstream development tests included in the runtime.'
    }
    if ($sourceFiles | Where-Object { $_.Relative -match '(^|[/\\])\.(gitattributes|gitignore)$' }) {
        throw 'Source control metadata included in the runtime.'
    }
    $dependencies = @(Get-DanmuDependencyFiles -Root $source)
    if ($dependencies | Where-Object {
        $_.Relative.Replace('\', '/') -match '/\.history/|/\.(?:eslintrc|gitattributes|gitignore)$|^node_modules/@redis/client/dist/lib/opentelemetry/utils/test\.util\.js$'
    }) { throw 'Dependency editor history or test-only helper included in the runtime.' }
    Stage-DanmuSidecar -SourceFiles $sourceFiles -DependencyFiles $dependencies `
        -SidecarDir $staged -PwshExe (Get-Process -Id $PID).Path
    Invoke-PayloadHygiene -Root $payload
    Assert-StagedDanmuBudget -Root $staged
    Assert-BudgetRejects -Root $staged -MaxDanmuApiFiles 1 -MaxDanmuApiSizeMB $MaxDanmuApiSizeMB
    Assert-BudgetRejects -Root $staged -MaxDanmuApiFiles $MaxDanmuApiFiles -MaxDanmuApiSizeMB 0.001

    if (Test-Path -LiteralPath (Join-Path $staged 'node_modules/.pnpm')) { throw 'The pnpm store was copied.' }
    $stagedLinks = Get-ChildItem -LiteralPath $staged -Recurse -Force -Attributes ReparsePoint
    if ($stagedLinks) { throw 'The staged tree contains filesystem links.' }
    foreach ($path in @('LICENSE', 'package.json', 'VELA-AGPL-NOTICE.txt', 'VELA-MODIFICATIONS.md')) {
        if (-not (Test-Path -LiteralPath (Join-Path $staged $path) -PathType Leaf)) { throw "Missing $path." }
    }
    if ((Get-FileHash (Join-Path $source 'LICENSE')).Hash -ne (Get-FileHash (Join-Path $staged 'LICENSE')).Hash) {
        throw 'The sidecar license changed during staging.'
    }
    if ((Get-FileHash -LiteralPath $sourceEntry).Hash -ne $sourceEntryHash) {
        throw 'The external sidecar entry changed during staging.'
    }
    $envExample = Join-Path $staged 'config/.env.example'
    if (Test-Path -LiteralPath $envExample -PathType Leaf) {
        if ((Get-FileHash -LiteralPath $envExample).Hash -ne
            (Get-FileHash -LiteralPath (Join-Path $source 'config/.env.example')).Hash) {
            throw 'The upstream environment example changed during staging.'
        }
        $generated = [IO.File]::ReadAllText((Join-Path $staged 'config/.env'))
        if ($generated -match '(?m)^\s*(?:export\s+)?SOURCE_ORDER\s*=') {
            throw 'Generated .env overrides the managed SOURCE_ORDER default.'
        }
        if ($generated -notmatch '(?m)^[ \t]*(?:export[ \t]+)?RATE_LIMIT_MAX_REQUESTS[ \t]*=[ \t]*12[ \t]*(?:#.*)?\r?$') {
            throw 'Generated .env must use a finite managed rate limit of 12.'
        }
    }

    # Exercise the same staging branches without copying node_modules again.
    $fixture = Join-Path $sandbox 'fixture.env'
    $lines = @(" `texport  SOURCE_ORDER =custom", '# SOURCE_ORDER=comment', 'OTHER_SOURCE_ORDER=x',
        'SOME_KEY=SOURCE_ORDER=literal', 'RATE_LIMIT_MAX_REQUESTS=3', '# RATE_LIMIT_MAX_REQUESTS=3',
        'OTHER_RATE_LIMIT_MAX_REQUESTS=3', "export rate_limit_max_requests = 3  # keep", '', "source_order`t=second")
    [IO.File]::WriteAllText($fixture, ($lines -join "`r`n"), [Text.UTF8Encoding]::new($true))
    $fixtureFiles = @($sourceFiles | Where-Object { $_.Relative -notmatch '^config[/\\]\.env\.example$' })
    $fixtureFiles += [pscustomobject]@{ Source = Get-Item -LiteralPath $fixture; Relative = 'config/.env.example' }
    $fixtureStage = Join-Path $sandbox 'generated'
    Stage-DanmuSidecar -SourceFiles $fixtureFiles -DependencyFiles @() -SidecarDir $fixtureStage `
        -PwshExe (Get-Process -Id $PID).Path
    $lines[0] = '# ' + $lines[0]
    $lines[4] = 'RATE_LIMIT_MAX_REQUESTS=12'
    $lines[7] = "export rate_limit_max_requests = 12  # keep"
    $lines[-1] = '# ' + $lines[-1]
    $expected = Join-Path $sandbox 'expected.env'
    [IO.File]::WriteAllText($expected, ($lines -join "`r`n"), [Text.UTF8Encoding]::new($true))
    if ((Get-FileHash (Join-Path $fixtureStage 'config/.env')).Hash -ne (Get-FileHash $expected).Hash) {
        throw 'Generated .env must apply managed defaults and preserve comments, unrelated keys, BOM and CRLF.'
    }
    $explicitStage = Join-Path $sandbox 'explicit'
    Stage-DanmuSidecar -SourceFiles $sourceFiles -DependencyFiles @() -SidecarDir $explicitStage `
        -SidecarEnv $fixture -PwshExe (Get-Process -Id $PID).Path
    if ((Get-FileHash (Join-Path $explicitStage 'config/.env')).Hash -ne (Get-FileHash $fixture).Hash) {
        throw 'The explicit sidecar environment was modified during staging.'
    }
    Write-Host 'Managed SOURCE_ORDER, RATE_LIMIT_MAX_REQUESTS, UTF-8 BOM, CRLF, export, whitespace, explicit override checks passed.'

    $sample = Join-Path $sandbox 'filter-sample'
    New-Item -ItemType Directory -Path (Join-Path $sample 'tests') | Out-Null
    $keep = @('LICENSE.md', 'NOTICE.md', 'package.json', 'README.cjs', 'module.mjs', 'data.json', 'binding.node')
    $drop = @('README.md', 'index.js.map', 'types.d.ts', 'source.ts', 'tests/example.test.js', 'tests/fixture.txt')
    foreach ($file in ($keep + $drop)) { [IO.File]::WriteAllText((Join-Path $sample $file), 'fixture') }
    $kept = @(Get-DanmuCopyFiles -Root $sample -Dependency).Relative
    if (Compare-Object $keep $kept) { throw 'The dependency file filter kept the wrong files.' }

    if ($node) {
        Test-SidecarLoad -Root $staged -Executable $node -Sandbox $sandbox
    } else {
        Write-Host 'Sidecar node.exe load check: SKIPPED (Node executable unavailable)'
    }
    Write-Host 'Prune, link, license, and budget checks passed.'
} finally {
    $resolvedSandbox = Get-Item -LiteralPath $sandbox
    if ($resolvedSandbox.Parent.FullName -ne $PSScriptRoot -or
        ($resolvedSandbox.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "Refusing to clean unexpected test directory $sandbox."
    }
    Remove-Item -LiteralPath $resolvedSandbox.FullName -Recurse -Force
}
