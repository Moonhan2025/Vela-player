<#
.SYNOPSIS
    Non-destructively syncs Vela source modules and profiles into an existing mpv / mpv-AnimeJaNai runtime directory.

.DESCRIPTION
    Preserves runtime secrets (cookies.txt), local overrides (vela.local.conf), user history/danmaku caches,
    AnimeJaNai managed binaries/scripts, and uosc/bin/ziggy-* native helpers.
    Supports both Copy mode (safe snapshot deployment) and Link mode (NTFS directory junctions + hardlinks
    for live development).

.PARAMETER Target
    Target player root directory (the folder containing mpvnet.exe / mpv.exe and portable_config/).

.PARAMETER Mode
    Copy (default) or Link. Link creates NTFS junctions for script directories so repo edits take effect live.

.PARAMETER Profile
    Hardware profile: win-rtx-tensorrt (default), win-gpu-directml, or portable-glsl.

.PARAMETER SyncAnimeJaNaiConf
    Opt-in switch to also deploy profiles/<Profile>/animejanai.conf to <Target>/animejanai/animejanai.conf.

.PARAMETER DryRun
    Previews all planned actions without modifying any files in Target.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$Target,

    [ValidateSet('Copy', 'Link')]
    [string]$Mode = 'Copy',

    [ValidateSet('win-rtx-tensorrt', 'win-gpu-directml', 'portable-glsl')]
    [string]$Profile = 'win-rtx-tensorrt',

    [switch]$SyncAnimeJaNaiConf,

    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
$RepoRoot = (Resolve-Path -LiteralPath (Split-Path -Parent $PSScriptRoot)).Path
$Utf8NoBom = [System.Text.UTF8Encoding]::new($false)

if (-not (Test-Path -LiteralPath $Target)) {
    throw "Target directory does not exist: $Target"
}
$TargetRoot = (Resolve-Path -LiteralPath $Target).Path
$PortableConfig = Join-Path $TargetRoot 'portable_config'
$Timestamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$BackupRoot = Join-Path $PortableConfig ".vela-backup\$Timestamp"
$script:BackupCreated = $false

function Write-Log {
    param([string]$Tag, [string]$Message)
    $prefix = if ($DryRun) { "[DRYRUN][$Tag]" } else { "[$Tag]" }
    Write-Output "$prefix $Message"
}

function Ensure-Directory {
    param([string]$Path)
    if (Test-Path -LiteralPath $Path) { return }
    if ($DryRun) {
        Write-Log 'MKDIR' $Path
    } else {
        New-Item -ItemType Directory -Force -Path $Path | Out-Null
    }
}

function Backup-PathIfNeeded {
    param([string]$DestPath)
    if (-not (Test-Path -LiteralPath $DestPath)) { return }

    $item = Get-Item -LiteralPath $DestPath -Force
    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
        # Existing junction/symlink: never copy recursively into backup; unlink directly.
        if ($DryRun) {
            Write-Log 'UNLINK' "Remove existing link/junction: $DestPath"
        } else {
            if ($item.PSIsContainer) {
                cmd /c rmdir "`"$DestPath`"" | Out-Null
            } else {
                Remove-Item -LiteralPath $DestPath -Force
            }
        }
        return
    }

    $rel = $DestPath
    if ($DestPath.StartsWith($TargetRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
        $rel = $DestPath.Substring($TargetRoot.Length).TrimStart('\', '/')
    }
    $backupDest = Join-Path $BackupRoot $rel

    if ($DryRun) {
        Write-Log 'BACKUP' "$DestPath -> $backupDest"
    } else {
        if (-not $script:BackupCreated) {
            New-Item -ItemType Directory -Force -Path $BackupRoot | Out-Null
            $script:BackupCreated = $true
        }
        $backupParent = Split-Path -Parent $backupDest
        if (-not (Test-Path -LiteralPath $backupParent)) {
            New-Item -ItemType Directory -Force -Path $backupParent | Out-Null
        }
        Copy-Item -LiteralPath $DestPath -Destination $backupDest -Recurse -Force
    }
}

function Sync-FileItem {
    param(
        [string]$Source,
        [string]$Destination,
        [switch]$AllowHardLink
    )
    if (-not (Test-Path -LiteralPath $Source)) {
        throw "Source file missing: $Source"
    }
    $destDir = Split-Path -Parent $Destination
    Ensure-Directory $destDir
    Backup-PathIfNeeded $Destination

    $useLink = ($Mode -eq 'Link') -and $AllowHardLink
    if ($useLink) {
        $srcRoot = [System.IO.Path]::GetPathRoot($Source)
        $dstRoot = [System.IO.Path]::GetPathRoot($Destination)
        if ($srcRoot -ieq $dstRoot) {
            if ($DryRun) {
                Write-Log 'HARDLINK' "$Destination <=> $Source"
            } else {
                if (Test-Path -LiteralPath $Destination) {
                    Remove-Item -LiteralPath $Destination -Force
                }
                $out = cmd /c mklink /H "`"$Destination`"" "`"$Source`"" 2>&1
                if ($LASTEXITCODE -ne 0) {
                    throw "mklink /H failed for $Destination : $out"
                }
            }
            return
        }
    }

    if ($DryRun) {
        Write-Log 'COPY' "$Source -> $Destination"
    } else {
        Copy-Item -LiteralPath $Source -Destination $Destination -Force
    }
}

function Sync-DirectoryItem {
    param(
        [string]$Source,
        [string]$Destination
    )
    if (-not (Test-Path -LiteralPath $Source)) {
        throw "Source directory missing: $Source"
    }
    $parentDir = Split-Path -Parent $Destination
    Ensure-Directory $parentDir
    Backup-PathIfNeeded $Destination

    if ($Mode -eq 'Link') {
        if ($DryRun) {
            Write-Log 'JUNCTION' "$Destination -> $Source"
        } else {
            if (Test-Path -LiteralPath $Destination) {
                Remove-Item -LiteralPath $Destination -Recurse -Force
            }
            $out = cmd /c mklink /J "`"$Destination`"" "`"$Source`"" 2>&1
            if ($LASTEXITCODE -ne 0) {
                throw "mklink /J failed for $Destination : $out"
            }
        }
    } else {
        if ($DryRun) {
            Write-Log 'COPY-DIR' "$Source -> $Destination"
        } else {
            if (Test-Path -LiteralPath $Destination) {
                Remove-Item -LiteralPath $Destination -Recurse -Force
            }
            Copy-Item -LiteralPath $Source -Destination $Destination -Recurse -Force
        }
    }
}

Write-Output "=== Vela Sync Plan ==="
Write-Output "RepoRoot : $RepoRoot"
Write-Output "Target   : $TargetRoot"
Write-Output "Mode     : $Mode"
Write-Output "Profile  : $Profile"
Write-Output "DryRun   : $DryRun"
Write-Output ""

Ensure-Directory $PortableConfig

# 1. Fonts
foreach ($font in (Get-ChildItem (Join-Path $RepoRoot 'packages\ui-bili-uosc\fonts') -File)) {
    Sync-FileItem -Source $font.FullName -Destination (Join-Path $PortableConfig "fonts\$($font.Name)") -AllowHardLink
}

# 2. uosc (sync main.lua + subdirs explicitly so runtime scripts/uosc/bin/ziggy-* stays untouched)
$uoscSrc = Join-Path $RepoRoot 'packages\ui-bili-uosc\scripts\uosc'
$uoscDst = Join-Path $PortableConfig 'scripts\uosc'
Ensure-Directory $uoscDst
Sync-FileItem -Source (Join-Path $uoscSrc 'main.lua') -Destination (Join-Path $uoscDst 'main.lua') -AllowHardLink
foreach ($sub in @('char-conv', 'elements', 'intl', 'lib')) {
    Sync-DirectoryItem -Source (Join-Path $uoscSrc $sub) -Destination (Join-Path $uoscDst $sub)
}
Sync-FileItem `
    -Source (Join-Path $RepoRoot 'packages\ui-bili-uosc\script-opts\uosc.conf') `
    -Destination (Join-Path $PortableConfig 'script-opts\uosc.conf') `
    -AllowHardLink

# 3. uosc_danmaku
Sync-DirectoryItem `
    -Source (Join-Path $RepoRoot 'packages\danmaku-engine\scripts\uosc_danmaku') `
    -Destination (Join-Path $PortableConfig 'scripts\uosc_danmaku')
Sync-FileItem `
    -Source (Join-Path $RepoRoot 'packages\danmaku-engine\script-opts\uosc_danmaku.conf') `
    -Destination (Join-Path $PortableConfig 'script-opts\uosc_danmaku.conf') `
    -AllowHardLink

# 4. aji-bridge (sync AnimeJaNai menu + RIFE video-sync bridge for AnimeJaNai profiles)
if ($Profile -ne 'portable-glsl') {
    foreach ($ajiScript in @('animejanai_uosc_menu.lua', 'animejanai_rife_sync.lua')) {
        Sync-FileItem `
            -Source (Join-Path $RepoRoot "packages\aji-bridge\scripts\$ajiScript") `
            -Destination (Join-Path $PortableConfig "scripts\$ajiScript") `
            -AllowHardLink
    }
} else {
    Write-Log 'SKIP' 'aji-bridge scripts skipped for portable-glsl profile'
}

# 5. mpv-bootstrap scripts
foreach ($scriptFile in @('thumbfast.lua', 'vela_bootstrap.lua', 'danmu_api_autostart.lua')) {
    Sync-FileItem `
        -Source (Join-Path $RepoRoot "packages\mpv-bootstrap\scripts\$scriptFile") `
        -Destination (Join-Path $PortableConfig "scripts\$scriptFile") `
        -AllowHardLink
}

# 6. thumbfast.conf (auto-inject Target\mpv.exe in deployed runtime copy when mpv.exe exists alongside mpvnet.exe)
$thumbSrc = Join-Path $RepoRoot 'packages\mpv-bootstrap\script-opts\thumbfast.conf'
$thumbDst = Join-Path $PortableConfig 'script-opts\thumbfast.conf'
$runtimeMpvExe = Join-Path $TargetRoot 'mpv.exe'
$thumbContent = [System.IO.File]::ReadAllText($thumbSrc, $Utf8NoBom)
if ((Test-Path -LiteralPath $runtimeMpvExe) -and ($thumbContent -match '(?m)^mpv_path=\s*$')) {
    $thumbDir = Split-Path -Parent $thumbDst
    Ensure-Directory $thumbDir
    Backup-PathIfNeeded $thumbDst
    $patchedThumb = [System.Text.RegularExpressions.Regex]::Replace(
        $thumbContent,
        '(?m)^mpv_path=\s*$',
        ("mpv_path=" + $runtimeMpvExe)
    )
    if ($DryRun) {
        Write-Log 'WRITE' "$thumbDst (with auto-resolved mpv_path=$runtimeMpvExe)"
    } else {
        [System.IO.File]::WriteAllText($thumbDst, $patchedThumb, $Utf8NoBom)
    }
} else {
    Sync-FileItem -Source $thumbSrc -Destination $thumbDst -AllowHardLink
}

# 7. Base configs (mpvnet.conf + mpv.conf + vela.local.conf stub)
Sync-FileItem `
    -Source (Join-Path $RepoRoot 'profiles\base\mpvnet.conf') `
    -Destination (Join-Path $PortableConfig 'mpvnet.conf') `
    -AllowHardLink

$mpvConfSrc = if ($Profile -eq 'portable-glsl') {
    Join-Path $RepoRoot 'profiles\portable-glsl\mpv.conf'
} else {
    Join-Path $RepoRoot 'profiles\base\mpv.conf'
}
Sync-FileItem -Source $mpvConfSrc -Destination (Join-Path $PortableConfig 'mpv.conf') -AllowHardLink

$localConfDst = Join-Path $PortableConfig 'vela.local.conf'
if (-not (Test-Path -LiteralPath $localConfDst)) {
    if ($DryRun) {
        Write-Log 'STUB' "Create empty machine-local override stub: $localConfDst"
    } else {
        $stubText = "# Machine-local mpv overrides (kept out of Git). See profiles/base/vela.local.conf.example.`n"
        [System.IO.File]::WriteAllText($localConfDst, $stubText, $Utf8NoBom)
    }
} else {
    Write-Log 'KEEP' "Existing machine-local override preserved: $localConfDst"
}

# 8. input.conf (preserve #@ANIMEJANAI-MANAGED-BEGIN ... #@ANIMEJANAI-MANAGED-END block if present)
$inputUserSrc = Join-Path $RepoRoot 'profiles\base\input.user.conf'
$inputDst = Join-Path $PortableConfig 'input.conf'
$userBlock = [System.IO.File]::ReadAllText($inputUserSrc, $Utf8NoBom).TrimEnd("`r", "`n")
$marker = '#@ANIMEJANAI-MANAGED-END'

if (Test-Path -LiteralPath $inputDst) {
    $existingLines = [System.IO.File]::ReadAllLines($inputDst, $Utf8NoBom)
    $markerIdx = -1
    for ($i = 0; $i -lt $existingLines.Length; $i++) {
        if ($existingLines[$i].StartsWith($marker)) {
            $markerIdx = $i
            break
        }
    }
    if ($markerIdx -ge 0) {
        Backup-PathIfNeeded $inputDst
        $managedPart = ($existingLines[0..$markerIdx] -join "`n")
        $mergedInput = $managedPart + "`n`n" + $userBlock + "`n"
        if ($DryRun) {
            Write-Log 'MERGE' "$inputDst (preserved managed lines 1..$($markerIdx + 1), updated Vela user section)"
        } else {
            [System.IO.File]::WriteAllText($inputDst, $mergedInput, $Utf8NoBom)
        }
    } else {
        Sync-FileItem -Source $inputUserSrc -Destination $inputDst
    }
} else {
    Sync-FileItem -Source $inputUserSrc -Destination $inputDst
}

# 9. Optional animejanai.conf sync (opt-in only)
if ($Profile -ne 'portable-glsl') {
    $ajiSrc = Join-Path $RepoRoot "profiles\$Profile\animejanai.conf"
    $ajiDst = Join-Path $TargetRoot 'animejanai\animejanai.conf'
    if ($SyncAnimeJaNaiConf) {
        Sync-FileItem -Source $ajiSrc -Destination $ajiDst -AllowHardLink
    } else {
        Write-Log 'SKIP' "animejanai/animejanai.conf (pass -SyncAnimeJaNaiConf to deploy $Profile profile)"
    }
}

Write-Output ""
Write-Output "=== Untouched Runtime Assets ==="
Write-Output "Preserved: portable_config/cookies.txt, vela.local.conf, uosc/bin/*, mpv-animejanai.conf, AnimeJaNai managed scripts, user-danmaku/, watch_later/, danmu_api/, mpv-handler/"
if (Test-Path -LiteralPath (Join-Path $TargetRoot 'danmu_api')) {
    Write-Output "Note: detected danmu_api/ in target. Review sidecars/danmu-api/README.md to adopt portable Node launchers when ready."
}
if ($script:BackupCreated) {
    Write-Output "Backup saved at: $BackupRoot"
}
