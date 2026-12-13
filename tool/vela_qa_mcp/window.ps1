#Requires -Version 7
param([int]$ProcessId, [switch]$Close, [string]$OutputPath, [string]$Region)
$ErrorActionPreference = 'Stop'
$process = Get-Process -Id $ProcessId
if ($Close) {
    if ($process.CloseMainWindow()) { $null = $process.WaitForExit(8000) }
    exit 0
}
Add-Type -AssemblyName System.Drawing.Common
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class WindowCrop {
    [StructLayout(LayoutKind.Sequential)]
    public struct Rect { public int Left, Top, Right, Bottom; }
    [DllImport("user32.dll")] public static extern IntPtr SetThreadDpiAwarenessContext(IntPtr value);
    [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] static extern bool IsIconic(IntPtr h);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll")] static extern IntPtr GetWindow(IntPtr h, int command);
    [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr h, out Rect r);
    [DllImport("user32.dll")] static extern IntPtr MonitorFromRect(ref Rect r, int flags);
    [DllImport("user32.dll")] static extern bool GetMonitorInfo(IntPtr h, ref Info info);
    [StructLayout(LayoutKind.Sequential)]
    struct Info { public int size; public Rect monitor, work; public int flags; }
    [DllImport("dwmapi.dll")] static extern int DwmGetWindowAttribute(IntPtr h, int attr, out Rect r, int size);
    public static Rect Bounds(IntPtr h) {
        if (h == IntPtr.Zero || h != GetForegroundWindow() || IsIconic(h) || !IsWindowVisible(h))
            throw new Exception("Not foreground");
        Rect r;
        if (DwmGetWindowAttribute(h, 9, out r, 16) != 0 && !GetWindowRect(h, out r))
            throw new Exception("No bounds");
        var info = new Info { size = Marshal.SizeOf<Info>() };
        if (!GetMonitorInfo(MonitorFromRect(ref r, 0), ref info) ||
            r.Left < info.monitor.Left || r.Top < info.monitor.Top ||
            r.Right > info.monitor.Right || r.Bottom > info.monitor.Bottom)
            throw new Exception("Off screen");
        int count = 0;
        for (var other = GetWindow(h, 3); other != IntPtr.Zero; other = GetWindow(other, 3)) {
            if (++count > 4096) throw new Exception("Unstable Z order");
            if (!IsWindowVisible(other)) continue;
            Rect o;
            if (!GetWindowRect(other, out o) ||
                (o.Left < r.Right && o.Right > r.Left && o.Top < r.Bottom && o.Bottom > r.Top))
                throw new Exception("Occluded");
        }
        return r;
    }
}
'@
if ([WindowCrop]::SetThreadDpiAwarenessContext([IntPtr](-4)) -eq [IntPtr]::Zero) { throw 'DPI' }
$handle = $process.MainWindowHandle
$r = [WindowCrop]::Bounds($handle)
$x = $y = 0
$w = $r.Right - $r.Left
$h = $r.Bottom - $r.Top
if ($Region) {
    $x,$y,$w,$h = [int[]]($Region.Split(','))
}
if ($x -lt 0 -or $y -lt 0 -or $w -le 0 -or $h -le 0 -or
    $x+$w -gt $r.Right-$r.Left -or $y+$h -gt $r.Bottom-$r.Top) { throw 'Invalid crop' }
$bitmap = [Drawing.Bitmap]::new($w,$h)
try {
    $g = [Drawing.Graphics]::FromImage($bitmap)
    try { $g.CopyFromScreen(($r.Left+$x),($r.Top+$y),0,0,$bitmap.Size) }
    finally { $g.Dispose() }
    if (!$r.Equals([WindowCrop]::Bounds($handle))) { throw 'Window moved' }
    $stream = [IO.File]::Open($OutputPath,[IO.FileMode]::CreateNew)
    try { $bitmap.Save($stream,[Drawing.Imaging.ImageFormat]::Png) }
    finally { $stream.Dispose() }
    @{path=$OutputPath;width=$w;height=$h} | ConvertTo-Json -Compress
} finally { $bitmap.Dispose() }
