<#
  drill_toggle.ps1 —— 按"能力"找元素而不是按名字猜：在豆包设置面板里把第一个支持 TogglePattern 的控件
  切换两次，用像素差判定"改了"和"改回来了"。

  为什么另写一个：按名字找开关会拿到"承载文字的行"，那类元素不支持任何动作模式，invoke 直接 NO_PATTERN
  （实测：名字 =「启动豆包时打开新对话」的那个节点 ref=464，invoke 返回 NO_PATTERN，像素差 0.01%）。
  正确做法是先让 hand 逐项探测能力（dump -patterns），再在"支持 toggle"的那一批里挑。

  用法：
    pwsh -NoProfile -File bench\drill_toggle.ps1 -Window w-348456106 -Out 'E:\target-drill\ui3'
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)][string]$Window,
  [Parameter(Mandatory = $true)][string]$Out,
  [string]$PipeName = 'drilltg',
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
  $g = [System.Drawing.Graphics]::FromImage($bmp); $hdc = $g.GetHdc()
  $ok = [Drill.Shot]::PrintWindow($h, $hdc, 2)
  $g.ReleaseHdc($hdc); $g.Dispose(); $bmp.Save($path, [System.Drawing.Imaging.ImageFormat]::Png); $bmp.Dispose()
  [pscustomobject]@{ file = (Split-Path -Leaf $path); ok = $ok }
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
function Dump-Win([switch]$patterns, [int]$min = 20, [int]$tries = 5) {
  $last = $null
  for ($i = 1; $i -le $tries; $i++) {
    $flag = if ($patterns) { 'true' } else { 'false' }
    $json = '{"op":"dump","window":"' + $Window + '","max":1200,"patterns":' + $flag + '}'
    $r = Call $json; $last = $r
    if ($r.ok -and [int]$r.count -ge $min) { return $r }
    Start-Sleep -Milliseconds 350
  }
  return $last
}
function Test-Panel($d) { (($d.items | Where-Object { $_.name -eq '搜索设置' }).Count -gt 0) }

$t = [Diagnostics.Stopwatch]::StartNew()
$log = New-Object System.Collections.ArrayList

Get-CimInstance Win32_Process -Filter "Name='pwsh.exe'" | Where-Object { $_.CommandLine -like '*hand.ps1*' } |
  ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
$srv = Start-Process -FilePath (Get-Command pwsh).Source -ArgumentList @('-NoProfile', '-File', $hand, '-Serve', '-PipeName', $PipeName) -PassThru -WindowStyle Hidden
$t0 = [Diagnostics.Stopwatch]::StartNew()
while (-not (Test-Path "\\.\pipe\$PipeName")) { if ($t0.Elapsed.TotalSeconds -gt 40) { throw '服务端未就绪' }; Start-Sleep -Milliseconds 50 }
$primed = $false
for ($i = 0; $i -lt 40; $i++) { $q = & $handc --pipe $PipeName --json '{"op":"ping"}' 2>&1; if ("$q" -match '"ok":true') { $primed = $true; break }; Start-Sleep -Milliseconds 100 }
if (-not $primed) { throw 'ping 失败' }

# 面板必须开着
$d = Dump-Win
if (-not (Test-Panel $d)) {
  $entry = $d.items | Where-Object { $_.name -eq '设置' -and $_.type -eq 'Button' } | Select-Object -First 1
  if (-not $entry) { throw '没有设置入口，且面板未开' }
  [void](Call ('{"op":"invoke","ref":' + $entry.ref + '}'))
  Start-Sleep -Milliseconds $SettleMs
  $d = Dump-Win
  if (-not (Test-Panel $d)) { throw '面板打不开' }
}
[void]$log.Add([pscustomobject]@{ step = 'panel-open'; atMs = [int]$t.ElapsedMilliseconds; nodes = $d.count })

# 能力探测
$dp = Dump-Win -patterns
$tog = $dp.items | Where-Object { $_.acts -and $_.acts -match 'toggle' }
[void]$log.Add([pscustomobject]@{ step = 'probe-patterns'; atMs = [int]$t.ElapsedMilliseconds; nodes = $dp.count; toggleCount = @($tog).Count })
if (-not @($tog).Count) { throw '面板里没有任何支持 TogglePattern 的元素' }

# 选第一个"附近有文字"的开关：拿它的前一个同组节点当标签（UIA 里开关通常紧跟标签）
$target = @($tog)[0]
$labelGuess = $dp.items | Where-Object { $_.ref -lt $target.ref -and $_.ref -ge ($target.ref - 3) -and $_.name } | Select-Object -Last 1

$pA = Join-Path $Out 'A-改前.png'; $sA = Save-Shot $Window $pA
$r1 = Call ('{"op":"invoke","ref":' + $target.ref + '}')
Start-Sleep -Milliseconds $SettleMs
$pB = Join-Path $Out 'B-改后.png'; $sB = Save-Shot $Window $pB

# 复原：重新探测（重绘后 ref 会平移），按"同一批 toggle 元素里位置最近的那个"再点一次
$dp2 = Dump-Win -patterns
$tog2 = @($dp2.items | Where-Object { $_.acts -and $_.acts -match 'toggle' })
$target2 = $tog2 | Sort-Object { [Math]::Abs($_.ref - $target.ref) } | Select-Object -First 1
$r2 = Call ('{"op":"invoke","ref":' + $target2.ref + '}')
Start-Sleep -Milliseconds $SettleMs
$pC = Join-Path $Out 'C-复原后.png'; $sC = Save-Shot $Window $pC

$cmpAB = Compare-Shot $pA $pB
$cmpAC = Compare-Shot $pA $pC

$null = & $handc --pipe $PipeName --json '{"op":"shutdown"}' 2>&1

[pscustomobject]@{
  ok = $true; window = $Window; out = $Out
  toggleCount = @($tog).Count
  target = [pscustomobject]@{ ref = $target.ref; type = $target.type; name = $target.name; acts = $target.acts }
  labelGuess = if ($labelGuess) { $labelGuess.name } else { $null }
  invoke1 = $r1; invoke2 = $r2
  target2 = [pscustomobject]@{ ref = $target2.ref; name = $target2.name; acts = $target2.acts }
  diff_A_B = $cmpAB; diff_A_C = $cmpAC
  verdict = [pscustomobject]@{ changed = ($cmpAB.pct -gt 0.05); reverted = ($cmpAC.pct -le 0.05) }
  totalMs = [int]$t.ElapsedMilliseconds; log = $log
} | ConvertTo-Json -Depth 6