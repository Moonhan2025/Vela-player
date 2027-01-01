#Requires -Version 7
param([Parameter(Mandatory)][int]$OwnedPid)
$ErrorActionPreference = 'Stop'
$process = Get-Process -Id $OwnedPid
$target = Join-Path $PSScriptRoot 'runs/q/apps/vela_desktop/build/windows/x64/runner/Release/vela_desktop.exe'
if ($process.Path -ne $target -or $process.MainWindowHandle -eq 0) { throw 'not_qa' }
Add-Type -AssemblyName System.Windows.Forms
Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class QAFrame {
  [DllImport("user32.dll")] public static extern IntPtr SetThreadDpiAwarenessContext(IntPtr ctx);
  [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr hwnd,IntPtr after,int x,int y,int w,int h,uint flags);
  [DllImport("user32.dll")] public static extern uint GetDpiForWindow(IntPtr hwnd);
  [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hwnd);
  [StructLayout(LayoutKind.Sequential)] public struct Last { public uint size, tick; }
  [DllImport("user32.dll")] static extern bool GetLastInputInfo(ref Last x);
  public static bool Idle() {
    var x = new Last { size = 8 };
    return GetLastInputInfo(ref x) && unchecked((uint)Environment.TickCount - x.tick) > 45000;
  }
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hwnd,out int pid);
}
'@
$hwnd = $process.MainWindowHandle
if (![QAFrame]::SetThreadDpiAwarenessContext([IntPtr](-4))) { throw 'dpi' }
$area = [Windows.Forms.Screen]::FromHandle($hwnd).WorkingArea
$w = [Math]::Min(2480, $area.Width - 40)
$h = [Math]::Min(1480, $area.Height - 60)
$id = 0
$null = [QAFrame]::GetWindowThreadProcessId($hwnd,[ref]$id)
if ($process.HasExited -or $id -ne $OwnedPid) { throw 'expired' }
if (![QAFrame]::SetWindowPos($hwnd,[IntPtr]::Zero,($area.Left+20),($area.Top+[Math]::Min(410,$area.Height-$h)),$w,$h,20)) { throw 'layout' }
# A new QA window may not receive focus on an unattended desktop. Never
# override recent user input, or bypass the separate capture checks.
if ([QAFrame]::GetForegroundWindow() -ne $hwnd -and [QAFrame]::Idle() -and !$process.HasExited) {
  $null=[QAFrame]::SetForegroundWindow($hwnd)
}
@{dpi=[QAFrame]::GetDpiForWindow($hwnd);workWidth=$area.Width;workHeight=$area.Height} | ConvertTo-Json -Compress
