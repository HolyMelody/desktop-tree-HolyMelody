<#
  _win.ps1 — 靶子脚本共用的小工具：按 pid + 类名前缀找顶层窗口，返回 w-<hwnd>。

  为什么不能直接用 (Get-Process).MainWindowHandle：同一个 pwsh 进程有两个顶层窗口——
  控制台窗口（ConsoleWindowClass）和窗体（WindowsForms10.*），MainWindowHandle 给哪一个
  取决于谁先就绪。实测踩过：拿到控制台句柄 → 所有 locate 都 NOT_FOUND，任务 0/3，
  原因却长得像"目标不响应"。
#>
if (-not ('DrillWin.Native' -as [type])) {
  Add-Type -Namespace DrillWin -Name Native -MemberDefinition @'
[System.Runtime.InteropServices.StructLayout(System.Runtime.InteropServices.LayoutKind.Sequential)]
public struct RECT { public int Left, Top, Right, Bottom; }
public delegate bool EnumProc(System.IntPtr h, System.IntPtr l);
[System.Runtime.InteropServices.DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc f, System.IntPtr l);
[System.Runtime.InteropServices.DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(System.IntPtr h, out uint pid);
[System.Runtime.InteropServices.DllImport("user32.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode)] public static extern int GetClassName(System.IntPtr h, System.Text.StringBuilder s, int n);
[System.Runtime.InteropServices.DllImport("user32.dll")] public static extern bool IsWindowVisible(System.IntPtr h);
[System.Runtime.InteropServices.DllImport("user32.dll")] public static extern bool GetWindowRect(System.IntPtr h, out RECT r);
'@
}

function Find-WindowId {
  param([Parameter(Mandatory = $true)][int]$ProcessId, [string]$ClassLike = 'WindowsForms10', [string]$TitleLike = '')
  $hits = New-Object System.Collections.ArrayList
  $cb = [DrillWin.Native+EnumProc] {
    param($h, $l)
    $p = [uint32]0
    [void][DrillWin.Native]::GetWindowThreadProcessId($h, [ref]$p)
    if ($p -ne [uint32]([int64]$l)) { return $true }
    if (-not [DrillWin.Native]::IsWindowVisible($h)) { return $true }
    $sb = New-Object System.Text.StringBuilder 256
    [void][DrillWin.Native]::GetClassName($h, $sb, 256)
    $cls = $sb.ToString()
    if ($ClassLike -and $cls -notlike "$ClassLike*") { return $true }
    [void]$hits.Add(('w-' + [int64]$h))
    return $true
  }
  [void][DrillWin.Native]::EnumWindows($cb, [IntPtr]$ProcessId)
  if ($hits.Count -eq 0) { return $null }
  return $hits[0]
}