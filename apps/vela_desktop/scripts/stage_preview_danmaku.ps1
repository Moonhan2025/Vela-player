#Requires -Version 7.0
# Local previews only. Use the release staging implementation and never patch
# the installed checkout, import its credentials, or replace an existing tree.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$PreviewDir,
    [Parameter(Mandatory)][string]$SourceRoot,
    [string]$NodePath
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '../../../packaging/package_windows.ps1')

$preview = (Resolve-Path -LiteralPath $PreviewDir).Path
$source = (Resolve-Path -LiteralPath $SourceRoot).Path
$runtime = Join-Path $preview 'vela_runtime.json'
$cfg = Get-Content -Raw -LiteralPath $runtime | ConvertFrom-Json -AsHashtable
$endpoint = [uri]$cfg.danmuApiEndpoint
if ($endpoint.Scheme -ne 'http' -or $endpoint.Host -ne '127.0.0.1' -or
    $endpoint.AbsolutePath -notmatch '^/[a-zA-Z0-9_-]+/?$') {
    throw 'Expected a loopback preview endpoint with a single token path.'
}
$target = Join-Path $preview 'danmu_api'
if ((Test-Path -LiteralPath $target) -or
    $target.StartsWith($source + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
    throw 'Use a fresh preview directory outside the installed sidecar.'
}
$node = Resolve-ToolPath -Explicit $NodePath -EnvName 'VELA_NODE_BIN' -CandidateNames @('node.exe')
if (!$node -or (& $node --version) -notmatch '^v(\d+)\.' -or [int]$Matches[1] -lt 20) {
    throw 'Node.js 20+ is required.'
}
$order = $null
$installedEnv = Join-Path $source 'config/.env'
if (Test-Path -LiteralPath $installedEnv) {
    foreach ($line in Get-Content -LiteralPath $installedEnv) {
        if ($line -match '^\s*(?:export\s+)?SOURCE_ORDER\s*=(.*)$') {
            $order = ($Matches[1] -split '#', 2)[0].Trim().Trim('"', "'")
            if ($order -notmatch '^[a-zA-Z0-9_., -]+$') { throw 'Unexpected SOURCE_ORDER format.' }
        }
    }
}
Stage-DanmuSidecar -SourceFiles @(Get-DanmuCopyFiles -Root $source) `
    -DependencyFiles @(Get-DanmuDependencyFiles -Root $source) `
    -SidecarDir $target -PwshExe (Get-Process -Id $PID).Path
Assert-StagedDanmuBudget -Root $target
Copy-Item -LiteralPath $node -Destination (Join-Path $target 'node.exe')
$markers = @{
    'apis/dandan-api.js' = 'pipeline-deadline-v2'
    'utils/http-util.js' = 'process.env.VELA_OUTBOUND_PROXY_URL'
    'utils/server-listen-util.js' = "process.env.DANMU_API_HOST || '127.0.0.1'"
    'worker.js' = '/_vela/admin/sources'
    'server.js' = 'process.env.DANMU_API_ENABLE_PROXY'
}
foreach ($entry in $markers.GetEnumerator()) {
    $file = Join-Path $target "danmu_api/$($entry.Key)"
    if (![IO.File]::ReadAllText($file).Contains($entry.Value)) { throw "Missing protection in $($entry.Key)" }
}
# Supply only the preview's own token and the explicit source preference.
$lines = @("TOKEN=$($endpoint.AbsolutePath.Trim('/'))", "DANMU_API_PORT=$($endpoint.Port)")
if ($order) { $lines += "SOURCE_ORDER=$order" }
[IO.File]::WriteAllLines((Join-Path $target 'config/.env'), [string[]]$lines)
$cfg.danmuApiLauncherPath = 'danmu_api/start_hidden.vbs'
$pending = "$runtime.$([guid]::NewGuid()).tmp"
[IO.File]::WriteAllText($pending, ($cfg | ConvertTo-Json -Depth 100))
[IO.File]::Move($pending, $runtime, $true)
Write-Host 'Preview danmaku service staged and selected.'
