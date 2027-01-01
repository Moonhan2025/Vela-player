#Requires -Version 7
# Hold handles, never search for a process to terminate by name.
param([Parameter(Mandatory)][int]$Owner,[Parameter(Mandatory)][int]$Child)
$ErrorActionPreference='Stop'
$parent=Get-Process -Id $Owner
$worker=Get-Process -Id $Child
$null=$parent.Handle
$null=$worker.Handle
$expected=Join-Path $PSScriptRoot 'runs/q/apps/vela_desktop/build/windows/x64/runner/Release/vela_desktop.exe'
if ($worker.Path -ne $expected -or $parent.ProcessName -ne 'node') { throw 'wrong_target' }
$record=Get-CimInstance -ClassName Win32_Process -Filter "ProcessId=$Child" -Property ParentProcessId
if ($record.ParentProcessId -ne $Owner -or $parent.HasExited -or $worker.HasExited) { throw 'wrong_owner' }
Write-Output 'ready'
while (!$worker.WaitForExit(300)) {
  if ($parent.HasExited) {
    if (!$worker.HasExited) { $null=$worker.CloseMainWindow() }
    if (!$worker.WaitForExit(8000)) { $worker.Kill() }
    break
  }
}
