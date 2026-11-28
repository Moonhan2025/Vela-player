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

$item = Get-Item -LiteralPath $dstDll
$hash = (Get-FileHash -LiteralPath $dstDll -Algorithm SHA256).Hash
$mb = [math]::Round($item.Length / 1MB, 2)
Write-Output "Injected libmpv-2.dll -> $dstDll ($mb MB / $($item.Length) bytes, SHA256=$hash)"
