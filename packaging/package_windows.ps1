#Requires -Version 7.0
<#
.SYNOPSIS
  Reproducible one-shot Windows packaging for Vela (NSIS installer + portable zip).

.DESCRIPTION
  Pipeline (each step aborts the run on failure):
    1. gate        refuse a locked target vela_desktop.exe, flutter pub get, link_plugins.ps1,
                   flutter analyze, flutter test
    2. build       flutter build windows --release, inject_runtime.ps1 (libmpv; no machine-local vela_runtime.json)
    3. stage       dist/staging/Vela from the runner output
    4. sidecar     copy AGPL danmu_api source and pruned production dependencies, harden
                   the staged copy, check the sidecar budget and bundle node.exe,
                   write VELA-MODIFICATIONS + AGPL notice, keep danmu_api/LICENSE
    5. licenses    root LICENSE, LICENSES/, THIRD_PARTY_LICENSES.md, UPSTREAM.md
    6. hygiene     remove bundled Vulkan loaders / symbols, refuse secrets & models,
                   refuse drive-letter paths in payload text files
    7. runtime     write dist/staging/Vela/vela_runtime.json from
                   packaging/portable_runtime.json (relative sidecar launcher only)
    8. installer   makensis with /D PAYLOAD_DIR, OUTPUT_FILE, PAYLOAD_SIZE_KB,
                   APP_VERSION, APP_VERSION_QUAD, ICON_FILE
    9. artifacts   Compress-Archive portable zip + SHA256SUMS.txt

  No drive letters, user names or machine paths are hardcoded: every input is a
  parameter or a VELA_*/MAKENSIS environment variable.

.PARAMETER Config
  Flutter build configuration. Default: Release.

.PARAMETER FlutterBin
  flutter.bat (or flutter) to use. Falls back to FLUTTER_BIN, FLUTTER_ROOT, PATH.

.PARAMETER AjiRuntimeRoot
  Folder that contains libmpv-2.dll. Falls back to VELA_AJI_ROOT.

.PARAMETER DanmuApiRoot
  danmu_api checkout (folder with danmu_api/server.js and LICENSE).
  Falls back to VELA_DANMU_API_ROOT.

.PARAMETER NodeExe
  node.exe to bundle as danmu_api/node.exe. Falls back to VELA_NODE_BIN, PATH.

.PARAMETER SevenZrExe
  Scheme 1A 7zr.exe (LZMA SDK 26.06 x64) to bundle as tools/7zr.exe for the
  managed enhancement runtime. Falls back to VELA_7ZR_BIN, PATH. The pinned
  SHA-256 and byte size are verified before the file enters the payload.

.PARAMETER SidecarEnvPath
  Optional explicit sidecar config to copy as danmu_api/config/.env. When omitted,
  the local checkout's .env is never bundled; the staged .env is generated from
  the upstream .env.example with SOURCE_ORDER commented out for managed startup.

.PARAMETER Makensis
  makensis.exe. Falls back to MAKENSIS, PATH, then the default NSIS install dirs.

.PARAMETER ClassicInstaller
  Use the original NSIS Modern UI without compiling the native welcome screen.

.PARAMETER OutputDir
  Artifact folder. Default: <repo>/dist (gitignored).

.PARAMETER PlanOnly
  Validate inputs and print the plan; never builds, stages, or packs.

.PARAMETER MaxDanmuApiFiles
  Maximum staged sidecar files, excluding the bundled Node executable.

.PARAMETER MaxDanmuApiSizeMB
  Maximum staged sidecar size in MiB, excluding the bundled Node executable.

.PARAMETER SkipBuild
  Reuse the existing Release runner output (skips steps 1-2).
  Both paths require externally approved VELA_RELEASE_COMMIT and VELA_RELEASE_TREE,
  VELA_RELEASE_RECEIPT plus VELA_RELEASE_RECEIPT_SHA256 from an independent
  build_windows.ps1 -Config Release -Offline -ReceiptPath run, and a pinned
  VELA_RELEASE_STAGE_POLICY plus VELA_RELEASE_STAGE_POLICY_SHA256. The policy
  maps exact additions to independent hashes via {receipt: digest, add: {path: digest}}.
  If rebuilding changes bytes, stop and use the separately approved runner.

.EXAMPLE
  pwsh -NoProfile -File packaging/package_windows.ps1 -PlanOnly

.EXAMPLE
  pwsh -NoProfile -File packaging/package_windows.ps1 `
    -FlutterBin <flutter>/bin/flutter.bat -AjiRuntimeRoot <runtime> `
    -DanmuApiRoot <runtime>/danmu_api -NodeExe <node>/node.exe -Makensis <nsis>/makensis.exe
#>
[CmdletBinding()]
param(
    [ValidateSet('Debug', 'Profile', 'Release')]
    [string]$Config = 'Release',

    [string]$FlutterBin,
    [string]$AjiRuntimeRoot,
    [string]$DanmuApiRoot,
    [string]$NodeExe,
    [string]$SevenZrExe,
    [string]$SidecarEnvPath,
    [string]$Makensis,
    [string]$OutputDir,

    [ValidateRange(1, [int]::MaxValue)]
    [int]$MaxDanmuApiFiles = 1650,
    [ValidateRange(0.001, [int]::MaxValue)]
    [double]$MaxDanmuApiSizeMB = 25,

    [switch]$ClassicInstaller,
    [switch]$PlanOnly,
    [switch]$SkipBuild
)

$ErrorActionPreference = 'Stop'

# Scheme 1A extractor lock: 7-Zip (r) 26.06 (x64), official LZMA SDK
# lzma2606.7z -> bin/x64/7zr.exe. Both values are verified before the binary is
# copied into the payload (see the "7zr extractor" step) so a tampered or
# swapped 7zr.exe can never ship inside Vela.
$sevenZrSha256 = 'fe66e92b57b88a80585d50e194572b33edde4a4af8a0d33e83801f9fa37e8a4e'
$sevenZrSizeBytes = 931328

$repoRoot = (Resolve-Path -LiteralPath (Split-Path -Parent $PSScriptRoot)).Path
$appRoot = Join-Path $repoRoot 'apps/vela_desktop'
$pubspecPath = Join-Path $appRoot 'pubspec.yaml'
$installerScript = Join-Path $PSScriptRoot 'vela_installer.nsi'
$appIcon = Join-Path $appRoot 'windows/runner/resources/app_icon.ico'
$portableConfigTemplate = Join-Path $PSScriptRoot 'portable_runtime.json'
$linkPluginsScript = Join-Path $appRoot 'scripts/link_plugins.ps1'
$injectRuntimeScript = Join-Path $appRoot 'scripts/inject_runtime.ps1'
$sidecarHardeningScript = Join-Path $repoRoot 'sidecars/danmu-api/apply_portable_hardening.ps1'
$runnerDir = Join-Path $appRoot "build/windows/x64/runner/$Config"

if ([string]::IsNullOrWhiteSpace($OutputDir)) {
    $distRoot = Join-Path $repoRoot 'dist'
} elseif ([System.IO.Path]::IsPathRooted($OutputDir)) {
    $distRoot = $OutputDir
} else {
    $distRoot = Join-Path $repoRoot $OutputDir
}
$stagingRoot = Join-Path $distRoot 'staging'
$stagingDir = Join-Path $stagingRoot 'Vela'
$sumsPath = Join-Path $distRoot 'SHA256SUMS.txt'

# Text files worth scanning for leaked drive-letter paths.
$script:TextExtensions = @(
    '.json', '.md', '.txt', '.conf', '.yml', '.yaml', '.ini',
    '.ps1', '.vbs', '.nsi', '.dart', '.lua', '.cmake', '.gitignore'
)
$script:DriveLetterPattern = '(?<![A-Za-z])[A-Za-z]:[\\/]'
# URLs legitimately contain "scheme://host"; file URLs still embed machine
# paths, so they are deliberately left in place for the drive-letter check.
# (?i) keeps the file: exclusion case-insensitive so FILE:// cannot bypass it.
$script:UrlPattern = '(?i)\b(?!file:)[A-Za-z][A-Za-z0-9+.-]*://\S*'

function Get-WelcomeToolchain {
    # NSIS 3 Unicode is an x86 process even for a 64-bit payload.
    $locator = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio/Installer/vswhere.exe'
    if (-not (Test-Path -LiteralPath $locator)) { return }
    $vs = & $locator -utf8 -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
    if (-not $vs) { return }
    $vc = Get-ChildItem -LiteralPath "$vs/VC/Tools/MSVC" -Directory |
        Where-Object { Test-Path -LiteralPath "$($_.FullName)/bin/Hostx64/x86/cl.exe" } |
        Sort-Object { [version]$_.Name } -Descending | Select-Object -First 1
    $kit = (Get-ItemProperty 'HKLM:/SOFTWARE/Microsoft/Windows Kits/Installed Roots' -ErrorAction SilentlyContinue).KitsRoot10
    if (-not $kit -or -not $vc) { return }
    $sdk = Get-ChildItem -LiteralPath "$kit/Lib" -Directory |
        Where-Object { Test-Path -LiteralPath "$($_.FullName)/um/x86/gdiplus.lib" } |
        Sort-Object { [version]$_.Name } -Descending | Select-Object -First 1
    if ($sdk) {
        return @{ VC=$vc.FullName; Include="$kit/Include/$($sdk.Name)"; Lib=$sdk.FullName }
    }
}

function Build-WelcomePlugin {
    param([hashtable]$Tools, [string]$Destination)
    New-Item -ItemType Directory -Path $Destination -Force | Out-Null
    $compiler = "$($Tools.VC)/bin/Hostx64/x86/cl.exe"
    $options = @(
        '/nologo', '/W4', '/WX', '/O2', '/MT', '/utf-8', '/EHsc', '/std:c++17',
        '/LD', '/DUNICODE', '/D_UNICODE', '/guard:cf', "/I$($Tools.VC)/include",
        "/I$($Tools.Include)/shared", "/I$($Tools.Include)/um", "/I$($Tools.Include)/ucrt", "/I$($Tools.Include)/winrt",
        (Join-Path $PSScriptRoot 'vela_welcome.cpp'), '/link', '/OUT:VelaWelcome.dll',
        '/DYNAMICBASE', '/NXCOMPAT', '/guard:cf', '/Brepro', "/LIBPATH:$($Tools.VC)/lib/x86",
        "/LIBPATH:$($Tools.Lib)/ucrt/x86", "/LIBPATH:$($Tools.Lib)/um/x86",
        'user32.lib', 'gdi32.lib', 'gdiplus.lib', 'shell32.lib', 'ole32.lib', 'uuid.lib'
    )
    Invoke-Native -FilePath $compiler -Arguments $options -WorkingDirectory $Destination
}

function Write-Section {
    param([string]$Text)
    Write-Host ''
    Write-Host "=== $Text ===" -ForegroundColor Cyan
}

function Write-Step {
    param([string]$Text)
    Write-Host "  - $Text"
}

function Resolve-ToolPath {
    param(
        [string]$Explicit,
        [string]$EnvName,
        [string[]]$CandidateNames = @(),
        [string[]]$ExtraPaths = @()
    )
    $candidates = New-Object System.Collections.Generic.List[string]
    if (-not [string]::IsNullOrWhiteSpace($Explicit)) {
        $candidates.Add($Explicit)
    }
    if ($EnvName) {
        $fromEnv = [System.Environment]::GetEnvironmentVariable($EnvName)
        if (-not [string]::IsNullOrWhiteSpace($fromEnv)) {
            $candidates.Add($fromEnv)
        }
    }
    foreach ($extra in $ExtraPaths) {
        if (-not [string]::IsNullOrWhiteSpace($extra)) {
            $candidates.Add($extra)
        }
    }
    foreach ($name in $CandidateNames) {
        $command = Get-Command $name -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($command) {
            $candidates.Add($command.Source)
        }
    }
    foreach ($candidate in $candidates) {
        $expanded = [System.Environment]::ExpandEnvironmentVariables($candidate)
        if (Test-Path -LiteralPath $expanded -PathType Leaf) {
            return (Resolve-Path -LiteralPath $expanded).Path
        }
    }
    return $null
}

function Get-AppVersion {
    param([string]$Path)
    $line = Get-Content -LiteralPath $Path -Encoding utf8 |
        Where-Object { $_ -match '^\s*version:\s*\S' } |
        Select-Object -First 1
    if (-not $line) {
        throw "No version: line in $Path"
    }
    $raw = ($line -replace '^\s*version:\s*', '').Trim()
    $semver = ($raw -split '\+')[0].Trim()
    if ($semver -notmatch '^(\d+)\.(\d+)\.(\d+)(-[0-9A-Za-z.-]+)?$') {
        throw "pubspec version '$semver' is not SemVer (X.Y.Z or X.Y.Z-pre)"
    }
    return [pscustomobject]@{
        Version = $semver
        Quad    = "$($Matches[1]).$($Matches[2]).$($Matches[3]).0"
        Raw     = $raw
    }
}

function Test-IsTextFile {
    param([System.IO.FileInfo]$File)
    if ($File.Name -like '*.example*') { return $false }
    return ($script:TextExtensions -contains $File.Extension.ToLowerInvariant()) -or
        ($File.Name -eq '.gitignore')
}

function Get-DriveLetterHits {
    param([string[]]$Paths)
    $hits = New-Object System.Collections.Generic.List[object]
    foreach ($path in $Paths) {
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }
        $lineNumber = 0
        foreach ($line in [System.IO.File]::ReadAllLines($path)) {
            $lineNumber++
            # URLs legitimately contain "scheme://host"; drop them before the check.
            $scrubbed = [regex]::Replace($line, $script:UrlPattern, '')
            if ([regex]::IsMatch($scrubbed, $script:DriveLetterPattern)) {
                $hits.Add([pscustomobject]@{
                        Path       = $path
                        LineNumber = $lineNumber
                        Text       = $line.Trim()
                    })
            }
        }
    }
    return $hits
}

function Format-Hit {
    param($Hit, [string]$Root)
    $relative = [System.IO.Path]::GetRelativePath($Root, $Hit.Path) -replace '\\', '/'
    return "$relative`:$($Hit.LineNumber): $($Hit.Text)"
}

# Vendored third-party trees ship upstream documentation and defaults that
# mention drive letters (danmu_api docs). They
# are distributed verbatim, so the drive-letter gate must not rewrite or reject
# them; Vela-owned config next to them stays in scope.
$script:VendoredPayloadPrefixes = @(
    'danmu_api/'
)

function Test-IsVendoredPayloadPath {
    param([string]$Root, [string]$Path)
    $relative = [System.IO.Path]::GetRelativePath($Root, $Path) -replace '\\', '/'
    foreach ($prefix in $script:VendoredPayloadPrefixes) {
        if ($relative.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)) {
            return $true
        }
    }
    return $false
}

function Invoke-Native {
    param(
        [string]$FilePath,
        [string[]]$Arguments,
        [string]$WorkingDirectory = $repoRoot
    )
    Push-Location -LiteralPath $WorkingDirectory
    try {
        & $FilePath @Arguments
        $exitCode = $LASTEXITCODE
    } finally {
        Pop-Location
    }
    if ($exitCode -ne 0) {
        throw "'$([System.IO.Path]::GetFileName($FilePath)) $($Arguments -join ' ')' failed (exit $exitCode)"
    }
}

function Assert-ReleaseInput {
    param([string]$Stage)

    if ($Config -cne 'Release') { throw 'Expected Release inputs' }
    $checks = Join-Path $repoRoot 'tool/vela_qa_mcp/checks.mjs'
    $verify = @'
import { pathToFileURL } from 'node:url';
const [file, app, runner, output, stage] = process.argv.slice(1);
const c = await import(pathToFileURL(file));
const source = await c.releaseSource(app);
if (await c.verifyReleaseInputs(runner, source, stage, 'PASS', output) !== 'PASS') throw Error('release verification failed');
'@
    $inputs = @($checks, $appRoot, $runnerDir, $distRoot)
    if ($PSBoundParameters.ContainsKey('Stage')) {
        if (-not $Stage) { throw 'Missing staging directory' }
        $inputs += $Stage
    }
    & node --input-type=module -e $verify @inputs
    if ($LASTEXITCODE -ne 0) { throw 'Release receipt or staging verification failed' }
}

function Invoke-RunnerInjection {
    param([string]$ScriptPath, [string]$Config, [string]$RuntimeRoot, [switch]$SkipBuild)

    $arguments = @('-NoProfile', '-File', $ScriptPath, '-Config', $Config)
    if ($SkipBuild) {
        $arguments += '-CleanupOnly'
    } else {
        $arguments += @('-RuntimeRoot', $RuntimeRoot, '-SkipRuntimeConfig')
    }
    Invoke-Native -FilePath (Get-Process -Id $PID).Path -Arguments $arguments
}

function Get-DanmuProductionPackages {
    param([string]$Root)

    $root = (Get-Item -LiteralPath $Root).FullName
    $modulePrefix = (Join-Path $root 'node_modules') + [IO.Path]::DirectorySeparatorChar
    # These exclusions match the existing portable hardening. esbuild is for
    # the widget build. dan-any's pure/adapters entry points skip its SQL stack.
    $unusedDependencies = @{
        '.' = @('esbuild')
        '@dan-uni/dan-any' = @('drizzle-orm', '@electric-sql/pglite', '@electric-sql/pglite-tools')
    }
    $packages = @{}
    $pending = [System.Collections.Generic.Queue[object]]::new()
    $pending.Enqueue(@{ Name = '.'; Path = $root })
    while ($pending.Count) {
        $package = $pending.Dequeue()
        $manifest = Get-Content -LiteralPath (Join-Path $package.Path 'package.json') -Raw |
            ConvertFrom-Json -AsHashtable
        $dependencies = @{}
        foreach ($name in $manifest.dependencies.Keys) { $dependencies[$name] = $false }
        foreach ($name in $manifest.optionalDependencies.Keys) { $dependencies[$name] = $true }
        foreach ($name in $manifest.peerDependencies.Keys) {
            if (-not $dependencies.ContainsKey($name)) {
                $dependencies[$name] = $manifest.peerDependenciesMeta -and
                    $manifest.peerDependenciesMeta[$name].optional -eq $true
            }
        }
        foreach ($name in $dependencies.Keys) {
            if ($name -in $unusedDependencies[$package.Name]) { continue }
            if ($name -notmatch '^(?:@[a-z0-9_~][a-z0-9_.~-]*/)?[a-z0-9_~][a-z0-9_.~-]*$') {
                throw "Invalid dependency name '$name' in $($package.Name)."
            }

            # Search from the physical package directory, as Node does after
            # resolving pnpm junctions. This includes pnpm's adjacent links.
            $dependency = $null
            $search = [IO.DirectoryInfo]::new($package.Path)
            while ($search -and $search.FullName.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) {
                if ($search.Name -ne 'node_modules') {
                    $candidate = Join-Path $search.FullName "node_modules/$name"
                    if (Test-Path -LiteralPath (Join-Path $candidate 'package.json') -PathType Leaf) {
                        $dependency = Get-Item -LiteralPath $candidate
                        if ($dependency.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                            $dependency = $dependency.ResolveLinkTarget($true)
                        }
                        break
                    }
                }
                if ($search.FullName -eq $root) { break }
                $search = $search.Parent
            }
            if (-not $dependency) {
                if ($dependencies[$name]) { continue }
                throw "Missing installed dependency '$name' required by $($package.Name)."
            }
            if (-not $dependency.FullName.StartsWith($modulePrefix, [StringComparison]::OrdinalIgnoreCase)) {
                throw "Dependency '$name' resolves outside the sidecar's node_modules."
            }
            if ($packages.ContainsKey($name)) {
                if ($packages[$name] -ne $dependency.FullName) {
                    throw "Dependency '$name' has multiple installed locations. Review the dependency graph before flattening it."
                }
                continue
            }
            $packages[$name] = $dependency.FullName
            $pending.Enqueue(@{ Name = $name; Path = $dependency.FullName })
        }
    }
    return $packages
}

function Get-DanmuCopyFiles {
    param([string]$Root, [switch]$Dependency)

    $directories = [System.Collections.Generic.Stack[IO.DirectoryInfo]]::new()
    $directories.Push((Get-Item -LiteralPath $Root))
    while ($directories.Count) {
        $directory = $directories.Pop()
        foreach ($entry in Get-ChildItem -LiteralPath $directory.FullName -Force) {
            if ($entry.Name -in @('.git', '.env', '.env.local')) { continue }
            if ($entry.PSIsContainer -and $entry.Name -eq 'node_modules') { continue }
            $relative = [IO.Path]::GetRelativePath($Root, $entry.FullName)
            if (-not $Dependency -and $relative -eq 'node.exe') { continue }
            if ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                throw "Unexpected link in sidecar copy: $($entry.FullName)"
            }
            if ($entry.Name -in @('.gitattributes', '.gitignore')) { continue }
            if ($Dependency -and $entry.Name -in @('.history', '.eslintrc')) { continue }
            if ($entry.PSIsContainer) {
                if (-not $Dependency -and $relative -match '^danmu_api[/\\]tests$') { continue }
                $directories.Push($entry)
                continue
            }
            if ($Dependency -and $entry.Name -notmatch '^(?:LICENSE|LICENCE|NOTICE|COPYING)|^package\.json$') {
                $runtime = $entry.Extension -in @('.js', '.cjs', '.mjs', '.json', '.node')
                if ($entry.Name -match '\.(?:map|[cm]?ts|md)$') { continue }
                if (-not $runtime -and $entry.Name -match '^(?:README|CHANGELOG|HISTORY)') { continue }
                # These directories occasionally contain published runtime
                # assets. Keep those and discard explicitly named JS tests.
                if ($relative -match '(^|[/\\])(?:tests?|__tests__|docs?|examples?|benchmarks?|\.github)[/\\]' -and
                    (-not $runtime -or $entry.Name -match '\.(?:test|spec)\.[cm]?js$')) { continue }
            }
            [pscustomobject]@{ Source = $entry; Relative = $relative }
        }
    }
}

function Get-DanmuDependencyFiles {
    param([string]$Root)

    $packages = Get-DanmuProductionPackages -Root $Root
    foreach ($name in $packages.Keys | Sort-Object) {
        foreach ($file in Get-DanmuCopyFiles -Root $packages[$name] -Dependency) {
            if ($name -eq '@redis/client' -and
                $file.Relative.Replace('\', '/') -eq 'dist/lib/opentelemetry/utils/test.util.js') { continue }
            $file.Relative = Join-Path "node_modules/$name" $file.Relative
            $file
        }
    }
}

function Copy-DanmuFiles {
    param([object[]]$Files, [string]$Destination)

    foreach ($file in $Files) {
        $target = Join-Path $Destination $file.Relative
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($target))
        [IO.File]::Copy($file.Source.FullName, $target)
    }
}

function Write-DanmuBudget {
    param([string]$Label, [int]$Files, [long]$Bytes)

    Write-Step ('{0}: {1} files / {2:F3} MiB (budget: {3} files / {4} MiB, excludes node.exe)' -f
        $Label, $Files, ($Bytes / 1MB), $MaxDanmuApiFiles, $MaxDanmuApiSizeMB)
    if ($Files -gt $MaxDanmuApiFiles -or $Bytes -gt ($MaxDanmuApiSizeMB * 1MB)) {
        throw "$Label exceeds the danmu_api packaging budget."
    }
}

function Stage-DanmuSidecar {
    param(
        [object[]]$SourceFiles,
        [object[]]$DependencyFiles,
        [string]$SidecarDir,
        [string]$SidecarEnv,
        [string]$PwshExe
    )

    if (Test-Path -LiteralPath $sidecarDir) {
        throw "Expected a fresh danmu_api staging directory: $sidecarDir"
    }
    Copy-DanmuFiles -Files $SourceFiles -Destination $sidecarDir

    # Apply source hardening before copying the resolved production packages.
    Invoke-Native -FilePath $pwshExe -Arguments @(
        '-NoProfile', '-File', $sidecarHardeningScript, '-SidecarRoot', $sidecarDir
    )
    Copy-DanmuFiles -Files $DependencyFiles -Destination $sidecarDir
    Write-Step "copied danmu_api source and flattened production dependencies -> $sidecarDir"

    foreach ($required in @('danmu_api/server.js', 'LICENSE', 'start_hidden.vbs', 'start_danmu_api.ps1')) {
        if (-not (Test-Path -LiteralPath (Join-Path $sidecarDir $required))) {
            throw "danmu_api payload is missing $required (launcher contract: start_hidden.vbs + danmu_api/server.js + LICENSE)"
        }
    }

    # Never ship the developer's machine-local sidecar secrets. The local .env may
    # carry a proxy URL/token; an explicit sanitized file can be supplied instead.
    $stagedConfigDir = Join-Path $sidecarDir 'config'
    $stagedEnv = Join-Path $stagedConfigDir '.env'
    if ($sidecarEnv) {
        New-Item -ItemType Directory -Path $stagedConfigDir -Force | Out-Null
        Copy-Item -LiteralPath $sidecarEnv -Destination $stagedEnv -Force
        Write-Step 'bundled explicit -SidecarEnvPath (review its contents before publishing)'
    } elseif (Test-Path -LiteralPath (Join-Path $stagedConfigDir '.env.example')) {
        # A live example order looks like a user override to hasConfiguredSourceOrder.
        # Keep the template's BOM, line endings and other defaults byte-for-byte.
        $example = Join-Path $stagedConfigDir '.env.example'
        $utf8 = [Text.UTF8Encoding]::new($false, $true)
        $template = $utf8.GetString([IO.File]::ReadAllBytes($example))
        $generated = $template -replace '(?m)^(\uFEFF?)(?=[ \t]*(?:export[ \t]+)?SOURCE_ORDER[ \t]*=)', '$1# '
        $rateKey = '(?m)^(\uFEFF?[ \t]*(?:export[ \t]+)?RATE_LIMIT_MAX_REQUESTS[ \t]*=[ \t]*)'
        if ($generated -match $rateKey) {
            $generated = $generated -replace ($rateKey + '[^#\r\n]*?(?=[ \t]*(?:#|\r?$))'), '${1}12'
        } else {
            $eol = if ($template.Contains("`r`n")) { "`r`n" } else { "`n" }
            if ($generated.Trim([char]0xFEFF) -and !$generated.EndsWith("`n")) { $generated += $eol }
            $generated += "RATE_LIMIT_MAX_REQUESTS=12$eol"
        }
        [IO.File]::WriteAllText($stagedEnv, $generated, $utf8)
        Write-Step 'created config/.env from upstream .env.example with managed SOURCE_ORDER left unset'
    } else {
        Write-Step 'no sidecar config/.env bundled; upstream defaults apply'
    }

    # A hand-supplied -SidecarEnvPath is Vela-owned, so it must not carry machine
    # paths either (the vendored checkout tree itself is excluded from the scan).
    if (Test-Path -LiteralPath $stagedEnv -PathType Leaf) {
        $envHits = Get-DriveLetterHits -Paths @($stagedEnv)
        if ($envHits.Count -gt 0) {
            foreach ($hit in $envHits) {
                Write-Host "  ! $(Format-Hit -Hit $hit -Root $sidecarDir)" -ForegroundColor Red
            }
            throw "danmu_api/config/.env contains $($envHits.Count) drive-letter path(s)."
        }
    }

    $modifications = @'
# VELA-MODIFICATIONS (danmu_api)

This folder ships a modified copy of the AGPL-3.0 licensed `danmu_api`
(https://github.com/huangxd-/danmu_api). Vela's own code is MIT; the sidecar runs
as a separate process behind an HTTP boundary and is never linked into Vela.

Modifications applied by `sidecars/danmu-api/apply_portable_hardening.ps1`
(idempotent, anchored on the upstream 2026-11 source):

1. `danmu_api/utils/server-listen-util.js` - bind to 127.0.0.1 by default
   (`DANMU_API_HOST` can still opt into `::` / `0.0.0.0`).
2. `danmu_api/server.js` - the unauthenticated 5321 URL forwarder only starts
   when `DANMU_API_ENABLE_PROXY=1` is explicitly set. `PROXY_URL` alone
   does not start it.
3. `danmu_api/apis/dandan-api.js` - per-source 6s deadline
   (`DANMU_API_SOURCE_TIMEOUT_MS`) plus a 10 minute breaker after two
   consecutive failures.
4. `danmu_api/apis/dandan-api.js` - `/api/v2/search/anime` without `keyword`
   returns HTTP 400 instead of a server error.
5. Deploy manifests are pruned. The installed production dependency tree is
   flattened without the pnpm store or non-production dependency files.
   esbuild is used for the forward-widget build. @dan-uni/dan-any (LGPL-3.0)
   is retained for its `pure` and `adapters` entry points, which skip its
   drizzle-orm and @electric-sql/pglite database stack.
6. M3 outbound proxy selection uses `VELA_OUTBOUND_PROXY_URL` independently
   of the forwarder. The HTTP adapter checks direct URLs and redirect hops
   against the allowlist and SSRF rules. HTTP, HTTPS and SOCKS5H use remote
   DNS while direct and SOCKS5 routes perform local DNS checks. Forbidden
   hosts and literal addresses remain blocked.
7. Management routes under `/_vela/admin/` require a loopback client and
   the `x-vela-admin-token` header matching `VELA_ADMIN_TOKEN`. Log filtering
   redacts the management token, proxy credentials and direct URLs.

Per AGPL-3.0 section 5, the complete corresponding source of this modified
sidecar is included in this folder; the license text is `danmu_api/LICENSE`.
The matching unmodified upstream release and the patch script are recorded in
Vela's `UPSTREAM.md` / `THIRD_PARTY_LICENSES.md`.
'@

    $agplNotice = @'
VELA / danmu_api - AGPL-3.0 notice

The danmu_api sidecar bundled in this folder is a separate Node.js process
fork of the AGPL-3.0 project https://github.com/huangxd-/danmu_api.

- License: GNU Affero General Public License v3.0 (see LICENSE in this folder).
- Source: this folder contains the modified source tree, the bundled node.exe
  runtime (MIT, see <Vela>/LICENSES/Node.LICENSE) and VELA-MODIFICATIONS.md.
- Isolation: Vela talks to the sidecar over HTTP on 127.0.0.1 only. No danmu_api
  code is linked into the Flutter application, which stays MIT licensed.
- Privacy: the sidecar is started on demand by the player; it never listens on
  a public interface unless the user explicitly sets DANMU_API_HOST.
'@

    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $modifications += "`nModified during packaging on $([DateTime]::UtcNow.ToString('yyyy-MM-dd')) UTC.`n"
    [System.IO.File]::WriteAllText((Join-Path $sidecarDir 'VELA-MODIFICATIONS.md'), $modifications, $utf8NoBom)
    [System.IO.File]::WriteAllText((Join-Path $sidecarDir 'VELA-AGPL-NOTICE.txt'), $agplNotice, $utf8NoBom)
    Write-Step 'wrote danmu_api/VELA-MODIFICATIONS.md + VELA-AGPL-NOTICE.txt'
}

function Assert-RunnerPayload {
    param([string]$Root)

    foreach ($required in @('vela_desktop.exe', 'libmpv-2.dll', 'data')) {
        if (-not (Test-Path -LiteralPath (Join-Path $Root $required))) {
            throw "Staged payload is missing $required (build/inject step failed?)"
        }
    }
    # sqlite3 3.9.3, lib/src/hook/asset_hashes.dart (sqlite3.x64.windows.dll).
    # Update together with pubspec.lock and THIRD_PARTY_LICENSES.md.
    $sqlite = Join-Path $Root 'sqlite3.dll'
    $expected = '61c94505a71d0517cc4ad2739419b2392fd9c0300e8d00a6e7435fe9368df292'
    if (-not (Test-Path -LiteralPath $sqlite -PathType Leaf) -or
        (Get-FileHash -LiteralPath $sqlite -Algorithm SHA256).Hash -ne $expected) {
        throw 'Missing or unexpected sqlite3.dll. Rebuild with the locked Native Assets hook.'
    }
    $manifest = Join-Path $Root 'data/flutter_assets/NativeAssetsManifest.json'
    $assets = Get-Content -LiteralPath $manifest -Raw | ConvertFrom-Json
    $entry = $assets.'native-assets'.windows_x64.'package:sqlite3/src/ffi/libsqlite3.g.dart'
    if ($entry.Count -ne 2 -or $entry[0] -cne 'absolute' -or $entry[1] -cne 'sqlite3.dll') {
        throw 'Invalid SQLite mapping in NativeAssetsManifest.json'
    }
    # Scan the runner and AOT image, including unaligned UTF-16LE strings.
    # Do not print the matching string or the local build account.
    foreach ($binary in 'data/app.so', 'vela_desktop.exe') {
        $bytes = [IO.File]::ReadAllBytes((Join-Path $Root $binary))
        $image = [Text.Encoding]::ASCII.GetString($bytes).Replace("`0", '')
        if ($image -match '(?i)(?:[a-z](?::|%3a)|file:)(?:[\\/]|%2f|%5c)+(?:users|home)(?:[\\/]|%2f|%5c)') {
            throw "User profile path detected in $binary. Rebuild from a neutral directory."
        }
    }
}

function Invoke-PayloadHygiene {
    param([string]$Root)

    Write-Section 'Payload hygiene'

    # ADR-001: never ship the ANGLE Vulkan loader or SwiftShader, or the system GPU
    # driver ICD is bypassed. Symbols and local secrets never belong in a payload.
    $removablePatterns = @('vulkan-1.dll', 'vk_swiftshader.dll', 'native_assets.json', '*.pdb', '*.exp', '*.lib')
    $blockingPatterns = @(
        'cookies.txt', '*.local.conf', '*.onnx', '*.engine', '*.trt', '*.7z',
        'aji*.dll', 'nvinfer_*.dll'
    )

    foreach ($pattern in $removablePatterns) {
        Get-ChildItem -LiteralPath $Root -Recurse -File -Force -Filter $pattern -ErrorAction SilentlyContinue |
            ForEach-Object {
                Write-Step "removed $($_.FullName.Substring($Root.Length).TrimStart('\'))"
                Remove-Item -LiteralPath $_.FullName -Force
            }
    }

    $blocked = New-Object System.Collections.Generic.List[string]
    Get-ChildItem -LiteralPath $Root -Recurse -Force |
        Where-Object { $_.Name -in @('.qoder', 'vela_runtime.json',
            'uosc_danmaku', 'uosc_danmaku.conf', 'danmaku-history.json') } |
        ForEach-Object { $blocked.Add([IO.Path]::GetRelativePath($Root, $_.FullName)) }
    foreach ($pattern in $blockingPatterns) {
        Get-ChildItem -LiteralPath $Root -Recurse -File -Force -Filter $pattern -ErrorAction SilentlyContinue |
            ForEach-Object { $blocked.Add($_.FullName.Substring($Root.Length).TrimStart('\')) }
    }
    if ($blocked.Count -gt 0) {
        throw "Payload contains files that must never ship: $($blocked -join ', ')"
    }
    Write-Step 'zero-Rehost and local-file checks passed'

    $stagingTextFiles = Get-ChildItem -LiteralPath $Root -Recurse -File -Force |
        Where-Object {
            (Test-IsTextFile -File $_) -and
            (-not (Test-IsVendoredPayloadPath -Root $Root -Path $_.FullName))
        } |
        ForEach-Object { $_.FullName }
    $stagingHits = Get-DriveLetterHits -Paths $stagingTextFiles
    if ($stagingHits.Count -gt 0) {
        foreach ($hit in $stagingHits) {
            Write-Host "  ! $(Format-Hit -Hit $hit -Root $Root)" -ForegroundColor Red
        }
        throw "Payload contains $($stagingHits.Count) drive-letter path(s); fix packaging/portable_runtime.json or the injected assets."
    }
    Write-Step 'payload text files free of drive-letter paths (vendored danmu_api tree excluded)'
}

function Assert-StagedDanmuBudget {
    param([string]$Root)

    $nodeTarget = Join-Path $Root 'node.exe'
    $sidecarStats = Get-ChildItem -LiteralPath $Root -Recurse -File -Force |
        Where-Object { $_.FullName -ne $nodeTarget } | Measure-Object -Property Length -Sum
    Write-DanmuBudget -Label 'staged danmu_api' -Files $sidecarStats.Count -Bytes $sidecarStats.Sum
}

# Loaded by the standalone prune test without invoking the release pipeline.
if ($MyInvocation.InvocationName -eq '.') { return }

# ---------------------------------------------------------------------------
# Input resolution
# ---------------------------------------------------------------------------
Write-Section 'Inputs'

if (Test-Path Env:VELA_TEST_BRIDGE) {
    throw 'Unset VELA_TEST_BRIDGE before preparing release artifacts.'
}

if (-not (Test-Path -LiteralPath $pubspecPath)) {
    throw "pubspec.yaml not found: $pubspecPath"
}
if (-not (Test-Path -LiteralPath $installerScript)) {
    throw "NSIS script not found: $installerScript"
}
if (-not (Test-Path -LiteralPath $portableConfigTemplate)) {
    throw "Portable runtime template not found: $portableConfigTemplate"
}
$portableConfig = Get-Content -LiteralPath $portableConfigTemplate -Raw -Encoding utf8 | ConvertFrom-Json
if ([string]$portableConfig.danmuApiLauncherPath -cne 'danmu_api/start_hidden.vbs') {
    throw "portable_runtime.json must point danmuApiLauncherPath at danmu_api/start_hidden.vbs"
}
foreach ($field in @('ajiRuntimeRoot', 'animejanaiConfPath', 'defaultMediaDir', 'mpvLogFile')) {
    $value = [string]$portableConfig.$field
    if ($value -and ([IO.Path]::IsPathRooted($value) -or [regex]::IsMatch($value, $script:DriveLetterPattern))) {
        throw "portable_runtime.json field $field must stay empty or relative"
    }
}
if (-not (Test-Path -LiteralPath $appIcon -PathType Leaf)) {
    throw "App icon not found: $appIcon (NSIS MUI_ICON/MUI_UNICON and the runner both use it)"
}
if (-not (Test-Path -LiteralPath $sidecarHardeningScript)) {
    throw "Sidecar hardening script not found: $sidecarHardeningScript"
}

$appVersion = Get-AppVersion -Path $pubspecPath
# Use the same release version for both filenames and NSIS product metadata.
$setupPath = Join-Path $distRoot "Vela-Setup-$($appVersion.Version).exe"
$zipPath = Join-Path $distRoot "Vela-$($appVersion.Version)-portable.zip"
Write-Step "repo root       : $repoRoot"
Write-Step "config          : $Config"
Write-Step "app version     : $($appVersion.Version) (VIProductVersion $($appVersion.Quad))"
Write-Step "output dir      : $distRoot"

$flutterExe = $null
if (-not $SkipBuild) {
    $flutterExtra = @()
    if ($env:FLUTTER_ROOT) {
        $flutterExtra += (Join-Path $env:FLUTTER_ROOT 'bin\flutter.bat')
    }
    $flutterExe = Resolve-ToolPath -Explicit $FlutterBin -EnvName 'FLUTTER_BIN' `
        -CandidateNames @('flutter.bat', 'flutter') `
        -ExtraPaths $flutterExtra
}

$ajiRoot = $null
$libmpvSource = $null
$ajiCandidate = $AjiRuntimeRoot
if ([string]::IsNullOrWhiteSpace($ajiCandidate)) {
    $ajiCandidate = [System.Environment]::GetEnvironmentVariable('VELA_AJI_ROOT')
}
if (-not [string]::IsNullOrWhiteSpace($ajiCandidate)) {
    $ajiRoot = [System.Environment]::ExpandEnvironmentVariables($ajiCandidate)
    if (Test-Path -LiteralPath $ajiRoot -PathType Container) {
        $ajiRoot = (Resolve-Path -LiteralPath $ajiRoot).Path
        $libmpvCandidate = Join-Path $ajiRoot 'libmpv-2.dll'
        if (Test-Path -LiteralPath $libmpvCandidate -PathType Leaf) {
            $libmpvSource = $libmpvCandidate
        }
    } else {
        $ajiRoot = $null
    }
}

$danmuRoot = $null
$danmuCandidate = $DanmuApiRoot
if ([string]::IsNullOrWhiteSpace($danmuCandidate)) {
    $danmuCandidate = [System.Environment]::GetEnvironmentVariable('VELA_DANMU_API_ROOT')
}
if (-not [string]::IsNullOrWhiteSpace($danmuCandidate)) {
    $danmuRoot = [System.Environment]::ExpandEnvironmentVariables($danmuCandidate)
    if (-not (Test-Path -LiteralPath $danmuRoot -PathType Container)) {
        $danmuRoot = $null
    } else {
        $danmuRoot = (Resolve-Path -LiteralPath $danmuRoot).Path
    }
}

$nodePath = Resolve-ToolPath -Explicit $NodeExe -EnvName 'VELA_NODE_BIN' `
    -CandidateNames @('node.exe', 'node')

$sevenZrPath = Resolve-ToolPath -Explicit $SevenZrExe -EnvName 'VELA_7ZR_BIN' `
    -CandidateNames @('7zr.exe', '7zr')

$sidecarEnv = $null
if (-not [string]::IsNullOrWhiteSpace($SidecarEnvPath)) {
    $envCandidate = [System.Environment]::ExpandEnvironmentVariables($SidecarEnvPath)
    if (Test-Path -LiteralPath $envCandidate -PathType Leaf) {
        $sidecarEnv = (Resolve-Path -LiteralPath $envCandidate).Path
    }
}

$welcomeTools = if (-not $ClassicInstaller) { Get-WelcomeToolchain }
$makensisCandidates = @()
foreach ($base in @(${env:ProgramFiles(x86)}, $env:ProgramFiles)) {
    if (-not [string]::IsNullOrWhiteSpace($base)) {
        $makensisCandidates += (Join-Path $base 'NSIS\makensis.exe')
    }
}
$makensisPath = Resolve-ToolPath -Explicit $Makensis -EnvName 'MAKENSIS' `
    -CandidateNames @('makensis.exe', 'makensis') `
    -ExtraPaths $makensisCandidates

# Re-invoke PowerShell 7 without profile for the sibling scripts.
$pwshExe = (Get-Process -Id $PID).Path

$missing = New-Object System.Collections.Generic.List[string]
if (-not $SkipBuild -and -not $flutterExe) {
    $missing.Add('Flutter CLI (-FlutterBin / FLUTTER_BIN / FLUTTER_ROOT / PATH)')
}
if ($SkipBuild -and -not (Test-Path -LiteralPath $runnerDir -PathType Container)) {
    $missing.Add("$runnerDir ($Config runner output required by -SkipBuild)")
} elseif ($SkipBuild -and -not (Test-Path -LiteralPath (Join-Path $runnerDir 'libmpv-2.dll') -PathType Leaf)) {
    $missing.Add("$runnerDir/libmpv-2.dll (-SkipBuild does not replace libmpv)")
}
if (-not $libmpvSource) {
    $missing.Add('-AjiRuntimeRoot / VELA_AJI_ROOT containing libmpv-2.dll')
}
if (-not $danmuRoot) {
    $missing.Add('-DanmuApiRoot / VELA_DANMU_API_ROOT (danmu_api checkout)')
} else {
    # The launchers and AGPL text are checked again after staging, but a
    # missing one must fail before the 20+ minute Flutter build, not after it.
    foreach ($required in @('danmu_api/server.js', 'LICENSE', 'start_hidden.vbs', 'start_danmu_api.ps1')) {
        if (-not (Test-Path -LiteralPath (Join-Path $danmuRoot $required) -PathType Leaf)) {
            $missing.Add("$danmuRoot/$required (danmu_api checkout)")
        }
    }
}
if (-not $nodePath) {
    $missing.Add('-NodeExe / VELA_NODE_BIN pointing at node.exe')
}
if (-not $sevenZrPath) {
    $missing.Add('-SevenZrExe / VELA_7ZR_BIN pointing at 7zr.exe (Scheme 1A extractor)')
}
if (-not [string]::IsNullOrWhiteSpace($SidecarEnvPath) -and -not $sidecarEnv) {
    $missing.Add('-SidecarEnvPath pointing at an existing .env file')
}
if (-not $makensisPath) {
    $missing.Add('-Makensis / MAKENSIS / NSIS install dir (makensis.exe)')
}
if (-not $ClassicInstaller -and -not $welcomeTools) {
    $missing.Add('MSVC x86 and Windows SDK for the welcome screen (or pass -ClassicInstaller)')
}

# Static payload inputs that the build never produces: fail (and report) here
# so PlanOnly covers the whole pipeline instead of only the toolchain.
foreach ($notice in @('LICENSE', 'THIRD_PARTY_LICENSES.md', 'UPSTREAM.md')) {
    if (-not (Test-Path -LiteralPath (Join-Path $repoRoot $notice) -PathType Leaf)) {
        $missing.Add("$notice (notice file copied into the payload)")
    }
}
$licensesDir = Join-Path $repoRoot 'LICENSES'
$licenseCount = 0
if (-not (Test-Path -LiteralPath $licensesDir -PathType Container)) {
    $missing.Add('LICENSES/ (bundled runtime license texts)')
} else {
    $licenseCount = (Get-ChildItem -LiteralPath $licensesDir -File).Count
    foreach ($license in @('Node.LICENSE', 'NSIS.LICENSE', '7zr-LZMA-SDK.NOTICE.txt', 'GPL-2.0.txt', 'LGPL-2.1.txt', 'AGPL-3.0.txt', 'libmpv-FFmpeg-NOTICE.txt', 'sqlite3-MIT.txt', 'OpenCC-APACHE-2.0.txt')) {
        if (-not (Test-Path -LiteralPath (Join-Path $licensesDir $license) -PathType Leaf)) {
            $missing.Add("LICENSES/$license")
        }
    }
}

$nodeVersion = $null
if ($nodePath) {
    try {
        $nodeVersion = (& $nodePath --version 2>$null | Select-Object -First 1)
    } catch {
        $nodeVersion = $null
    }
    if ($nodeVersion -match '^v(?<major>\d+)\.') {
        # danmu_api requires Node.js 20 or newer (sidecars/danmu-api/README.md).
        if ([int]$Matches['major'] -lt 20) {
            $missing.Add("Node.js >= 20 for the danmu_api sidecar (found $nodeVersion)")
        }
    } else {
        $missing.Add("$nodePath --version (unreadable node runtime)")
    }
}

$libmpvSourceHash = $null
if ($libmpvSource) {
    $libmpvSourceHash = (Get-FileHash -LiteralPath $libmpvSource -Algorithm SHA256).Hash.ToLowerInvariant()
}

$sevenZrSourceHash = $null
$sevenZrSourceBytes = $null
$sevenZrInputVerified = $null
if ($sevenZrPath) {
    $sevenZrSourceBytes = (Get-Item -LiteralPath $sevenZrPath).Length
    $sevenZrSourceHash = (Get-FileHash -LiteralPath $sevenZrPath -Algorithm SHA256).Hash.ToLowerInvariant()
    $sevenZrInputVerified = ($sevenZrSourceHash -eq $sevenZrSha256) -and
        ($sevenZrSourceBytes -eq $sevenZrSizeBytes)
}

$localSidecarEnv = $danmuRoot -and (Test-Path -LiteralPath (Join-Path $danmuRoot 'config/.env') -PathType Leaf)
$hasSidecarEnvExample = $danmuRoot -and (Test-Path -LiteralPath (Join-Path $danmuRoot 'config/.env.example') -PathType Leaf)
if ($sidecarEnv) {
    $sidecarEnvPlan = "explicit -SidecarEnvPath ($sidecarEnv)"
} elseif (-not $danmuRoot) {
    $sidecarEnvPlan = 'unknown (danmu_api checkout missing)'
} elseif ($hasSidecarEnvExample) {
    $sidecarEnvPlan = if ($localSidecarEnv) {
        'checkout config/.env excluded; generated from config/.env.example'
    } else {
        'generated from config/.env.example (no checkout .env present)'
    }
} else {
    $sidecarEnvPlan = 'none bundled (upstream defaults; no config/.env)'
}

Write-Step ("flutter         : {0}" -f ($flutterExe ?? '<missing>'))
Write-Step ("libmpv source   : {0}" -f ($libmpvSource ?? '<missing>'))
Write-Step ("libmpv sha256   : {0}" -f ($libmpvSourceHash ?? '<missing>'))
Write-Step ("danmu_api root  : {0}" -f ($danmuRoot ?? '<missing>'))
Write-Step ("sidecar .env    : $sidecarEnvPlan")
Write-Step ("node.exe        : {0}" -f ($nodePath ?? '<missing>'))
Write-Step ("node version    : {0}" -f ($nodeVersion ?? '<unknown>'))
Write-Step ("licenses        : {0}" -f $(if ($licenseCount -gt 0) { "$licenseCount files in LICENSES/" } else { '<missing>' }))
Write-Step ("makensis        : {0}" -f ($makensisPath ?? '<missing>'))
Write-Step ("app icon        : $appIcon")
Write-Step ("installer       : $setupPath")
Write-Step ("portable zip    : $zipPath")

if (-not $SkipBuild -and -not (Test-Path -LiteralPath (Join-Path $appRoot 'windows'))) {
    throw "Flutter Windows runner is missing: $appRoot/windows"
}

$sidecarFiles = @()
$dependencyFiles = @()
if ($danmuRoot -and (Test-Path -LiteralPath (Join-Path $danmuRoot 'package.json') -PathType Leaf)) {
    $sidecarFiles = @(Get-DanmuCopyFiles -Root $danmuRoot)
    $dependencyFiles = @(Get-DanmuDependencyFiles -Root $danmuRoot)
    $dependencyStats = $dependencyFiles.Source | Measure-Object -Property Length -Sum
    Write-DanmuBudget -Label 'danmu_api production dependencies' -Files $dependencyStats.Count -Bytes $dependencyStats.Sum
    if ($PlanOnly) {
        $plannedStats = ($sidecarFiles + $dependencyFiles).Source | Measure-Object -Property Length -Sum
        Write-Step ('danmu_api copy inventory before portable hardening and generated files: {0} files / {1:F3} MiB (excludes node.exe)' -f
            $plannedStats.Count, ($plannedStats.Sum / 1MB))
    }
} else {
    if ($danmuRoot) { $missing.Add('danmu_api checkout package.json') }
    Write-Step "danmu_api budget: $MaxDanmuApiFiles files / $MaxDanmuApiSizeMB MiB (excludes node.exe, measurements require an installed checkout)"
}

if ($PlanOnly) {
    Write-Section 'Plan'
    if ($SkipBuild) {
        Write-Step "1-4. skipped (-SkipBuild): reuse $runnerDir after retired asset cleanup"
    } else {
        Write-Step '1. check target vela_desktop.exe and refuse a locked build (LNK1168 guard)'
        Write-Step '2. flutter pub get -> link_plugins.ps1 -> flutter analyze -> flutter test'
        Write-Step "3. flutter build windows --$($Config.ToLowerInvariant())"
        Write-Step '4. inject_runtime.ps1 -SkipRuntimeConfig (libmpv)'
    }
    Write-Step "5. stage runner output -> $stagingDir"
    Write-Step "6. copy pruned danmu_api sidecar (.env: $sidecarEnvPlan), harden the staged copy, bundle node.exe and AGPL notice"
    Write-Step '7. copy LICENSE, LICENSES/, THIRD_PARTY_LICENSES.md, UPSTREAM.md'
    Write-Step '8. remove vulkan-1.dll / vk_swiftshader.dll / *.pdb, run zero-Rehost and drive-letter scans, enforce the sidecar budget'
    Write-Step '9. write staging vela_runtime.json from packaging/portable_runtime.json'
    if (-not $ClassicInstaller) { Write-Step '10a. compile x86 VelaWelcome.dll outside the portable payload' }
    Write-Step '10b. makensis /DPAYLOAD_DIR /DOUTPUT_FILE /DPAYLOAD_SIZE_KB /DAPP_VERSION /DAPP_VERSION_QUAD /DICON_FILE'
    Write-Step '11. Compress-Archive portable zip + SHA256SUMS.txt'
    Write-Host ''
    # Scheme 1A extractor lock: the pinned 7zr.exe is the only binary Vela lets
    # itself ship for managed enhancements, so report its state here and refuse a
    # tampered or swapped copy before the (long) Flutter build even starts.
    if (-not $sevenZrPath) {
        Write-Host 'PlanOnly: 7zr.exe -> missing (pass -SevenZrExe / VELA_7ZR_BIN)' -ForegroundColor Yellow
    } elseif ($sevenZrInputVerified -eq $true) {
        Write-Host "PlanOnly: 7zr.exe -> $sevenZrPath (verified: sha256 $sevenZrSha256, $sevenZrSizeBytes bytes)" -ForegroundColor Green
    } else {
        Write-Host "PlanOnly: 7zr.exe -> $sevenZrPath (MISMATCH: sha256 $sevenZrSourceHash, $sevenZrSourceBytes bytes; expected sha256 $sevenZrSha256, $sevenZrSizeBytes bytes)" -ForegroundColor Red
        throw '7zr.exe failed the Scheme 1A lock (SHA-256 / byte size mismatch); refusing to package.'
    }
    if ($missing.Count -gt 0) {
        Write-Host "PlanOnly: $($missing.Count) input(s) missing on this machine; the full run is blocked until they are provided:" -ForegroundColor Yellow
        foreach ($item in $missing) {
            Write-Host "  ! $item" -ForegroundColor Yellow
        }
    } else {
        Write-Host 'PlanOnly: all inputs resolved; ready to build.' -ForegroundColor Green
    }
    return
}

if ($missing.Count -gt 0) {
    foreach ($item in $missing) {
        Write-Host "  ! missing input: $item" -ForegroundColor Yellow
    }
    throw "Packaging input(s) missing ($($missing.Count)). Run with -PlanOnly for the checklist."
}

New-Item -ItemType Directory -Path $distRoot -Force | Out-Null

# ---------------------------------------------------------------------------
# Gate + build
# ---------------------------------------------------------------------------
if (-not $SkipBuild) {
    Write-Section 'Gate'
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

    Invoke-Native -FilePath $flutterExe -Arguments @('pub', 'get') -WorkingDirectory $appRoot
    Invoke-Native -FilePath $pwshExe -Arguments @(
        '-NoProfile', '-File', $linkPluginsScript, '-ProjectRoot', $appRoot
    )
    Invoke-Native -FilePath $flutterExe -Arguments @('analyze') -WorkingDirectory $appRoot
    Invoke-Native -FilePath $flutterExe -Arguments @('test') -WorkingDirectory $appRoot

    Write-Section 'Build'
    Invoke-Native -FilePath $flutterExe `
        -Arguments @('build', 'windows', "--$($Config.ToLowerInvariant())", '--no-pub', '--dart-define=VELA_TEST_BRIDGE=false') `
        -WorkingDirectory $appRoot
}

Invoke-RunnerInjection -ScriptPath $injectRuntimeScript -Config $Config -RuntimeRoot $ajiRoot -SkipBuild:$SkipBuild

if (-not (Test-Path -LiteralPath $runnerDir -PathType Container)) {
    throw "Runner output not found: $runnerDir. Run without -SkipBuild first."
}

# ---------------------------------------------------------------------------
# Stage
# ---------------------------------------------------------------------------
Assert-ReleaseInput
Write-Section 'Stage'
if (Test-Path -LiteralPath $stagingRoot) {
    $resolvedStaging = (Resolve-Path -LiteralPath $stagingRoot).Path
    if (-not $resolvedStaging.StartsWith($distRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "Refusing to clean a staging folder outside $distRoot : $resolvedStaging"
    }
    Remove-Item -LiteralPath $stagingRoot -Recurse -Force
}
New-Item -ItemType Directory -Path $stagingDir -Force | Out-Null
Copy-Item -Path (Join-Path $runnerDir '*') -Destination $stagingDir -Recurse -Force
Write-Step "copied $runnerDir -> $stagingDir"

# GPU driver umdlogs appear beside the runner after a local launch. They are
# not part of the application and would fail the portable update layout check.
$driverLogDir = Join-Path $stagingDir 'NVIDIA Corporation'
if (Test-Path -LiteralPath $driverLogDir) {
    Remove-Item -LiteralPath $driverLogDir -Recurse -Force
    Write-Step 'removed NVIDIA driver log folder from staged payload'
}

Assert-RunnerPayload -Root $stagingDir

# ---------------------------------------------------------------------------
# danmu_api sidecar (AGPL-3.0, isolated process)
# ---------------------------------------------------------------------------
Write-Section 'danmu_api sidecar'
$sidecarDir = Join-Path $stagingDir 'danmu_api'
Stage-DanmuSidecar -SourceFiles $sidecarFiles -DependencyFiles $dependencyFiles `
    -SidecarDir $sidecarDir -SidecarEnv $sidecarEnv -PwshExe $pwshExe

Copy-Item -LiteralPath $nodePath -Destination (Join-Path $sidecarDir 'node.exe') -Force
Write-Step "bundled node.exe -> danmu_api/node.exe ($([math]::Round((Get-Item -LiteralPath $nodePath).Length / 1MB, 2)) MB)"

Write-Step 'reminder: keep LICENSES/Node.LICENSE in sync with the bundled node.exe version above'

# ---------------------------------------------------------------------------
# 7zr extractor (Scheme 1A managed enhancement runtime)
# ---------------------------------------------------------------------------
Write-Section '7zr extractor'
if (-not $sevenZrPath) {
    throw 'Scheme 1A extractor missing: pass -SevenZrExe / VELA_7ZR_BIN pointing at 7zr.exe.'
}
if ($sevenZrInputVerified -ne $true) {
    throw "7zr.exe failed the Scheme 1A lock: got sha256 $sevenZrSourceHash / $sevenZrSourceBytes bytes, expected sha256 $sevenZrSha256 / $sevenZrSizeBytes bytes ($sevenZrPath)."
}
$sevenZrToolsDir = Join-Path $stagingDir 'tools'
New-Item -ItemType Directory -Path $sevenZrToolsDir -Force | Out-Null
$sevenZrTarget = Join-Path $sevenZrToolsDir '7zr.exe'
Copy-Item -LiteralPath $sevenZrPath -Destination $sevenZrTarget -Force
$sevenZrStagedHash = (Get-FileHash -LiteralPath $sevenZrTarget -Algorithm SHA256).Hash.ToLowerInvariant()
if ($sevenZrStagedHash -ne $sevenZrSha256) {
    throw "Staged tools/7zr.exe hash $sevenZrStagedHash does not match the pinned $sevenZrSha256."
}
Write-Step "bundled tools/7zr.exe ($sevenZrSizeBytes bytes, sha256 verified)"

# ---------------------------------------------------------------------------
# Licenses
# ---------------------------------------------------------------------------
Write-Section 'Licenses'
$licenseItems = @('LICENSE', 'THIRD_PARTY_LICENSES.md', 'UPSTREAM.md')
foreach ($item in $licenseItems) {
    $source = Join-Path $repoRoot $item
    if (-not (Test-Path -LiteralPath $source -PathType Leaf)) {
        throw "Required notice file missing: $source"
    }
    Copy-Item -LiteralPath $source -Destination (Join-Path $stagingDir $item) -Force
}
$licensesDir = Join-Path $repoRoot 'LICENSES'
if (-not (Test-Path -LiteralPath $licensesDir -PathType Container)) {
    throw "LICENSES/ directory missing: $licensesDir"
}
Copy-Item -LiteralPath $licensesDir -Destination (Join-Path $stagingDir 'LICENSES') -Recurse -Force
$licenseCount = (Get-ChildItem -LiteralPath (Join-Path $stagingDir 'LICENSES') -File).Count
Write-Step "copied LICENSE, THIRD_PARTY_LICENSES.md, UPSTREAM.md and $licenseCount LICENSES/ files"

# ---------------------------------------------------------------------------
# Payload hygiene
# ---------------------------------------------------------------------------
Invoke-PayloadHygiene -Root $stagingDir
Assert-StagedDanmuBudget -Root $sidecarDir

# ---------------------------------------------------------------------------
# Portable runtime config
# ---------------------------------------------------------------------------
Write-Section 'Portable runtime config'
$runtimeConfigPath = Join-Path $stagingDir 'vela_runtime.json'
$portableJson = $portableConfig | ConvertTo-Json -Depth 6
[System.IO.File]::WriteAllText(
    $runtimeConfigPath,
    $portableJson + [Environment]::NewLine,
    (New-Object System.Text.UTF8Encoding($false))
)
Write-Step "wrote vela_runtime.json (launcher: danmu_api/start_hidden.vbs)"

# ---------------------------------------------------------------------------
# Repository hygiene (drive-letter paths must not be hardcoded)
# ---------------------------------------------------------------------------
Write-Section 'Repository hygiene'
$ownedRoots = @(
    (Join-Path $PSScriptRoot ''),
    (Join-Path $appRoot 'scripts'),
    (Join-Path $appRoot 'lib/src/app'),
    (Join-Path $appRoot 'lib/src/ui')
)
$ownedFiles = New-Object System.Collections.Generic.List[string]
foreach ($root in $ownedRoots) {
    Get-ChildItem -LiteralPath $root -Recurse -File -Force -ErrorAction SilentlyContinue |
        Where-Object { Test-IsTextFile -File $_ } |
        ForEach-Object { $ownedFiles.Add($_.FullName) }
}
$gitignore = Join-Path $repoRoot '.gitignore'
if (Test-Path -LiteralPath $gitignore) { $ownedFiles.Add($gitignore) }

$ownedHits = Get-DriveLetterHits -Paths $ownedFiles
if ($ownedHits.Count -gt 0) {
    foreach ($hit in $ownedHits) {
        Write-Host "  ! $(Format-Hit -Hit $hit -Root $repoRoot)" -ForegroundColor Red
    }
    throw "Packaging sources hardcode $($ownedHits.Count) drive-letter path(s)."
}
Write-Step "packaging/, scripts/, lib/src/app, lib/src/ui: no drive-letter paths"

$trackedFiles = New-Object System.Collections.Generic.List[string]
try {
    $tracked = & git -C $repoRoot ls-files 2>$null
    foreach ($relative in $tracked) {
        if ($relative -match '^experiments/') { continue }
        $full = Join-Path $repoRoot $relative
        if (Test-Path -LiteralPath $full -PathType Leaf) {
            $item = Get-Item -LiteralPath $full
            if (Test-IsTextFile -File $item) { $trackedFiles.Add($full) }
        }
    }
} catch {
    Write-Step 'git ls-files unavailable; skipped the repository-wide informational scan'
}
if ($trackedFiles.Count -gt 0) {
    $ownedSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($owned in $ownedFiles) { [void]$ownedSet.Add($owned) }
    $trackedHits = Get-DriveLetterHits -Paths $trackedFiles |
        Where-Object { -not $ownedSet.Contains($_.Path) }
    if ($trackedHits.Count -gt 0) {
        Write-Host "  warning: $($trackedHits.Count) pre-existing drive-letter reference(s) outside the packaging surface (documentation examples and test fixtures, none of them shipped):" -ForegroundColor Yellow
        $shown = 0
        foreach ($hit in $trackedHits) {
            if ($shown -ge 8) {
                Write-Host "    ... and $($trackedHits.Count - $shown) more" -ForegroundColor Yellow
                break
            }
            Write-Host "    $(Format-Hit -Hit $hit -Root $repoRoot)" -ForegroundColor Yellow
            $shown++
        }
    } else {
        Write-Step 'repository-wide scan: clean'
    }
}

# ---------------------------------------------------------------------------
# Payload summary
# ---------------------------------------------------------------------------
Write-Section 'Payload'
$libmpvPath = Join-Path $stagingDir 'libmpv-2.dll'
$libmpvItem = Get-Item -LiteralPath $libmpvPath
$libmpvHash = (Get-FileHash -LiteralPath $libmpvPath -Algorithm SHA256).Hash.ToLowerInvariant()
Write-Step "libmpv-2.dll: $([math]::Round($libmpvItem.Length / 1MB, 2)) MB / $($libmpvItem.Length) bytes"
Write-Step "libmpv-2.dll SHA256: $libmpvHash"

$payloadBytes = (Get-ChildItem -LiteralPath $stagingDir -Recurse -File -Force |
    Measure-Object -Property Length -Sum).Sum
$payloadSizeKb = [int][math]::Ceiling($payloadBytes / 1KB)
Write-Step "payload size: $payloadSizeKb KB ($([math]::Round($payloadBytes / 1MB, 2)) MB)"

# ---------------------------------------------------------------------------
# Installer
# ---------------------------------------------------------------------------
Write-Section 'Installer'
$pluginArg = @()
if (-not $ClassicInstaller) {
    $pluginDir = Join-Path $distRoot 'installer-ui'
    Build-WelcomePlugin -Tools $welcomeTools -Destination $pluginDir
    $pluginArg = @("/DVELA_UI_DIR=$pluginDir")
}
Assert-ReleaseInput -Stage $stagingDir
$nodeVersion = (& (Join-Path $sidecarDir 'node.exe') --version) 2>&1
Write-Step "bundled node --version: $nodeVersion"
if ($LASTEXITCODE -ne 0) { throw 'Bundled Node version check failed' }
if (Test-Path -LiteralPath $setupPath) { Remove-Item -LiteralPath $setupPath -Force }
$makensisArgs = @(
    '/V3',
    '/INPUTCHARSET', 'UTF8',
    "/DPAYLOAD_DIR=$stagingDir",
    "/DOUTPUT_FILE=$setupPath",
    "/DPAYLOAD_SIZE_KB=$payloadSizeKb",
    "/DAPP_VERSION=$($appVersion.Version)",
    "/DAPP_VERSION_QUAD=$($appVersion.Quad)",
    "/DICON_FILE=$appIcon",
    $pluginArg
    $installerScript
)
& $makensisPath @makensisArgs
if ($LASTEXITCODE -ne 0) {
    throw "makensis failed (exit $LASTEXITCODE)"
}
if (-not (Test-Path -LiteralPath $setupPath -PathType Leaf)) {
    throw "makensis reported success but $setupPath does not exist"
}
Write-Step "installer -> $setupPath ($([math]::Round((Get-Item -LiteralPath $setupPath).Length / 1MB, 2)) MB)"

# ---------------------------------------------------------------------------
# Portable zip + checksums
# ---------------------------------------------------------------------------
Write-Section 'Artifacts'
Assert-ReleaseInput -Stage $stagingDir
if (Test-Path -LiteralPath $zipPath) { Remove-Item -LiteralPath $zipPath -Force }
Compress-Archive -Path (Join-Path $stagingDir '*') -DestinationPath $zipPath -CompressionLevel Optimal -Force
Write-Step "portable zip -> $zipPath ($([math]::Round((Get-Item -LiteralPath $zipPath).Length / 1MB, 2)) MB)"

$sums = New-Object System.Collections.Generic.List[string]
foreach ($artifact in @($setupPath, $zipPath)) {
    $hash = (Get-FileHash -LiteralPath $artifact -Algorithm SHA256).Hash.ToLowerInvariant()
    $sums.Add("$hash  $([System.IO.Path]::GetFileName($artifact))")
}
$utf8NoBom = [System.Text.UTF8Encoding]::new($false)
[System.IO.File]::WriteAllText($sumsPath, ($sums -join [Environment]::NewLine) + [Environment]::NewLine, $utf8NoBom)
Write-Step "checksums -> $sumsPath"

Write-Section 'Done'
foreach ($line in $sums) {
    Write-Host "  $line"
}
Write-Host ''
Write-Host "Artifacts in $distRoot (gitignored; never commit dist/)." -ForegroundColor Green
