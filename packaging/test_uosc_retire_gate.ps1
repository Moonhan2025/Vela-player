#Requires -Version 7.0
# Exercise the production injector and staging gate without building or packaging.
$ErrorActionPreference = 'Stop'
$fixture = [IO.Directory]::CreateTempSubdirectory('vela-retire-').FullName
$failures = [Collections.Generic.List[string]]::new()
try {
    foreach ($reuse in @($false, $true)) {
        . (Join-Path $PSScriptRoot 'package_windows.ps1') -SkipBuild:$reuse
        $caseRoot = Join-Path $fixture "skip-$reuse"
        $app = Join-Path $caseRoot 'apps/vela_desktop'
        $runner = Join-Path $app 'build/windows/x64/runner/Release'
        $scripts = Join-Path $app 'scripts'
        $portable = Join-Path $runner 'portable_config'
        $legacy = @('scripts/uosc_danmaku', 'script-opts/uosc_danmaku.conf', 'danmaku-history.json')
        foreach ($base in @($portable, (Join-Path $caseRoot 'packages/danmaku-engine'))) {
            New-Item -ItemType Directory -Path "$base/scripts/uosc_danmaku", "$base/script-opts" -Force | Out-Null
            Set-Content "$base/scripts/uosc_danmaku/main.lua" '-- stale'
            Set-Content "$base/script-opts/uosc_danmaku.conf" 'stale'
        }
        Set-Content "$portable/danmaku-history.json" '{}'
        New-Item -ItemType Directory -Path $scripts -Force | Out-Null
        Copy-Item -LiteralPath $injectRuntimeScript -Destination $scripts
        Set-Content "$caseRoot/libmpv-2.dll" 'fixture'
        Set-Content "$runner/libmpv-2.dll" 'existing'
        $inject = Join-Path $scripts 'inject_runtime.ps1'
        $options = @{ ScriptPath = $inject; Config = 'Release'; RuntimeRoot = $caseRoot; SkipBuild = $reuse }
        try {
            Invoke-RunnerInjection @options
            if (Test-Path -LiteralPath $portable) { $failures.Add("SkipBuild=$reuse left portable_config") }
            $expected = if ($reuse) { 'existing' } else { 'fixture' }
            if ((Get-Content "$runner/libmpv-2.dll") -ne $expected) { throw 'Wrong DLL' }
            New-Item -ItemType Directory -Path "$portable/scripts/uosc_danmaku" -Force | Out-Null
            Set-Content "$portable/scripts/keep.lua" '-- keep'
            Invoke-RunnerInjection @options
            if ((Test-Path "$portable/scripts/uosc_danmaku") -or
                (Get-Content "$portable/scripts/keep.lua") -ne '-- keep') { throw 'Selective cleanup failed' }
        } catch { $failures.Add("SkipBuild=$reuse injector: $_") }

        foreach ($relative in $legacy) {
            $stage = Join-Path $caseRoot ("stage-" + (Split-Path $relative -Leaf))
            $target = Join-Path $stage "portable_config/$relative"
            New-Item -ItemType Directory -Path (Split-Path $target -Parent) -Force | Out-Null
            Set-Content "$stage/clean.txt" 'clean'
            Invoke-PayloadHygiene -Root $stage
            $kind = if ($relative -eq $legacy[0]) { 'Directory' } else { 'File' }
            New-Item -ItemType $kind -Path $target | Out-Null
            try {
                Invoke-PayloadHygiene -Root $stage
                $failures.Add("SkipBuild=$reuse accepted $relative")
            } catch {
                if ($_.Exception.Message -ne "Payload contains files that must never ship: $([IO.Path]::GetRelativePath($stage, $target))") { throw }
                Write-Output "Blocked SkipBuild=$reuse $relative"
            }
        }
    }
    if ($failures.Count) { throw ($failures -join [Environment]::NewLine) }
    Write-Output 'PASS: clean and reused runners, selective cleanup and six staging rejections.'
} finally {
    $resolved = (Resolve-Path -LiteralPath $fixture).Path
    if ($resolved -eq $fixture -and (Split-Path $resolved -Leaf) -like 'vela-retire-*') {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}
