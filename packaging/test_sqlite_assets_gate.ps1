#Requires -Version 7.0
# Run after flutter build windows --release. Never modify the actual runner.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'package_windows.ps1') -SkipBuild
$fixture = [IO.Directory]::CreateTempSubdirectory('vela-sqlite-').FullName
try {
    New-Item -ItemType Directory -Path "$fixture/data" | Out-Null
    New-Item -ItemType File -Path "$fixture/vela_desktop.exe", "$fixture/libmpv-2.dll" | Out-Null
    foreach ($case in 'missing', 'corrupt') {
        if ($case -eq 'corrupt') { Set-Content "$fixture/sqlite3.dll" 'invalid' }
        try {
            Assert-RunnerPayload -Root $fixture
        } catch {
            if ($_.Exception.Message -notlike '*sqlite3.dll*') { throw }
            Write-Output "Rejected $case sqlite3.dll"
            continue
        }
        throw "Accepted $case sqlite3.dll"
    }
    Copy-Item -LiteralPath "$runnerDir/sqlite3.dll" -Destination $fixture -Force
    $assets = New-Item -ItemType Directory -Path "$fixture/data/flutter_assets"
    Set-Content "$assets/NativeAssetsManifest.json" '{}'
    try {
        Assert-RunnerPayload -Root $fixture
        throw 'Accepted missing SQLite mapping'
    } catch {
        if ($_.Exception.Message -ne 'Invalid SQLite mapping in NativeAssetsManifest.json') { throw }
        Write-Output 'Rejected missing SQLite mapping'
    }
    Copy-Item -LiteralPath "$runnerDir/data/flutter_assets/NativeAssetsManifest.json" -Destination $assets -Force
    $aot = "$fixture/data/app.so"
    $exe = "$fixture/vela_desktop.exe"
    # Emby/Jellyfin API paths are not local profile directories.
    [IO.File]::WriteAllBytes($aot, [Text.Encoding]::UTF8.GetBytes('package:vela/main.dart /Users/ /Users/AuthenticateByName'))
    foreach ($binary in $aot, $exe) {
        $clean = [IO.File]::ReadAllBytes($binary)
        foreach ($encoding in [Text.Encoding]::UTF8, [Text.Encoding]::Unicode) {
            $profilePath = 'file:///' + [char]67 + ':/Users/TestUser/build/app.dart'
            [IO.File]::WriteAllBytes($binary, [byte[]](@(1,0,2) + $encoding.GetBytes($profilePath)))
            try {
                Assert-RunnerPayload -Root $fixture
                throw 'Accepted a binary containing a user profile path'
            } catch {
                if ($_.Exception.Message -notlike 'User profile path detected in *' -or
                    $_.Exception.Message.Contains('TestUser')) { throw }
                Write-Output "Rejected profile path in $(Split-Path $binary -Leaf) ($($encoding.WebName))"
            }
            [IO.File]::WriteAllBytes($binary, $clean)
        }
    }
    $metadata = "$fixture/native_assets.json"
    @{ path = ([char]67 + ':/build/native_assets/windows/sqlite3.dll') } |
        ConvertTo-Json | Set-Content -LiteralPath $metadata
    if ((Get-DriveLetterHits -Paths @($metadata)).Count -ne 1) {
        throw 'Expected a drive-letter path in the build metadata fixture'
    }
    Invoke-PayloadHygiene -Root $fixture
    if (Test-Path -LiteralPath $metadata) { throw 'Build metadata survived hygiene' }
    Assert-RunnerPayload -Root $fixture
    Write-Output 'PASS: verified Release SQLite asset after hygiene.'
} finally {
    $resolved = (Resolve-Path -LiteralPath $fixture).Path
    if ($resolved -eq $fixture -and (Split-Path $resolved -Leaf) -like 'vela-sqlite-*') {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}
