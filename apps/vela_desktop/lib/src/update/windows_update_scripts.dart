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
param([string]$Plan, [switch]$Validate, [switch]$Installer, [switch]$Launch, [string]$Approval)
$ErrorActionPreference = 'Stop'
# Check each helper process before reading the plan or starting another host.
try {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    try {
        $principal = [Security.Principal.WindowsPrincipal]::new($identity)
        if ($principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
            [Console]::Error.WriteLine('playerElevated')
            exit 1
        }
    } finally { $identity.Dispose() }
} catch {
    [Console]::Error.WriteLine('tokenUnknown')
    exit 1
}
$work = [IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($Plan))
$log = [IO.Path]::Combine([IO.Path]::GetDirectoryName($work), 'handoff.log')
$application = 'vela_desktop.exe'
$mutex = $null
$locked = $false
$oldMoved = $false
$newMoved = $false
$createdLegacySnapshot = $false
$legacySnapshotPath = $null
$mayRestart = $false
$ownsIncoming = $false
$package = $null
$failureCode = 'handoff'

if ($Approval -and (!$Installer -or $Approval -notmatch '^[0-9a-f]{64}$')) { exit 1 }

if ($Launch) {
    # The inbox PowerShell host can exit before executing -File when launched
    # with DETACHED_PROCESS. Give the helper its own hidden process instead.
    $launcher = Get-Process -Id $PID
    try {
        $arguments = '-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" -Plan "{1}"' -f $PSCommandPath, $Plan
        if ($Installer) { $arguments += ' -Installer' }
        if ($Approval) { $arguments += ' -Approval ' + $Approval }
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

function Assert-InstallTarget {
    if ($target -cne $planData.target -or $target -notmatch '^[a-zA-Z]:\\' -or
        $target.Substring(2) -match '[<>:"|?*\x00-\x1f]' -or
        $target -match '[. ](\\|$)' -or $target.Length -gt 800) { throw 'unsafeTarget' }
    if (![IO.Directory]::Exists($target)) { throw 'targetMissing' }
    foreach ($special in @('Windows','System','ProgramFiles','ProgramFilesX86',
        'UserProfile','MyDocuments','DesktopDirectory','ApplicationData','LocalApplicationData')) {
        if ($target -ieq [Environment]::GetFolderPath($special)) { throw 'unsafeTarget' }
    }
    if ($target -ieq [IO.Path]::Combine($env:LOCALAPPDATA, 'Programs')) { throw 'unsafeTarget' }
    try {
        Assert-Unlinked $target
        foreach ($name in @($application, 'uninstall.exe')) {
            $path = [IO.Path]::Combine($target, $name)
            if (![IO.File]::Exists($path)) { throw 'targetChanged' }
            Assert-Unlinked $path
        }
    } catch {
        if ($_.Exception.Message -eq 'targetChanged') { throw 'targetChanged' }
        throw 'unsafeTarget'
    }
}

function Test-ManagedAccess {
    $result = 'writable'
    $scanIncomplete = $false
    $folders = [Collections.Generic.Stack[string]]::new()
    $folders.Push($target)
    while ($folders.Count) {
        $folder = $folders.Pop()
        try {
            Assert-Unlinked $folder
            $entries = [IO.DirectoryInfo]::new($folder).GetFileSystemInfos()
        } catch {
            $code = $_.Exception.GetBaseException().HResult -band 0xffff
            if ($code -eq 5) { $scanIncomplete = $true; continue }
            if ($code -in 32,33) { return 'fileInUse' }
            return 'unsafeTarget'
        }
        foreach ($entry in $entries) {
            $path = $entry.FullName
            if ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) { return 'unsafeTarget' }
            if ($entry.Attributes -band [IO.FileAttributes]::Directory) {
                if ($path -in $planData.protected -or
                    ($folder -eq $target -and $entry.Name -in 'user_data','userdata','user-data')) { continue }
                $folders.Push($path)
                continue
            }
            if ($folder -eq $target -and $entry.Name -match '^\.vela-update-probe-\d+-.+\.tmp$') { continue }
            try {
                # Match NSIS CheckManagedAccess: OPEN_EXISTING, GENERIC_WRITE, FILE_SHARE_READ.
                $handle = [IO.File]::Open($path, [IO.FileMode]::Open, [IO.FileAccess]::Write,
                    [IO.FileShare]::Read)
                $handle.Dispose()
            } catch {
                $code = $_.Exception.GetBaseException().HResult -band 0xffff
                if ($code -in 2,3) { continue }
                if ($code -eq 5) {
                    # A denied write may mask a writer. Recheck sharing without write access.
                    try {
                        # GENERIC_READ and GENERIC_WRITE both include SYNCHRONIZE.
                        # Request only FILE_READ_DATA, still excluding other writers.
                        if (!('Vela.UpdateReadProbe' -as [type])) {
                            Add-Type -Namespace Vela -Name UpdateReadProbe -UsingNamespace Microsoft.Win32.SafeHandles -MemberDefinition @'
[StructLayout(LayoutKind.Sequential)]
private struct Name {
    public ushort Length, MaximumLength;
    public IntPtr Buffer;
}
[StructLayout(LayoutKind.Sequential)]
private struct Attributes {
    public int Size;
    public IntPtr Root, ObjectName;
    public int Flags;
    public IntPtr Security, Quality;
}
[StructLayout(LayoutKind.Sequential)]
private struct IoStatus { public IntPtr Status, Information; }
[DllImport("ntdll.dll")]
private static extern int NtOpenFile(out SafeFileHandle file,
    uint access, ref Attributes attributes, out IoStatus io, uint share, uint options);
[DllImport("ntdll.dll")]
private static extern uint RtlNtStatusToDosError(int status);
public static uint Check(string path) {
    // Assert-InstallTarget restricts the scan to local drive paths.
    string name = @"\??\" + path;
    ushort size = checked((ushort)(name.Length * 2));
    var text = new Name { Length = size, MaximumLength = size };
    var attr = new Attributes { Size = Marshal.SizeOf(typeof(Attributes)), Flags = 64 };
    try {
        text.Buffer = Marshal.StringToHGlobalUni(name);
        attr.ObjectName = Marshal.AllocHGlobal(Marshal.SizeOf(typeof(Name)));
        Marshal.StructureToPtr(text, attr.ObjectName, false);
        SafeFileHandle file;
        IoStatus io;
        const uint ReadData = 1, ShareRead = 1, NonDirectory = 0x40, OpenReparsePoint = 0x200000;
        int status = NtOpenFile(out file, ReadData, ref attr, out io, ShareRead, NonDirectory | OpenReparsePoint);
        using (file) { return RtlNtStatusToDosError(status); }
    } finally {
        Marshal.FreeHGlobal(attr.ObjectName);
        Marshal.FreeHGlobal(text.Buffer);
    }
}
'@
                        }
                        $readCode = [Vela.UpdateReadProbe]::Check($path)
                    } catch {
                        $scanIncomplete = $true
                        continue
                    }
                    if ($readCode -in 32,33) { return 'fileInUse' }
                    if ($readCode -notin 0,2,3) { $scanIncomplete = $true }
                    $result = 'permissionDenied'
                    continue
                }
                if ($code -eq 19) { return 'readOnlyVolume' }
                if ($code -in 32,33) {
                    # An image mapping can prevent writes. Keep the same share
                    # restriction on a read probe to rule out a competing writer.
                    $owner = Get-Process -Id $planData.ownerPid -ErrorAction SilentlyContinue
                    if ($owner) {
                        try {
                            if ($owner.Modules.FileName -contains $path) {
                                $reader = [IO.File]::Open($path, [IO.FileMode]::Open,
                                    [IO.FileAccess]::Read, [IO.FileShare]::Read)
                                $reader.Dispose()
                                continue
                            }
                        } catch {
                            return 'fileInUse'
                        } finally { $owner.Dispose() }
                    }
                    return 'fileInUse'
                }
                return 'probeFailed'
            }
        }
    }
    if ($scanIncomplete) {
        # FILE_LIST_DIRECTORY can be denied while direct file access still works.
        # A successful subset cannot authorize shutdown, even with UAC approval.
        foreach ($name in @($application, 'uninstall.exe', 'vela_runtime.json', 'flutter_windows.dll',
                'data\app.so', 'data\icudtl.dat', 'data\flutter_assets\NativeAssetsManifest.json',
                'data\flutter_assets\AssetManifest.bin', 'data\flutter_assets\FontManifest.json')) {
            $path = $target
            try {
                foreach ($part in $name.Split('\')) {
                    $path = [IO.Path]::Combine($path, $part)
                    if ([IO.File]::GetAttributes($path) -band [IO.FileAttributes]::ReparsePoint) {
                        return 'unsafeTarget'
                    }
                }
                $reader = [IO.File]::Open($path, 'Open', 'Read', 'Read')
                $reader.Dispose()
            } catch {
                if (($_.Exception.GetBaseException().HResult -band 0xffff) -in 32,33) { return 'fileInUse' }
            }
        }
        return 'scanIncomplete'
    }
    return $result
}

function Test-InstallWrite {
    for ($i = 0; $i -lt 3; ++$i) {
        $name = '.vela-update-probe-{0}-{1}.tmp' -f $planData.ownerPid, [Guid]::NewGuid().ToString('N')
        $path = [IO.Path]::Combine($target, $name)
        $stream = $null
        try {
            $stream = [IO.FileStream]::new($path, [IO.FileMode]::CreateNew,
                [IO.FileAccess]::Write, [IO.FileShare]::None, 4096, [IO.FileOptions]::DeleteOnClose)
            $stream.WriteByte(1)
            $stream.Flush($true)
        } catch {
            $errorCode = $_.Exception.GetBaseException().HResult -band 0xffff
            if (!$stream -and $errorCode -in 80,183) { continue }
            switch ($errorCode) {
                5 { return 'permissionDenied' }
                19 { return 'readOnlyVolume' }
                { $_ -in 2,3 } { return 'targetMissing' }
                { $_ -in 39,112 } { return 'diskFull' }
                { $_ -in 32,33 } { return 'probeConflict' }
                default { return 'probeFailed' }
            }
        } finally {
            if ($stream) {
                try { $stream.Dispose() } catch { throw 'probeCleanupFailed' }
                # Exists alone also reports false on access errors.
                try {
                    [void][IO.File]::GetAttributes($path)
                    throw 'probeCleanupFailed'
                } catch {
                    if ($_.Exception.GetBaseException() -isnot [IO.FileNotFoundException]) {
                        throw 'probeCleanupFailed'
                    }
                }
            }
        }
        return 'writable'
    }
    return 'probeConflict'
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
    $bytes = [IO.File]::ReadAllBytes($Plan)
    if ($Approval) {
        $sha = [Security.Cryptography.SHA256]::Create()
        try {
            if ([BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-', '') -ine $Approval) {
                throw 'targetChanged'
            }
        } finally { $sha.Dispose() }
    }
    $planData = [Text.Encoding]::UTF8.GetString($bytes) | ConvertFrom-Json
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
    if ($Installer) { Assert-InstallTarget } else { Assert-Unlinked $target }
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
    if ($Installer) {
        Assert-InstallTarget
        $v2 = [Diagnostics.FileVersionInfo]::GetVersionInfo($payload).Comments -ceq 'VELAUPDATE2'
        if ($Approval -and (!$v2 -or $payload -ine [IO.Path]::Combine($work, 'update.exe'))) {
            throw 'uacUnavailable'
        }
        if ($Validate) {
            $probe = Test-InstallWrite
            if ($probe -in 'writable','permissionDenied') {
                $managed = Test-ManagedAccess
                if ($managed -ne 'writable') { $probe = $managed }
            }
            if ($probe -ne 'writable' -and !($Approval -and $probe -eq 'permissionDenied')) {
                throw $probe
            }
        }
    }
    if ($Validate) { exit 0 }

    if ($installer) {
        if (Test-UpdateProcesses) { throw 'ownerTimeout' }
        if ($v2) {
            $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
            if ($sid -notmatch '^S-1-[0-9-]+$') { throw 'targetChanged' }
            $options = "/VELAUPDATE2 /SID=$sid /D=$target"
        }
        if ($Approval) {
            $info = [Diagnostics.ProcessStartInfo]::new()
            $info.FileName = $payload
            $info.WorkingDirectory = $work
            $info.UseShellExecute = $true
            $info.Verb = 'runas'
            $info.Arguments = $options
            try {
                $setup = [Diagnostics.Process]::Start($info)
                if (!$setup) { throw 'uacUnavailable' }
            } catch {
                if ($_.Exception.GetBaseException().NativeErrorCode -eq 1223) { throw 'uacCancelled' }
                throw 'uacUnavailable'
            }
        } elseif ($v2) {
            $setup = Start-UpdateProgram $payload $work "/S $options"
        } else {
            $env:VELA_UPDATE_TARGET = $target
            $setup = Start-UpdateProgram $payload $work '/S'
        }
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
        try {
            $velaDataRoot = if ($planData.data -and ([string]$planData.data).Trim()) {
                ([string]$planData.data).Trim()
            } elseif ($env:LOCALAPPDATA -and $env:LOCALAPPDATA.Trim()) {
                $base = $env:LOCALAPPDATA.Trim().TrimEnd('\', '/')
                if ($base.Length -eq 2 -and $base.EndsWith(':')) { $base += '\' }
                [IO.Path]::Combine($base, 'Vela')
            } elseif ($env:USERPROFILE -and $env:USERPROFILE.Trim()) {
                $base = $env:USERPROFILE.Trim().TrimEnd('\', '/')
                if ($base.Length -eq 2 -and $base.EndsWith(':')) { $base += '\' }
                [IO.Path]::Combine($base, 'AppData', 'Local', 'Vela')
            } else { $null }
            $oldRuntime = [IO.Path]::Combine($target, 'vela_runtime.json')
            if ($velaDataRoot -and [IO.File]::Exists($oldRuntime)) {
                $userServices = [IO.Path]::Combine($velaDataRoot, 'danmaku_services.json')
                $snapshot = [IO.Path]::Combine($velaDataRoot, 'danmaku_services_legacy_runtime.json')
                $oldAttrs = [IO.File]::GetAttributes($oldRuntime)
                if (($oldAttrs -band ([IO.FileAttributes]::Directory -bor [IO.FileAttributes]::ReparsePoint)) -eq 0 -and
                    !(Test-Path -LiteralPath $userServices) -and !(Test-Path -LiteralPath $snapshot)) {
                    [void][IO.Directory]::CreateDirectory($velaDataRoot)
                    Assert-Unlinked $velaDataRoot
                    [IO.File]::Copy($oldRuntime, $snapshot, $false)
                    $legacySnapshotPath = $snapshot
                    $createdLegacySnapshot = $true
                }
            }
        } catch {
            Write-UpdateLog 'Legacy danmaku service snapshot skipped'
        }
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
        { $_ -in 'permissionDenied','fileInUse','scanIncomplete','readOnlyVolume','targetMissing','targetChanged',
            'unsafeTarget','diskFull','probeConflict','probeCleanupFailed','probeFailed',
            'uacCancelled','uacUnavailable' } { $failureCode = $_ }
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
    # Consent was declined before setup started. Only resume the original,
    # still-identical player after persisting the cancellation result.
    if ($Approval -and !$Validate -and $failureCode -eq 'uacCancelled') {
        try {
            Assert-InstallTarget
            if (Test-UpdateProcesses) { throw 'ownerTimeout' }
            $previous = [IO.Path]::Combine($target, $application)
            $original = [IO.File]::Open($previous, 'Open', 'Read', 'Read')
            try {
                $sha = [Security.Cryptography.SHA256]::Create()
                try {
                    $digest = [BitConverter]::ToString($sha.ComputeHash($original)).Replace('-', '')
                } finally { $sha.Dispose() }
                if ($digest -ine $planData.previousSha256) { throw 'targetChanged' }
                $resumed = Start-UpdateProgram $previous $target
                $resumed.Dispose()
            } finally { $original.Dispose() }
        } catch { Write-UpdateLog 'Cancelled update: previous player not resumed' }
    }
    if ($mayRestart -and $failureCode -ne 'ownerTimeout') {
        try {
            if ($newMoved) {
                [IO.Directory]::Move($target, $incomingRoot)
                $ownsIncoming = $true
            }
            if ($oldMoved) { [IO.Directory]::Move($backup, $target) }
            if ($createdLegacySnapshot -and $legacySnapshotPath) {
                try {
                    if ([IO.File]::Exists($legacySnapshotPath)) {
                        [IO.File]::Delete($legacySnapshotPath)
                    }
                } catch { Write-UpdateLog 'Legacy snapshot cleanup pending' }
            }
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
