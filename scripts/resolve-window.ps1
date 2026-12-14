# Dot-source this file. Resolve a list-windows result before calling snapshot --window-id.
# Native enumeration is available when the provider's discovery fails or omits a window.
function Get-DesktopTreeNativeWindows {
    if (-not ('DesktopTree.WindowDiscovery' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
namespace DesktopTree {
  public sealed class WindowInfo {
    public string id, app_name, title;
    public uint pid;
    public bool is_focused, minimized, visible;
    public WindowBounds bounds;
    public string source = "win32";
  }
  public sealed class WindowBounds { public int x, y, width, height; }
  public static class WindowDiscovery {
    private delegate bool EnumCallback(IntPtr hwnd, IntPtr state);
    [DllImport("user32.dll")] private static extern bool EnumWindows(EnumCallback callback, IntPtr state);
    [DllImport("user32.dll")] private static extern bool IsWindowVisible(IntPtr hwnd);
    [DllImport("user32.dll")] private static extern bool IsIconic(IntPtr hwnd);
    [DllImport("user32.dll")] private static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr hwnd, out uint pid);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] private static extern int GetWindowText(IntPtr hwnd, StringBuilder text, int capacity);
    [DllImport("user32.dll")] private static extern bool GetWindowRect(IntPtr hwnd, out Rect rect);
    [StructLayout(LayoutKind.Sequential)] private struct Rect { public int Left, Top, Right, Bottom; }
    public static WindowInfo[] Read() {
      var rows = new List<WindowInfo>();
      var foreground = GetForegroundWindow();
      EnumWindows(delegate(IntPtr hwnd, IntPtr state) {
        if (!IsWindowVisible(hwnd)) return true;
        var title = new StringBuilder(4096);
        GetWindowText(hwnd, title, title.Capacity);
        if (title.Length == 0) return true;
        uint processId;
        GetWindowThreadProcessId(hwnd, out processId);
        string app = "";
        try { using (var process = Process.GetProcessById((int)processId)) { app = process.ProcessName + ".exe"; } } catch { }
        Rect rect;
        GetWindowRect(hwnd, out rect);
        rows.Add(new WindowInfo { id = "w-" + hwnd.ToInt64(), app_name = app, title = title.ToString(), pid = processId,
          visible = true, is_focused = hwnd == foreground, minimized = IsIconic(hwnd),
          bounds = new WindowBounds { x = rect.Left, y = rect.Top, width = rect.Right-rect.Left, height = rect.Bottom-rect.Top } });
        return true;
      }, IntPtr.Zero);
      return rows.ToArray();
    }
  }
}
'@
    }
    return [DesktopTree.WindowDiscovery]::Read()
}

function Resolve-DesktopTreeWindow {
    [CmdletBinding()]
    param(
        [string]$App,
        [string]$Window,
        [AllowEmptyCollection()][object[]]$Windows,
        [switch]$NativeFallback,
        [object]$DiscoveryError
    )
    $rows = @($Windows | Where-Object { $null -ne $_ })
    $source = 'agent-desktop'
    $matches = @()
    foreach ($pass in 0..1) {
        if ($Window) {
            $windowId = $Window.Trim()
            if ($windowId -match '^\d+$') { $windowId = 'w-' + $windowId }
            $matches = @($rows | Where-Object { $_.id -eq $windowId })
        } elseif ($App) {
            $query = $App.Trim()
            $queryLeaf = [IO.Path]::GetFileName($query)
            $queryStem = [IO.Path]::GetFileNameWithoutExtension($queryLeaf)
            $matches = @($rows | Where-Object {
                $name = if ($_.app_name) { [string]$_.app_name } else { [string]$_.app }
                $name -ieq $queryLeaf -or [IO.Path]::GetFileNameWithoutExtension($name) -ieq $queryStem
            })
            if ($matches.Count -eq 0) { $matches = @($rows | Where-Object { [string]$_.title -ieq $query }) }
            if ($matches.Count -eq 0) {
                $matches = @($rows | Where-Object { ([string]$_.title).IndexOf($query, [StringComparison]::OrdinalIgnoreCase) -ge 0 })
            }
        } else {
            $matches = @($rows | Where-Object { $_.is_focused -or $_.focus })
        }
        if ($matches.Count -gt 0 -or $pass -eq 1 -or -not $NativeFallback) { break }
        $rows = @(Get-DesktopTreeNativeWindows)
        $source = 'win32'
    }
    if ($matches.Count -eq 1) {
        return [pscustomobject]@{ ok = $true; data = $matches[0]; source = $source; discovery_error = $DiscoveryError }
    }
    if ($matches.Count -gt 1) {
        return [pscustomobject]@{ ok = $false; error = [pscustomobject]@{
            code = 'AMBIGUOUS_TARGET'; message = 'Multiple windows matched. Select one with -Window.'
            candidates = @($matches | Select-Object id, app_name, title, minimized)
        }; discovery_error = $DiscoveryError }
    }
    if ($DiscoveryError -and -not $NativeFallback) {
        return [pscustomobject]@{ ok = $false; error = $DiscoveryError }
    }
    return [pscustomobject]@{ ok = $false; error = [pscustomobject]@{
        code = 'WINDOW_NOT_FOUND'; message = "No window matched App='$App' Window='$Window'."
    }; discovery_error = $DiscoveryError }
}
