[CmdletBinding()]
param(
    [ValidateSet('Debug', 'Profile', 'Release')]
    [string]$Config = 'Debug',
    [string]$RuntimeRoot
)

$ErrorActionPreference = 'Stop'
$appRoot = (Resolve-Path -LiteralPath (Split-Path -Parent $PSScriptRoot)).Path
$runnerDir = Join-Path $appRoot "build\windows\x64\runner\$Config"
if (-not (Test-Path -LiteralPath $runnerDir)) {
    throw "Runner output directory not found: $runnerDir. Run 'flutter build windows --debug' first."
}

$configFile = Join-Path $appRoot 'vela_runtime.json'
if ([string]::IsNullOrWhiteSpace($RuntimeRoot) -and (Test-Path -LiteralPath $configFile)) {
    $cfg = Get-Content -LiteralPath $configFile -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($cfg.PSObject.Properties['ajiRuntimeRoot'] -and $cfg.ajiRuntimeRoot) {
        $RuntimeRoot = [string]$cfg.ajiRuntimeRoot
    }
}
if ([string]::IsNullOrWhiteSpace($RuntimeRoot) -and $env:VELA_AJI_ROOT) {
    $RuntimeRoot = $env:VELA_AJI_ROOT
}
if ([string]::IsNullOrWhiteSpace($RuntimeRoot)) {
    throw "AnimeJaNai runtime root not configured. Pass -RuntimeRoot, set VELA_AJI_ROOT, or create apps/vela_desktop/vela_runtime.json (see vela_runtime.example.json)."
}

$srcDll = Join-Path $RuntimeRoot 'libmpv-2.dll'
if (-not (Test-Path -LiteralPath $srcDll)) {
    throw "AnimeJaNai libmpv-2.dll not found at: $srcDll"
}

$dstDll = Join-Path $runnerDir 'libmpv-2.dll'
Copy-Item -LiteralPath $srcDll -Destination $dstDll -Force

# Remove any bundled old Vulkan loader / SwiftShader so Plan B Vulkan loads
# the system GPU vendor Vulkan ICD cleanly (ADR-001).
foreach ($staleVulkan in @('vulkan-1.dll', 'vk_swiftshader.dll')) {
    $stalePath = Join-Path $runnerDir $staleVulkan
    if (Test-Path -LiteralPath $stalePath) {
        Remove-Item -LiteralPath $stalePath -Force
        Write-Output "Removed bundled $staleVulkan so system Vulkan ICD loads cleanly."
    }
}

if (Test-Path -LiteralPath $configFile) {
    Copy-Item -LiteralPath $configFile -Destination (Join-Path $runnerDir 'vela_runtime.json') -Force
}

# Vendored uosc_danmaku (MIT) for the optional classic mpv-OSD renderer.
# libmpv does not auto-load portable_config, so the app injects this directory
# explicitly via the load-script command; the files live only in gitignored
# build output and are copied from repository sources.
$repoRoot = (Resolve-Path -LiteralPath (Join-Path $appRoot '..\..')).Path
$danmakuScriptSrc = Join-Path $repoRoot 'packages\danmaku-engine\scripts\uosc_danmaku'
$danmakuConfSrc = Join-Path $repoRoot 'packages\danmaku-engine\script-opts\uosc_danmaku.conf'
$portableDir = Join-Path $runnerDir 'portable_config'
$scriptDst = Join-Path $portableDir 'scripts\uosc_danmaku'
$confDstDir = Join-Path $portableDir 'script-opts'
New-Item -ItemType Directory -Path $confDstDir -Force | Out-Null
if (-not (Test-Path -LiteralPath $danmakuScriptSrc)) {
    throw "Vendored uosc_danmaku script not found: $danmakuScriptSrc"
}
if (-not (Test-Path -LiteralPath $danmakuConfSrc)) {
    throw "Vendored uosc_danmaku.conf not found: $danmakuConfSrc"
}
Copy-Item -LiteralPath $danmakuScriptSrc -Destination $scriptDst -Recurse -Force
Copy-Item -LiteralPath $danmakuConfSrc -Destination (Join-Path $confDstDir 'uosc_danmaku.conf') -Force

# uosc_danmaku only auto-loads when its history says show_danmaku=true. Seed
# the build-local history once; later user toggles are preserved.
$historyPath = Join-Path $portableDir 'danmaku-history.json'
if (-not (Test-Path -LiteralPath $historyPath)) {
    Set-Content -LiteralPath $historyPath -Value '{"show_danmaku":true}' -Encoding Ascii -NoNewline
} else {
    try {
        $history = Get-Content -LiteralPath $historyPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if (-not $history.PSObject.Properties['show_danmaku']) {
            $history | Add-Member -NotePropertyName show_danmaku -NotePropertyValue $true
            $history | ConvertTo-Json -Compress | Set-Content -LiteralPath $historyPath -Encoding Ascii -NoNewline
        }
    } catch {
        Set-Content -LiteralPath $historyPath -Value '{"show_danmaku":true}' -Encoding Ascii -NoNewline
    }
}
Write-Output "Injected uosc_danmaku -> $scriptDst (classic danmakuRenderer=mpv)"

$item = Get-Item -LiteralPath $dstDll
$hash = (Get-FileHash -LiteralPath $dstDll -Algorithm SHA256).Hash
$mb = [math]::Round($item.Length / 1MB, 2)
Write-Output "Injected libmpv-2.dll -> $dstDll ($mb MB / $($item.Length) bytes, SHA256=$hash)"
