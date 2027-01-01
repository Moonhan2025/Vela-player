#Requires -Version 7.0
# Execute only the entry points' gate slices. No runner, SDK or live PID needed.
$ErrorActionPreference = 'Stop'
$appRoot = [IO.Path]::GetFullPath("$PSScriptRoot/../apps/vela_desktop")
$build = Get-Content -Raw -LiteralPath "$appRoot/scripts/build_windows.ps1"
$package = Get-Content -Raw -LiteralPath "$PSScriptRoot/package_windows.ps1"
$start = $package.LastIndexOf('if ($PlanOnly) {', $package.IndexOf("Write-Section 'Plan'"))
$end = $package.IndexOf('if (-not (Test-Path -LiteralPath $runnerDir', $start)
$runnerLine = ($package -split '\r?\n' -match '^\$runnerDir = ')[0]
$entries = @{
    build = [scriptblock]::Create($build.Substring($build.IndexOf('$flutterExe = Resolve-FlutterExecutable')))
    package = [scriptblock]::Create("$runnerLine`n" + $package.Substring($start, $end - $start))
}

function Invoke-GuardCase($Entry, $Config, $Case, $Players, $Expected) {
    $calls = [Collections.Generic.List[string]]::new()
    $PlanOnly = $Case -like 'plan*'
    $SkipBuild = $Case -like '*skip'
    $missing = @()
    $flutterExe = 'FakeFlutter'
    $pwshExe = 'FakePwsh'
    $linkPluginsScript = 'link_plugins.ps1'
    $LASTEXITCODE = 0
    function Get-Process {
        param($Name, $ErrorAction)
        if ($Name -ne 'vela_desktop') { throw 'unexpected process query' }
        $calls.Add('query')
        if ($Case -eq 'query-error') { throw 'access denied' }
        if ($Case -eq 'no-match') {
            throw [Management.Automation.ErrorRecord]::new(
                [Exception]::new('no match'), 'NoProcessFoundForGivenName,Microsoft.PowerShell.Commands.GetProcessCommand',
                [Management.Automation.ErrorCategory]::ObjectNotFound, $Name)
        }
        $Players
    }
    function Stop-Process { $calls.Add('STOP') }
    function Resolve-FlutterExecutable { 'FakeFlutter' }
    function FakeFlutter { $calls.Add($args[0]) }
    function FakeLink { $calls.Add('link') }
    function FakeInject { $calls.Add('inject') }
    function Join-Path {
        param($Path, $ChildPath)
        switch ($ChildPath) {
            'link_plugins.ps1' { 'FakeLink' }
            'inject_runtime.ps1' { 'FakeInject' }
            default { Microsoft.PowerShell.Management\Join-Path $Path $ChildPath }
        }
    }
    function New-Item { $calls.Add('dist') }
    function Write-Section { $calls.Add($args[0]) }
    function Write-Step {}
    function Invoke-Native {
        param($FilePath, $Arguments)
        if ($FilePath -eq $flutterExe) { $calls.Add($Arguments[0]) }
        elseif ($Arguments[2] -eq $linkPluginsScript) { $calls.Add('link') }
        else { throw 'unexpected native invocation' }
    }
    function Invoke-RunnerInjection {
        param([switch]$SkipBuild)
        $calls.Add("inject-$SkipBuild")
    }
    $message = ''
    try { & $entries[$Entry] *> $null } catch { $message = $_.Exception.Message }
    $trace = $calls -join ','
    $prefix = if ($Entry -eq 'package') { 'dist,Gate,query' } else { 'query' }
    $wanted = switch ($Expected) {
        'allow' {
            if ($Entry -eq 'package') { "$prefix,pub,link,analyze,test,Build,build,inject-False" }
            else { "$prefix,pub,link,build,inject" }
        }
        'plan' { 'Plan' }
        'skip' { 'dist,inject-True' }
        default { $prefix }
    }
    $errorOK = if ($Expected -in 'busy','unknown') {
        $message -like "*vela_desktop*$Expected*"
    } else { !$message }
    if ($trace -ne $wanted -or !$errorOK) {
        $failures.Add("$Entry/$Config/$Case got [$trace] $message expected [$wanted] $Expected")
    }
    $totals[$Entry]++
    $counts["$Entry/$Expected"]++
}

$failures = [Collections.Generic.List[string]]::new()
$totals = @{ build = 0; package = 0 }
$counts = @{}
$unreadable = [pscustomobject]@{ Id = -3 }
$unreadable | Add-Member ScriptProperty Path { throw 'access denied' }
foreach ($entry in 'build','package') {
    foreach ($config in 'Debug','Profile','Release') {
        $root = "$appRoot/build/windows/x64/runner"
        $other = if ($config -eq 'Debug') { 'Profile' } else { 'Debug' }
        $foreign = [pscustomobject]@{ Id = -1; Path = "$root/$other/vela_desktop.exe" }
        $target = [pscustomobject]@{ Id = -2; Path = "$root/tmp/../$config/vela_desktop.exe".ToUpperInvariant() }
        Invoke-GuardCase $entry $config none @() allow
        Invoke-GuardCase $entry $config no-match @() allow
        Invoke-GuardCase $entry $config query-error @() unknown
        Invoke-GuardCase $entry $config foreign @($foreign) allow
        Invoke-GuardCase $entry $config target @($target) busy
        Invoke-GuardCase $entry $config mixed @($foreign,$target) busy
        Invoke-GuardCase $entry $config unreadable @($foreign,$unreadable) unknown
        foreach ($path in @($null,'','  ','relative/vela_desktop.exe',"bad`0path")) {
            Invoke-GuardCase $entry $config invalid @([pscustomobject]@{ Id = -4; Path = $path }) unknown
        }
    }
}
Invoke-GuardCase package Release plan @($target) plan
Invoke-GuardCase package Release skip @($target) skip
Invoke-GuardCase package Release plan-skip @($unreadable) plan
$failures
$counts.GetEnumerator() | Sort-Object Name | ForEach-Object { "$($_.Key)=$($_.Value)" }
"build=$($totals.build) package=$($totals.package) fail=$($failures.Count)"
if ($failures.Count) { exit 1 }
