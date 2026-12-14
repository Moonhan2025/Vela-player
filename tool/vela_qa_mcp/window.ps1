#Requires -Version 7
param([int]$ProcessId, [switch]$Close, [string]$OutputPath, [string]$Region,
      [switch]$SampleStats, [string]$InspectPath)
$ErrorActionPreference = 'Stop'
if (!$InspectPath) { $process = Get-Process -Id $ProcessId }
if ($Close) {
    if ($process.CloseMainWindow()) { $null = $process.WaitForExit(8000) }
    exit 0
}
Add-Type -AssemblyName System.Drawing.Common
if ($SampleStats -or $InspectPath) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class PixelStats {
    public static object Read(IntPtr scan, int stride, int width, int height, int step) {
        var row = new byte[checked(width * step)];
        var hist = new int[25501];
        long rSum = 0, gSum = 0, bSum = 0, count = (long)width * height;
        int rMax = 0, gMax = 0, bMax = 0, peak = 0;
        long lit = 0;
        for (int y = 0; y < height; y++) {
            // Stride includes alignment padding and may be negative.
            Marshal.Copy(scan + checked(y * stride), row, 0, row.Length);
            for (int i = 0; i < row.Length; i += step) {
                int b = row[i], g = row[i+1], r = row[i+2];
                rSum += r; gSum += g; bSum += b;
                rMax = Math.Max(rMax, r); gMax = Math.Max(gMax, g); bMax = Math.Max(bMax, b);
                int luma = 2126*r + 7152*g + 722*b;
                if (luma > 80000) lit++;
                peak = Math.Max(peak, luma);
                hist[(luma + 50) / 100]++;
            }
        }
        double Percentile(int p) {
            long rank = (count*p + 99) / 100;
            for (int j = 0; j < hist.Length; j++)
                if ((rank -= hist[j]) <= 0) return j / 100.0;
            throw new InvalidOperationException();
        }
        double Mean(long sum) => Math.Round((double)sum / count, 2, MidpointRounding.AwayFromZero);
        return new {
            meanLuma = Math.Round((2126*rSum + 7152*gSum + 722*bSum) / (10000.0*count), 2, MidpointRounding.AwayFromZero),
            p50Luma = Percentile(50), p95Luma = Percentile(95), maxLuma = ((peak+50)/100)/100.0,
            meanRgb = new[] { Mean(rSum), Mean(gSum), Mean(bSum) }, maxRgb = new[] { rMax, gMax, bMax },
            nonBlackRatio = Math.Round((double)lit / count, 4, MidpointRounding.AwayFromZero)
        };
    }
}
'@
}
function Get-PixelStats([Drawing.Bitmap]$Image) {
    $format = [Drawing.Imaging.PixelFormat]::Format32bppArgb
    $step = 4
    if ($Image.PixelFormat -eq [Drawing.Imaging.PixelFormat]::Format24bppRgb) {
        $format = $Image.PixelFormat
        $step = 3
    }
    $area = [Drawing.Rectangle]::new(0, 0, $Image.Width, $Image.Height)
    $bits = $Image.LockBits($area, [Drawing.Imaging.ImageLockMode]::ReadOnly, $format)
    try { [PixelStats]::Read($bits.Scan0, $bits.Stride, $bits.Width, $bits.Height, $step) }
    finally { $Image.UnlockBits($bits) }
}
if ($InspectPath) {
    $bitmap = [Drawing.Bitmap]::new($InspectPath)
    try {
        if ($bitmap.RawFormat.Guid -ne [Drawing.Imaging.ImageFormat]::Png.Guid) { throw 'Expected PNG' }
        @{path=$InspectPath;width=$bitmap.Width;height=$bitmap.Height;stats=(Get-PixelStats $bitmap)} |
            ConvertTo-Json -Depth 4 -Compress
    } finally { $bitmap.Dispose() }
    exit 0
}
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
    $result = @{path=$OutputPath;width=$w;height=$h}
    if ($SampleStats) { $result.stats = Get-PixelStats $bitmap }
    $stream = [IO.File]::Open($OutputPath,[IO.FileMode]::CreateNew)
    try { $bitmap.Save($stream,[Drawing.Imaging.ImageFormat]::Png) }
    finally { $stream.Dispose() }
    $result | ConvertTo-Json -Depth 4 -Compress
} finally { $bitmap.Dispose() }
