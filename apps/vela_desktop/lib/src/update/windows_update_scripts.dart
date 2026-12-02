// Generated into a private update workspace. Paths are passed as data, and
// PowerShell never evaluates archive entries or values from the handoff plan.
const extractUpdateZipScript = r'''
param([string]$Archive, [string]$Destination)
$ErrorActionPreference = 'Stop'
$zip = [IO.Compression.ZipFile]::OpenRead($Archive)
try {
    $names = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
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
            !$names.Add($name)) {
            throw "Duplicate or linked ZIP entry: $name"
        }
        [pscustomobject]@{ Entry = $entry; Name = $name; Directory = $directory }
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
param([string]$Plan, [switch]$Validate, [switch]$WaitForSidecar)
$ErrorActionPreference = 'Stop'
$planData = Get-Content -LiteralPath $Plan -Raw -Encoding UTF8 | ConvertFrom-Json
$target = [IO.Path]::GetFullPath($planData.target)
$work = [IO.Path]::GetFullPath($planData.work)
$application = 'vela_desktop.exe'
$parent = [IO.Directory]::GetParent($target)
$mutex = $null
$locked = $false
$oldMoved = $false
$newMoved = $false
$mayRestart = $false
$ownsIncoming = $false

function Write-UpdateLog([string]$Message) {
    [IO.File]::AppendAllText($planData.log, "$([DateTimeOffset]::Now.ToString('o')) $Message" + [Environment]::NewLine)
}

function Test-Within([string]$Root, [string]$Child) {
    $Root = [IO.Path]::TrimEndingDirectorySeparator($Root)
    return $Child.Equals($Root, [StringComparison]::OrdinalIgnoreCase) -or
        $Child.StartsWith($Root + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)
}

function Assert-Unlinked([string]$Path, [switch]$Tree) {
    for ($item = Get-Item -LiteralPath $Path -Force; $null -ne $item; $item = $item.Parent) {
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw "Reparse point in update path: $($item.FullName)"
        }
    }
    if ($Tree) {
        $link = Get-ChildItem -LiteralPath $Path -Force -Recurse |
            Where-Object { $_.Attributes -band [IO.FileAttributes]::ReparsePoint } |
            Select-Object -First 1
        if ($link) { throw "Reparse point in update tree: $($link.FullName)" }
    }
}

function Assert-Application([string]$Root) {
    foreach ($file in @($application, 'vela_runtime.json')) {
        if (![IO.File]::Exists([IO.Path]::Combine($Root, $file))) {
            throw "Missing $file in $Root"
        }
    }
}

function Assert-PortableTarget {
    Assert-Application $target
    Assert-Unlinked $target -Tree
    # Swapping a directory with unknown top-level entries could remove media or
    # a user runtime stored next to Vela. Accept the shipped Windows layout.
    $allowed = @($application, 'vela_runtime.json', 'data', 'danmu_api', 'tools',
        'portable_config', 'LICENSES', 'LICENSE', 'THIRD_PARTY_LICENSES.md',
        'UPSTREAM.md', 'flutter_windows.dll', 'file_selector_windows_plugin.dll',
        'libmpv-2.dll', 'libEGL.dll', 'libGLESv2.dll', 'd3dcompiler_47.dll',
        'vulkan-1.dll', 'vk_swiftshader.dll', 'vk_swiftshader_icd.json',
        'msvcp140.dll', 'msvcp140_1.dll', 'msvcp140_2.dll',
        'vcruntime140.dll', 'vcruntime140_1.dll')
    $unknown = Get-ChildItem -LiteralPath $target -Force |
        Where-Object { $_.Name -notin $allowed } | Select-Object -First 1
    if ($unknown) { throw "Unexpected entry in portable application directory: $($unknown.Name)" }
}

function Get-UpdateProcesses {
    Get-CimInstance -ClassName Win32_Process -OperationTimeoutSec 5 -Filter "Name='node.exe' OR Name='vela_desktop.exe'"
}

function Wait-ForUpdateProcesses([switch]$SidecarOnly) {
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $bundledNode = [IO.Path]::Combine($target, 'danmu_api', 'node.exe')
    do {
        $processes = @(Get-UpdateProcesses)
        $players = @($processes | Where-Object {
            $_.Name -ieq $application -and $_.ExecutablePath -and
            (Test-Within $target $_.ExecutablePath)
        })
        $nodes = @($processes | Where-Object {
            $_.Name -ieq 'node.exe' -and (
                ($_.ExecutablePath -and (Test-Within $target $_.ExecutablePath)) -or
                ($SidecarOnly -and $_.ParentProcessId -eq $planData.ownerPid))
        })
        if ($SidecarOnly) {
            # The owner first asks the existing adapter to stop. Catch late
            # direct children and the bundled fallback only when no peer is using it.
            $peers = @($players | Where-Object { $_.ProcessId -ne $planData.ownerPid })
            if ($nodes.Count -eq 0 -and $peers.Count -eq 0 -and
                $timer.ElapsedMilliseconds -ge 600) { return }
            if ($peers.Count -eq 0 -and $timer.ElapsedMilliseconds -ge 1000) {
                foreach ($node in $nodes) {
                    if ($node.ParentProcessId -ne $planData.ownerPid -and
                        $node.ExecutablePath -ine $bundledNode) { continue }
                    $process = Get-Process -Id $node.ProcessId -ErrorAction SilentlyContinue
                    if ($process -and !$process.HasExited -and
                        [Math]::Abs(($process.StartTime.ToUniversalTime() -
                            $node.CreationDate.ToUniversalTime()).TotalMilliseconds) -lt 1) {
                        Stop-Process -InputObject $process -ErrorAction SilentlyContinue
                    }
                }
            }
        } elseif ($players.Count -eq 0 -and $nodes.Count -eq 0 -and
            !(Get-Process -Id $planData.ownerPid -ErrorAction SilentlyContinue)) {
            return
        }
        Start-Sleep -Milliseconds 200
    } while ($timer.ElapsedMilliseconds -lt $planData.waitMs)
    throw 'Timed out waiting for Vela or its bundled sidecar to exit'
}

function Start-UpdateProgram([string]$Path, [string]$WorkingDirectory, [switch]$CheckStartup) {
    $info = [Diagnostics.ProcessStartInfo]::new($Path)
    $info.UseShellExecute = $false
    $info.WorkingDirectory = $WorkingDirectory
    $launched = [Diagnostics.Process]::Start($info)
    try {
        if ($CheckStartup -and $launched.WaitForExit(1500) -and $launched.ExitCode -ne 0) {
            throw "New Vela exited during startup (code $($launched.ExitCode))"
        }
        return $launched.Id
    } finally { $launched.Dispose() }
}

try {
    if (!$parent -or !(Test-Within $planData.data $work) -or
        !(Test-Within $work $Plan) -or !(Test-Within $planData.data $planData.log)) {
        throw 'Invalid update workspace'
    }
    foreach ($path in $planData.protected) {
        if ((Test-Within $path $target) -or (Test-Within $target $path)) {
            throw "Application directory overlaps protected data: $path"
        }
    }
    Assert-Unlinked $work
    Assert-Unlinked $target
    $portable = $planData.mode -eq 'portable'
    if ($portable) {
        $stage = [IO.Path]::GetFullPath($planData.payload)
        if ($stage -eq $work -or !(Test-Within $work $stage)) { throw 'Invalid staging directory' }
        $id = [IO.Path]::GetFileName($work)
        $backup = [IO.Path]::Combine($parent.FullName, ".update_backup_$id")
        $incoming = [IO.Path]::Combine($parent.FullName, ".update_incoming_$id")
        if (!$WaitForSidecar) {
            Assert-PortableTarget
            Assert-Application $stage
            Assert-Unlinked $stage -Tree
        }
    } elseif ($planData.mode -ne 'installer' -or
        !(Test-Within $work $planData.payload) -or ![IO.File]::Exists($planData.payload)) {
        throw 'Invalid installer payload'
    }
    if ($Validate) { exit 0 }
    if ($WaitForSidecar) {
        Wait-ForUpdateProcesses -SidecarOnly
        exit 0
    }

    $mutexKey = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData(
        [Text.Encoding]::UTF8.GetBytes($target.ToUpperInvariant())))
    $mutex = [Threading.Mutex]::new($false, "Local\VelaUpdate-$mutexKey")
    try { $locked = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $locked = $true }
    if (!$locked) { throw 'Another handoff owns the application directory' }

    Write-UpdateLog 'Waiting for Vela and its bundled sidecar'
    Wait-ForUpdateProcesses
    $mayRestart = $true
    if (!$portable) {
        $started = Start-UpdateProgram $planData.payload $work
        Write-UpdateLog "Installer started (PID $started)"
        exit 0
    }

    if ((Test-Path -LiteralPath $backup) -or (Test-Path -LiteralPath $incoming)) {
        throw 'Update transaction directories already exist'
    }
    # Copy on the target volume before changing the live directory. The final
    # activation and rollback then only need same-volume directory renames.
    [void][IO.Directory]::CreateDirectory($incoming)
    $ownsIncoming = $true
    Get-ChildItem -LiteralPath $stage -Force | ForEach-Object {
        Copy-Item -LiteralPath $_.FullName -Destination $incoming -Recurse -Force
    }
    Assert-Application $incoming
    Assert-PortableTarget
    [IO.Directory]::Move($target, $backup)
    $oldMoved = $true
    [IO.Directory]::Move($incoming, $target)
    $newMoved = $true
    $ownsIncoming = $false
    Assert-Application $target
    $started = Start-UpdateProgram ([IO.Path]::Combine($target, $application)) $target -CheckStartup
} catch {
    $failure = $_
    try {
        if (!$Validate -and !$WaitForSidecar) {
            Write-UpdateLog "Handoff failed: $failure"
        }
    } catch { [Console]::Error.WriteLine($_) }
    if ($mayRestart) {
        try {
            if ($newMoved) {
                [IO.Directory]::Move($target, $incoming)
                $ownsIncoming = $true
            }
            if ($oldMoved) { [IO.Directory]::Move($backup, $target) }
            $restarted = Start-UpdateProgram ([IO.Path]::Combine($target, $application)) $target
            Write-UpdateLog "Previous version restarted (PID $restarted)"
        } catch {
            try { Write-UpdateLog "Rollback/restart failed: $_" } catch { [Console]::Error.WriteLine($_) }
        }
    }
    [Console]::Error.WriteLine($failure)
    exit 1
} finally {
    if ($ownsIncoming) {
        try { [IO.Directory]::Delete($incoming, $true) } catch { [Console]::Error.WriteLine($_) }
    }
    if ($locked) { $mutex.ReleaseMutex() }
    if ($mutex) { $mutex.Dispose() }
}
# Cleanup follows the process launch. A cleanup error cannot roll back a
# version that may already have opened its DLLs.
try {
    Write-UpdateLog "Portable update installed (PID $started)"
    [IO.Directory]::Delete($backup, $true)
    [IO.Directory]::Delete($work, $true)
} catch {
    try { Write-UpdateLog "Cleanup pending: $_" } catch { [Console]::Error.WriteLine($_) }
}
''';
