# capture.ps1 — 高分辨率后台抓窗口（PrintWindow + DPI 感知），不抢焦点、不置顶。
# 相比 agent-desktop screenshot 的优势：本进程先声明 Per-Monitor-V2 DPI 感知，
# 拿到的是物理像素原图（1.5 倍屏不会缩成 2/3），字更清楚、OCR 命中更高。
#
#   pwsh -NoProfile -File capture.ps1 -Window w-348456106 -Out C:\temp\a.png
#   pwsh -NoProfile -File capture.ps1 -Hwnd 39193392 -Out a.png -Json
[CmdletBinding()]
param(
    [string]$Window,
    [long]$Hwnd = 0,
    [Parameter(Mandatory = $true)][string]$Out,
    [switch]$Json
)

$ErrorActionPreference = 'Stop'

Add-Type -AssemblyName System.Drawing

Add-Type @'
using System;
using System.Runtime.InteropServices;
public class Cap {
  [DllImport("user32.dll", SetLastError=true)] public static extern bool SetProcessDpiAwarenessContext(IntPtr v);
  [DllImport("user32.dll", SetLastError=true)] public static extern bool SetProcessDPIAware();
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern bool GetClientRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern bool PrintWindow(IntPtr h, IntPtr hdc, uint flags);
  [DllImport("user32.dll")] public static extern bool IsWindow(IntPtr h);
  [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr h);
  [DllImport("dwmapi.dll")] public static extern int DwmGetWindowAttribute(IntPtr h, int attr, out RECT r, int size);
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
  public static void Dpi() {
    try { if (!SetProcessDpiAwarenessContext(new IntPtr(-4))) SetProcessDPIAware(); }
    catch { SetProcessDPIAware(); }
  }
}
'@

[Cap]::Dpi() | Out-Null

# 窗口 id 与 HWND 数值相同（本机实测）；给了 -Window 就从中解析
if (-not $Hwnd -and $Window) {
    if ($Window -match '(\d+)$') { $Hwnd = [long]$Matches[1] }
    else { Write-Output "ERR 无法从窗口 id 解析 HWND：$Window"; exit 2 }
}
if (-not $Hwnd) { Write-Output 'ERR 需要 -Window w-xxx 或 -Hwnd'; exit 2 }

$h = [IntPtr]$Hwnd
if (-not [Cap]::IsWindow($h)) { Write-Output "ERR HWND $Hwnd 不是有效窗口（可能已关闭）"; exit 1 }
if ([Cap]::IsIconic($h)) { Write-Output "ERR 窗口已最小化（HWND $Hwnd），先 restore"; exit 1 }

# 优先取 DWM 的真实外框（不含阴影），退回 GetWindowRect
$r = New-Object Cap+RECT
$dw = [Cap]::DwmGetWindowAttribute($h, 9, [ref]$r, 16)   # DWMWA_EXTENDED_FRAME_BOUNDS
if ($dw -ne 0 -or ($r.Right - $r.Left) -le 0) { [void][Cap]::GetWindowRect($h, [ref]$r) }
$w = $r.Right - $r.Left; $ht = $r.Bottom - $r.Top
if ($w -le 0 -or $ht -le 0) { Write-Output "ERR 窗口尺寸异常 ${w}x${ht}"; exit 1 }

$bmp = New-Object System.Drawing.Bitmap $w, $ht
$g = [System.Drawing.Graphics]::FromImage($bmp)
$hdc = $g.GetHdc()
$ok = [Cap]::PrintWindow($h, $hdc, 2)     # PW_RENDERFULLCONTENT：DWM 合成窗口也能抓
$g.ReleaseHdc($hdc)
$g.Dispose()

$dir = Split-Path -Parent $Out
if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
$bmp.Save($Out, [System.Drawing.Imaging.ImageFormat]::Png)
$bmp.Dispose()

$info = [pscustomobject]@{
    ok = $true; method = 'printwindow'; path = (Resolve-Path -LiteralPath $Out).Path
    width = $w; height = $ht; x = $r.Left; y = $r.Top; dwm = ($dw -eq 0); rendered = $ok
}
if ($Json) { $info | ConvertTo-Json -Compress } else { $info | Format-List }