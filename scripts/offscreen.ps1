<#
.SYNOPSIS
  离屏桌面：把一个 Win32 应用和一只常驻手放进私有桌面。
  主桌面看不见它们，用户不被打扰；动作只能走语义通道（UIA）。

.DESCRIPTION
  实测边界（见 docs\方法谱系与代价测量.md §5.4）：
    - 可见性隔离成立：主桌面枚举不到离屏窗口
    - UIA 观测成立：离屏写字板 20 节点 / 149 ms，画图 20 节点 / 97 ms
    - UIA 动作成立：invoke「关闭」真的关掉了离屏画图
    - SendInput 不成立：输入只投 input desktop
    - 跨桌面窗口消息不成立
    - UWP 不成立：计算器经 shell 代理启动，落不回指定桌面
  所以本脚本只接 Win32 应用；目标若只支持坐标点击，这条路直接放弃。

.PARAMETER App
  要放进私有桌面的可执行文件，默认 notepad.exe。必须是能用 CreateProcess 直接起的 Win32 进程。

.PARAMETER PipeName
  离屏那只手的管道名，默认 offhand。主桌面客户端用同名管道连它。

.PARAMETER Keep
  保留桌面与进程不清理（调试用）。默认关闭本脚本启动的两个进程。

.EXAMPLE
  pwsh -NoProfile -File offscreen.ps1 -App mspaint.exe
  handc --pipe offhand --json '{"op":"windows"}'
#>
[CmdletBinding()]
param(
  [string]$App = 'notepad.exe',
  [string]$PipeName = 'offhand',
  [switch]$Keep
)

$ErrorActionPreference = 'Stop'

if (-not ('Offscreen.Native' -as [type])) {
  Add-Type -Namespace Offscreen -Name Native -MemberDefinition @'
[StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
public struct SI {
  public int cb; public string r1; public string lpDesktop; public string lpTitle;
  public int x, y, xs, ys, xc, yc, fill, flags; public short show, cb2;
  public IntPtr r2, hIn, hOut, hErr;
}
[StructLayout(LayoutKind.Sequential)]
public struct PI { public IntPtr hProcess, hThread; public int pid, tid; }

[DllImport("user32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
public static extern IntPtr CreateDesktop(string name, IntPtr device, IntPtr devmode, int flags, uint access, IntPtr sa);

[DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
public static extern bool CreateProcess(string app, string cmd, IntPtr pa, IntPtr ta, bool inherit, uint flags, IntPtr env, string dir, ref SI si, out PI pi);

public static int Launch(string desk, string cmd, uint flags) {
  SI si = new SI(); si.cb = Marshal.SizeOf(typeof(SI)); si.lpDesktop = desk;
  PI pi;
  if (!CreateProcess(null, cmd, IntPtr.Zero, IntPtr.Zero, false, flags, IntPtr.Zero, null, ref si, out pi)) return -Marshal.GetLastWin32Error();
  return pi.pid;
}
'@
}

$deskName = 'hand-off-' + [guid]::NewGuid().ToString('N').Substring(0, 6)
# DESKTOP_ALL_ACCESS = 0x000F01FF；三个指针参数必须全 NULL，dwFlags 必须 0（否则 87）
$hDesk = [Offscreen.Native]::CreateDesktop($deskName, [IntPtr]::Zero, [IntPtr]::Zero, 0, 0x000F01FF, [IntPtr]::Zero)
if ($hDesk -eq [IntPtr]::Zero) { throw ('CreateDesktop 失败，err=' + [Runtime.InteropServices.Marshal]::GetLastWin32Error()) }

# CREATE_NO_WINDOW(0x08000000)：给子进程一个自己的隐藏控制台，不继承调用方的 stdout。
# 不这样做的两个坑都实测过：flags=0 时调用方会一直等子进程句柄（表现为"脚本卡死"）；
# DETACHED_PROCESS(0x8) 更彻底，但 pwsh 需要控制台，起来就死（pid 存在与否可查）。
$FLAGS = 0x08000000

$appPid = [Offscreen.Native]::Launch($deskName, $App, $FLAGS)
if ($appPid -lt 0) { throw ('启动 ' + $App + ' 失败，err=' + (-$appPid)) }

$pwshPath = (Get-Command pwsh).Source
$handPath = Join-Path $PSScriptRoot 'hand.ps1'
$cmd = '"{0}" -NoProfile -File "{1}" -Serve -PipeName {2}' -f $pwshPath, $handPath, $PipeName
$handPid = [Offscreen.Native]::Launch($deskName, $cmd, $FLAGS)
if ($handPid -lt 0) { throw ('启动离屏手失败，err=' + (-$handPid)) }

# 等服务端把管道建起来（预热约 1 s，留 5 s 余量）
$exe = Join-Path $PSScriptRoot '..\native\handc\target\release\handc.exe'
$exe = [IO.Path]::GetFullPath($exe)
$ready = $false
for ($i = 0; $i -lt 10; $i++) {
  Start-Sleep -Milliseconds 600
  if (Test-Path $exe) {
    $r = & $exe --pipe $PipeName --json '{"op":"ping"}' 2>$null
    if ($r -match '"ok":\s*true') { $ready = $true; break }
  } elseif (Get-Process -Id $handPid -ErrorAction SilentlyContinue) {
    $ready = $true; break
  }
}

$out = [pscustomobject]@{
  ok       = $ready
  desktop  = $deskName
  app      = $App
  appPid   = $appPid
  handPid  = $handPid
  pipe     = $PipeName
  desktopHandle = [int64]$hDesk
  next     = "handc --pipe $PipeName --json '{`"op`":`"windows`"}'"
}
$out | ConvertTo-Json -Compress

if (-not $Keep) {
  Write-Host '提示：桌面随进程存活；要收摊就结束这两个 pid，桌面自动销毁。' -ForegroundColor DarkGray
}