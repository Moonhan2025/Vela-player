// Generated into a private update workspace. Paths are passed as data, and
// PowerShell never evaluates archive entries or values from the handoff plan.
const extractUpdateZipScript = r'''
param([string]$Archive, [string]$Destination)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression.FileSystem
$zip = [IO.Compression.ZipFile]::OpenRead($Archive)
try {
    $names = [Collections.Generic.Dictionary[string, bool]]::new([StringComparer]::OrdinalIgnoreCase)
    $entries = foreach ($entry in $zip.Entries) {
        $name = $entry.FullName.Replace('\', '/')
        $directory = $name.EndsWith('/')
        if ($directory) { $name = $name.Substring(0, $name.Length - 1) }
        foreach ($part in $name.Split('/')) {
            if (!$part -or $part -match '[<>:"|?*\x00-\x1f]' -or
                $part.EndsWith('.') -or $part.EndsWith(' ') -or
                $part -match '^(CON|PRN|AUX|NUL|COM[0-9¹²³]|LPT[0-9¹²³]|CONIN\$|CONOUT\$)(\.|$)') {
                throw "Unsafe ZIP entry: $name"
            }
        }
        if ((($entry.ExternalAttributes -shr 16) -band 0xf000) -eq 0xa000 -or
            ($entry.ExternalAttributes -band [int][IO.FileAttributes]::ReparsePoint) -or
            $names.ContainsKey($name)) {
            throw "Duplicate or linked ZIP entry: $name"
        }
        $names.Add($name, $directory)
        [pscustomobject]@{ Entry = $entry; Name = $name; Directory = $directory }
    }
    foreach ($item in $entries) {
        $parent = $item.Name
        while (($separator = $parent.LastIndexOf('/')) -ge 0) {
            $parent = $parent.Substring(0, $separator)
            if ($names.ContainsKey($parent) -and !$names[$parent]) {
                throw 'ZIP entry is nested under a file'
            }
        }
    }
    foreach ($item in $entries) {
        $path = [IO.Path]::Combine($Destination, $item.Name)
        if ($item.Directory) {
            [void][IO.Directory]::CreateDirectory($path)
        } else {
            [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path))
            [IO.Compression.ZipFileExtensions]::ExtractToFile($item.Entry, $path, $false)
        }
    }
} finally {
    $zip.Dispose()
}
''';

const windowsUpdateHandoffScript = r'''
param([string]$Plan, [switch]$Validate, [switch]$Installer, [switch]$Launch)
$ErrorActionPreference = 'Stop'
$work = [IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($Plan))
$log = [IO.Path]::Combine([IO.Path]::GetDirectoryName($work), 'handoff.log')
$application = 'vela_desktop.exe'
$mutex = $null
$locked = $false
$oldMoved = $false
$newMoved = $false
$mayRestart = $false
$ownsIncoming = $false
$package = $null
$failureCode = 'handoff'

if ($Launch) {
    # The inbox PowerShell host can exit before executing -File when launched
    # with DETACHED_PROCESS. Give the helper its own hidden process instead.
    $launcher = Get-Process -Id $PID
    try {
        $arguments = '-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" -Plan "{1}"' -f $PSCommandPath, $Plan
        if ($Installer) { $arguments += ' -Installer' }
        # The launcher already starts outside the application directory.
        $helper = Start-Process -FilePath $launcher.Path -ArgumentList $arguments -WindowStyle Hidden -PassThru
        $helper.Dispose()
    } finally { $launcher.Dispose() }
    exit 0
}

function Write-UpdateLog([string]$Message) {
    try {
        [IO.File]::AppendAllText($log, "$([DateTimeOffset]::Now.ToString('o')) $Message" + [Environment]::NewLine)
    } catch {
        [Console]::Error.WriteLine('Cannot write the update log')
    }
}

function Write-InstallerResult([string]$Code) {
    $result = [IO.Path]::Combine($work, 'installer.result')
    [IO.File]::WriteAllText("$result.tmp", $Code)
    [IO.File]::Move("$result.tmp", $result)
}

function Test-Within([string]$Root, [string]$Child) {
    $rootPrefix = $Root.TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar
    return $Child.Equals($Root, [StringComparison]::OrdinalIgnoreCase) -or
        $Child.StartsWith($rootPrefix, [StringComparison]::OrdinalIgnoreCase)
}

function Assert-Unlinked([string]$Path, [switch]$Tree) {
    for ($item = Get-Item -LiteralPath $Path -Force; $null -ne $item; $item = $item.Parent) {
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw 'Reparse point in update path'
        }
    }
    if ($Tree) {
        $link = Get-ChildItem -LiteralPath $Path -Force -Recurse |
            Where-Object { $_.Attributes -band [IO.FileAttributes]::ReparsePoint } |
            Select-Object -First 1
        if ($link) { throw 'Reparse point in update tree' }
    }
}

function Assert-Application([string]$Root) {
    foreach ($file in @($application, 'vela_runtime.json')) {
        if (![IO.File]::Exists([IO.Path]::Combine($Root, $file))) {
            throw 'Missing required application file'
        }
    }
}

function Assert-PortableTarget {
    Assert-Application $target
    Assert-Unlinked $target -Tree
    # Accept the shipped layout before swapping an entire directory.
    $allowed = @($application, 'vela_runtime.json', 'data', 'danmu_api', 'tools',
        'portable_config', 'LICENSES', 'LICENSE', 'THIRD_PARTY_LICENSES.md',
        'UPSTREAM.md', 'native_assets.json', 'flutter_windows.dll', 'file_selector_windows_plugin.dll',
        'libmpv-2.dll', 'sqlite3.dll', 'libEGL.dll', 'libGLESv2.dll', 'd3dcompiler_47.dll',
        'vulkan-1.dll', 'vk_swiftshader.dll', 'vk_swiftshader_icd.json',
        'msvcp140.dll', 'msvcp140_1.dll', 'msvcp140_2.dll',
        'vcruntime140.dll', 'vcruntime140_1.dll')
    $unknown = Get-ChildItem -LiteralPath $target -Force |
        Where-Object { $_.Name -notin $allowed } | Select-Object -First 1
    if ($unknown) { throw 'Unexpected entry in portable application directory' }
}

function Test-UpdateProcesses {
    if (Get-Process -Id $planData.ownerPid -ErrorAction SilentlyContinue) { return $true }
    foreach ($process in @(Get-Process -Name 'vela_desktop', 'node' -ErrorAction SilentlyContinue)) {
        try {
            if ($process.Path -and (Test-Within $target $process.Path)) { return $true }
        } finally { $process.Dispose() }
    }
    return $false
}

function Wait-ForUpdateProcesses {
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $limit = [Math]::Min(15000, [int]$planData.waitMs)
    do {
        if (!(Test-UpdateProcesses) -and $timer.ElapsedMilliseconds -lt $limit) { return }
        $remaining = $limit - $timer.ElapsedMilliseconds
        if ($remaining -gt 0) { Start-Sleep -Milliseconds ([Math]::Min(150, $remaining)) }
    } while ($timer.ElapsedMilliseconds -lt $limit)
    throw 'ownerTimeout'
}

function Start-UpdateProgram([string]$Path, [string]$WorkingDirectory, [string]$Arguments = '') {
    $info = [Diagnostics.ProcessStartInfo]::new($Path)
    $info.UseShellExecute = $false
    $info.WorkingDirectory = $WorkingDirectory
    if ($Arguments) { $info.Arguments = $Arguments }
    return [Diagnostics.Process]::Start($info)
}

try {
    $planData = Get-Content -LiteralPath $Plan -Raw -Encoding UTF8 | ConvertFrom-Json
    $target = [IO.Path]::GetFullPath($planData.target)
    $parent = [IO.Directory]::GetParent($target)
    if (!$parent -or !(Test-Within $planData.data $work) -or
        $work -ine $planData.work -or
        ($planData.mode -notin @('installer', 'portable')) -or
        $Installer.IsPresent -ne ($planData.mode -eq 'installer') -or
        [int]$planData.ownerPid -le 0 -or [int]$planData.waitMs -le 0) {
        throw 'Invalid update workspace'
    }
    foreach ($path in $planData.protected) {
        if ((Test-Within $path $target) -or (Test-Within $target $path)) {
            throw 'protected'
        }
    }
    Assert-Unlinked $work
    Assert-Unlinked $target
    $payload = [IO.Path]::GetFullPath($planData.payload)
    if (!(Test-Within $work $payload) -or ![IO.File]::Exists($payload)) {
        throw 'Invalid update payload'
    }
    Assert-Unlinked $payload
    if (!$installer) { Assert-PortableTarget }

    if (!$Validate) {
        $sha = [Security.Cryptography.SHA256]::Create()
        try {
            $keyBytes = [Text.Encoding]::UTF8.GetBytes($target.ToUpperInvariant())
            $mutexKey = [BitConverter]::ToString($sha.ComputeHash($keyBytes)).Replace('-', '')
        } finally { $sha.Dispose() }
        $mutex = [Threading.Mutex]::new($false, "Local\VelaUpdate-$mutexKey")
        try { $locked = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $locked = $true }
        if (!$locked) { throw 'Another handoff owns the application directory' }
        Write-UpdateLog 'Waiting for Vela and its bundled sidecar'
        Wait-ForUpdateProcesses
        $mayRestart = !$installer
    }

    # Keep a read-only share until extraction/installation finishes so the
    # verified package cannot change between hashing and consumption.
    $package = [IO.File]::Open($payload, 'Open', 'Read', 'Read')
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $hash = [BitConverter]::ToString($sha.ComputeHash($package)).Replace('-', '')
    } finally { $sha.Dispose() }
    if ($hash -ine $planData.sha256) { throw 'checksum' }
    if ($Validate) { exit 0 }

    if ($installer) {
        if (Test-UpdateProcesses) { throw 'ownerTimeout' }
        $env:VELA_UPDATE_TARGET = $target
        $setup = Start-UpdateProgram $payload $work '/S'
        try {
            Write-UpdateLog "Installer started (PID $($setup.Id))"
            $setup.WaitForExit()
            $code = $setup.ExitCode
        } finally { $setup.Dispose() }
        if ($code -ne 0) {
            Write-InstallerResult $code
            Write-UpdateLog "Installer finished (exit code $code)"
            exit $code
        }
        Write-UpdateLog "Installer finished (exit code $code)"
        $launched = $null
        try {
            $launched = Start-UpdateProgram ([IO.Path]::Combine($target, $application)) $target
            if ($launched.WaitForExit(1500) -and $launched.ExitCode -ne 0) {
                throw 'relaunch'
            }
            $started = $launched.Id
        } catch {
            throw 'relaunch'
        } finally {
            if ($launched) { $launched.Dispose() }
        }
        Write-UpdateLog "Installer update installed (PID $started)"
    } else {
        $id = [IO.Path]::GetFileName($work)
        $backup = [IO.Path]::Combine($parent.FullName, ".update_backup_$id")
        $incoming = [IO.Path]::Combine($parent.FullName, ".update_incoming_$id")
        if ((Test-Path -LiteralPath $backup) -or (Test-Path -LiteralPath $incoming)) {
            throw 'Update transaction directories already exist'
        }
        [void][IO.Directory]::CreateDirectory($incoming)
        $ownsIncoming = $true
        $extract = [IO.Path]::Combine($work, 'extract.ps1')
        & $extract -Archive $payload -Destination $incoming
        $entries = @(Get-ChildItem -LiteralPath $incoming -Force)
        $incomingRoot = $incoming
        if ($entries.Count -eq 1 -and $entries[0] -is [IO.DirectoryInfo]) {
            $incomingRoot = $entries[0].FullName
        }
        Assert-Application $incomingRoot
        Assert-Unlinked $incomingRoot -Tree
        Assert-PortableTarget
        if (Test-UpdateProcesses) { throw 'ownerTimeout' }
        [IO.Directory]::Move($target, $backup)
        $oldMoved = $true
        [IO.Directory]::Move($incomingRoot, $target)
        $newMoved = $true
        $ownsIncoming = $incomingRoot -ne $incoming
        $launched = Start-UpdateProgram ([IO.Path]::Combine($target, $application)) $target
        try {
            if ($launched.WaitForExit(1500) -and $launched.ExitCode -ne 0) {
                throw 'New Vela failed during startup'
            }
            $started = $launched.Id
        } finally { $launched.Dispose() }
        Write-UpdateLog "Portable update installed (PID $started)"
    }
} catch {
    switch ($_.Exception.Message) {
        'ownerTimeout' { $failureCode = 'ownerTimeout' }
        'checksum' { $failureCode = 'checksum' }
        'protected' { $failureCode = 'protected' }
        'relaunch' { $failureCode = 'relaunch' }
    }
    if (!$Validate) {
        $reason = switch ($failureCode) {
            'ownerTimeout' { 'Timed out waiting for Vela to exit' }
            'checksum' { 'SHA-256 verification failed' }
            'relaunch' { 'New Vela failed during startup' }
            default { 'Update operation failed' }
        }
        Write-UpdateLog "Handoff failed: $reason"
        if ($installer) {
            try { Write-InstallerResult $failureCode } catch { Write-UpdateLog 'Cannot save installer outcome' }
        }
    }
    if ($mayRestart -and $failureCode -ne 'ownerTimeout') {
        try {
            if ($newMoved) {
                [IO.Directory]::Move($target, $incomingRoot)
                $ownsIncoming = $true
            }
            if ($oldMoved) { [IO.Directory]::Move($backup, $target) }
            $restarted = Start-UpdateProgram ([IO.Path]::Combine($target, $application)) $target
            try { Write-UpdateLog "Previous version restarted (PID $($restarted.Id))" }
            finally { $restarted.Dispose() }
        } catch { Write-UpdateLog 'Rollback/restart failed' }
    }
    [Console]::Error.WriteLine($failureCode)
    exit 1
} finally {
    if ($package) { $package.Dispose() }
    if ($ownsIncoming) {
        try { [IO.Directory]::Delete($incoming, $true) } catch { Write-UpdateLog 'Incoming cleanup pending' }
    }
    if ($locked) { $mutex.ReleaseMutex() }
    if ($mutex) { $mutex.Dispose() }
}
# Cleanup follows the process launch. A cleanup error cannot roll back a
# version that may already have opened its DLLs.
try {
    if ($backup -and (Test-Path -LiteralPath $backup)) {
        [IO.Directory]::Delete($backup, $true)
    }
} catch { Write-UpdateLog 'Backup cleanup pending' }
try {
    if ($work -and (Test-Path -LiteralPath $work)) {
        [IO.Directory]::Delete($work, $true)
    }
} catch { Write-UpdateLog 'Cleanup pending' }
''';
