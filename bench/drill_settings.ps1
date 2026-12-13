<#
  drill_settings.ps1 —— 靶子 A：在豆包客户端里"改一个开关 → 验证 → 改回 → 再验证"。

  为什么要用像素做判据：语义动作只回报 delivered_unverified，等于"我投了，界面变没变不知道"。
  这条靶子把"改了"和"改回来了"都做成可测的像素差：
    A 面板停在"通用"，开关处于原状态
    B 点一次开关
    C 再点一次（应当复原）
    D 关面板
  合格标准：diff(A,B) 显著 > 0，且 diff(A,C) ≈ 0，且关面板后节点数回到无面板量级。

  第一次实测失败并因此改了两处设计，都写在这里，避免再犯：
    1. 同一个 dump 里的 ref **不能在动作后复用**——点一次开关，面板重绘，ref 全部平移，
       第二次还用旧 ref 就会点到别的东西（实测把面板点没了、还顺手切了页面）。
       所以每次动作前都重新 dump 再按名字定位。
    2. 刚点完立刻 dump，Chromium 侧常返回退化树（count=1）或失败，这是"正在重绘"，
       不是"树不可用"。dump 必须带重试与最小节点数门槛。

  用法：
    pwsh -NoProfile -File bench\drill_settings.ps1 -Window w-348456106 -Out 'E:\target-drill\ui'
    pwsh -NoProfile -File bench\drill_settings.ps1 -Window w-348456106 -Out ... -SwitchName '启动豆包时打开新对话'
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)][string]$Window,
  [Parameter(Mandatory = $true)][string]$Out,
  [string]$SwitchName = '启动豆包时打开新对话',
  [string]$PipeName = 'drillui',
  [int]$SettleMs = 900
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent (Split-Path -Parent $PSCommandPath)
$hand = Join-Path $root 'scripts\hand.ps1'
$handc = Join-Path $root 'native\handc\target\release\handc.exe'
if (-not (Test-Path $Out)) { New-Item -ItemType Directory -Path $Out -Force | Out-Null }

Add-Type -AssemblyName System.Drawing
if (-not ('Drill.Shot' -as [type])) {
  Add-Type -Namespace Drill -Name Shot -ReferencedAssemblies System.Drawing -MemberDefinition @'
[System.Runtime.InteropServices.StructLayout(System.Runtime.InteropServices.LayoutKind.Sequential)]
public struct RECT { public int Left, Top, Right, Bottom; }
[System.Runtime.InteropServices.DllImport("user32.dll")]
public static extern bool GetWindowRect(System.IntPtr h, out RECT r);
[System.Runtime.InteropServices.DllImport("user32.dll")]
public static extern bool PrintWindow(System.IntPtr h, System.IntPtr hdc, uint flags);
'@
}

function Save-Shot([string]$wid, [string]$path) {
  $h = [IntPtr][int64]($wid -replace '^w-', '')
  $r = New-Object Drill.Shot+RECT
  [void][Drill.Shot]::GetWindowRect($h, [ref]$r)
  $w = $r.Right - $r.Left; $hh = $r.Bottom - $r.Top
  $bmp = New-Object System.Drawing.Bitmap($w, $hh)
  $g = [System.Drawing.Graphics]::FromImage($bmp)
  $hdc = $g.GetHdc()
  $ok = [Drill.Shot]::PrintWindow($h, $hdc, 2)
  $g.ReleaseHdc($hdc); $g.Dispose()
  $bmp.Save($path, [System.Drawing.Imaging.ImageFormat]::Png)
  $bmp.Dispose()
  return [pscustomobject]@{ file = (Split-Path -Leaf $path); w = $w; h = $hh; ok = $ok }
}

function Compare-Shot([string]$a, [string]$b, [int]$step = 6) {
  $ia = [System.Drawing.Bitmap]::FromFile($a); $ib = [System.Drawing.Bitmap]::FromFile($b)
  $w = [Math]::Min($ia.Width, $ib.Width); $h = [Math]::Min($ia.Height, $ib.Height)
  $n = 0; $d = 0
  for ($y = 0; $y -lt $h; $y += $step) {
    for ($x = 0; $x -lt $w; $x += $step) {
      $pa = $ia.GetPixel($x, $y); $pb = $ib.GetPixel($x, $y); $n++
      if ([Math]::Abs($pa.R - $pb.R) -gt 8 -or [Math]::Abs($pa.G - $pb.G) -gt 8 -or [Math]::Abs($pa.B - $pb.B) -gt 8) { $d++ }
    }
  }
  $ia.Dispose(); $ib.Dispose()
  [pscustomobject]@{ sampled = $n; diff = $d; pct = if ($n) { [Math]::Round(100.0 * $d / $n, 2) } else { 0 } }
}

function Call($json) { return (((& $handc --pipe $PipeName --json $json) -join '') | ConvertFrom-Json) }

function Dump-Win([int]$min = 20, [int]$tries = 6) {
  $last = $null
  for ($i = 1; $i -le $tries; $i++) {
    $r = Call ('{"op":"dump","window":"' + $Window + '","max":1200}')
    $last = $r
    if ($r.ok -and [int]$r.count -ge $min) { return $r }
    Start-Sleep -Milliseconds 350
  }
  return $last
}

function Test-Panel($d) { return (($d.items | Where-Object { $_.name -eq '搜索设置' }).Count -gt 0) }

# 每次动作都重新 dump → 按名字定位 → invoke，绝不沿用上一次的 ref
function Invoke-ByName([string]$name, [string]$type = '') {
  $d = Dump-Win
  $hit = $d.items | Where-Object { $_.name -eq $name -and (-not $type -or $_.type -eq $type) } | Select-Object -First 1
  if (-not $hit) { return [pscustomobject]@{ ok = $false; why = "找不到 $name"; count = $d.count } }
  $r = Call ('{"op":"invoke","ref":' + $hit.ref + '}')
  return [pscustomobject]@{ ok = [bool]$r.ok; ref = $hit.ref; count = $d.count; why = $r.code }
}

function Ensure-Panel {
  $d = Dump-Win
  if (Test-Panel $d) { return $true }
  for ($i = 1; $i -le 4; $i++) {
    $d = Dump-Win
    $entry = $d.items | Where-Object { $_.name -eq '设置' -and $_.type -eq 'Button' } | Select-Object -First 1
    if (-not $entry) {
      $expand = $d.items | Where-Object { $_.type -eq 'Button' -and $_.name -match '展开侧栏|显示侧栏' } | Select-Object -First 1
      if (-not $expand) { Start-Sleep -Milliseconds 600; continue }
      [void](Call ('{"op":"invoke","ref":' + $expand.ref + '}'))
    } else {
      [void](Call ('{"op":"invoke","ref":' + $entry.ref + '}'))
    }
    Start-Sleep -Milliseconds $SettleMs
    $d = Dump-Win
    if (Test-Panel $d) { return $true }
  }
  return $false
}

$t = [Diagnostics.Stopwatch]::StartNew()
$timeline = New-Object System.Collections.ArrayList
function Mark($name) { [void]$timeline.Add([pscustomobject]@{ step = $name; atMs = [int]$t.ElapsedMilliseconds }) }

# ---- 起手 ----
Get-CimInstance Win32_Process -Filter "Name='pwsh.exe'" | Where-Object { $_.CommandLine -like '*hand.ps1*' } |
  ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
$srv = Start-Process -FilePath (Get-Command pwsh).Source -ArgumentList @('-NoProfile', '-File', $hand, '-Serve', '-PipeName', $PipeName) -PassThru -WindowStyle Hidden
$t0 = [Diagnostics.Stopwatch]::StartNew()
while (-not (Test-Path "\\.\pipe\$PipeName")) { if ($t0.Elapsed.TotalSeconds -gt 40) { throw '服务端未就绪' }; Start-Sleep -Milliseconds 50 }
$primed = $false
for ($i = 0; $i -lt 40; $i++) { $q = & $handc --pipe $PipeName --json '{"op":"ping"}' 2>&1; if ("$q" -match '"ok":true') { $primed = $true; break }; Start-Sleep -Milliseconds 100 }
if (-not $primed) { throw 'ping 失败' }
$readyMs = [int]$t0.ElapsedMilliseconds

if (-not (Ensure-Panel)) { throw '打不开设置面板' }
Mark 'panel-open'

# 确保停在"通用"
[void](Invoke-ByName '通用' 'Button')
Start-Sleep -Milliseconds $SettleMs
$d = Dump-Win
if (-not (Test-Panel $d)) { throw '点"通用"之后面板消失了' }

$sw = $d.items | Where-Object { $_.name -eq $SwitchName } | Select-Object -First 1
if (-not $sw) { throw "面板里找不到开关：$SwitchName" }
$pA = Join-Path $Out 'A-改前.png'; $sA = Save-Shot $Window $pA; Mark 'shot-A'

# 点一次
$r1 = Invoke-ByName $SwitchName
Start-Sleep -Milliseconds $SettleMs
$pB = Join-Path $Out 'B-改后.png'; $sB = Save-Shot $Window $pB; Mark 'shot-B'
$afterB = Dump-Win
$panelAliveB = Test-Panel $afterB

# 再点一次复原
$r2 = Invoke-ByName $SwitchName
Start-Sleep -Milliseconds $SettleMs
$pC = Join-Path $Out 'C-复原后.png'; $sC = Save-Shot $Window $pC; Mark 'shot-C'
$afterC = Dump-Win
$panelAliveC = Test-Panel $afterC

# 关面板
$closeLog = 'none'
if ($panelAliveC) {
  $r3 = Invoke-ByName '关闭' 'Button'
  $closeLog = if ($r3.ok) { 'invoke-关闭' } else { "关不掉：$($r3.why)" }
  Start-Sleep -Milliseconds $SettleMs
}
$d4 = Dump-Win
$pD = Join-Path $Out 'D-关闭后.png'; $sD = Save-Shot $Window $pD; Mark 'shot-D'

$cmpAB = Compare-Shot $pA $pB
$cmpAC = Compare-Shot $pA $pC
$cmpAD = Compare-Shot $pA $pD

$null = & $handc --pipe $PipeName --json '{"op":"shutdown"}' 2>&1

[pscustomobject]@{
  ok = $true; window = $Window; switchName = $SwitchName; out = $Out; readyMs = $readyMs
  nodesPanel = $d.count; nodesAfterClose = $d4.count
  panelAliveAfterToggle = $panelAliveB; panelAliveAfterRevert = $panelAliveC
  invokeToggle1 = $r1; invokeToggle2 = $r2; closeVia = $closeLog
  shots = @($sA, $sB, $sC, $sD)
  diff_A_B = $cmpAB; diff_A_C = $cmpAC; diff_A_D = $cmpAD
  verdict = [pscustomobject]@{
    changed = ($cmpAB.pct -gt 0.1)
    revertedExactly = ($cmpAC.pct -le 0.1)
    panelClosed = (-not (Test-Panel $d4))
  }
  totalMs = [int]$t.ElapsedMilliseconds; timeline = $timeline
} | ConvertTo-Json -Depth 6