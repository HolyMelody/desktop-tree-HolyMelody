<#
  bench_cache.ps1 —— 等节点对照：同一窗口、同一节点集，比"批量缓存读"与"逐属性惰性读"。

  为什么要它：此前用 2 节点的窗口量出 10 ms，用 26 节点的窗口量出 52.5 ms，
  就得出"CacheRequest 值 5 倍"——那是两个横坐标，结论无效。这里把横坐标固定住：
  三种读法必须在同一次 FindAll 的同一批节点上跑，且都报 ms/node。

  三种读法：
    cached    CacheRequest(7 属性) + FindAll(Subtree) + GetCachedPropertyValue×7
              —— 与 hand.ps1 的 dump 完全同路
    lazy      FindAll(Subtree) 无缓存 + Current.<属性>×7（每个属性一次跨进程调用）
    minimal   FindAll 无缓存 + 只读 2 个属性（ControlType / Name）——"少取"路线的代表

  用法：
    pwsh -NoProfile -File bench_cache.ps1 -Window w-1234 -Repeat 5
    pwsh -NoProfile -File bench_cache.ps1 -ListWindows      # 先看有哪些窗口和节点数

  判据：只有当 cached 与 lazy 的 ms/node 出现稳定差距，并且 minimal 不低于 lazy 的
  单位成本时，"批量缓存省时间"才成立；否则应改口为"批量缓存省的是往返次数，不是时间"。
#>
[CmdletBinding()]
param(
  [string]$Window,
  [int]$Repeat = 5,
  [switch]$ListWindows
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
$AE = [System.Windows.Automation.AutomationElement]
$TS = [System.Windows.Automation.TreeScope]
$TC = [System.Windows.Automation.Condition]::TrueCondition

$PROPS = @('NameProperty','ControlTypeProperty','AutomationIdProperty','IsEnabledProperty','IsOffscreenProperty','ClassNameProperty','IsKeyboardFocusableProperty')

function Get-Root([string]$wid) {
  $h = [int64]($wid -replace '^w-', '')
  $el = $AE::FromHandle([IntPtr]$h)
  if (-not $el) { throw "窗口句柄无效：$wid" }
  return $el
}

function Measure-Cached($root, [int[]]$propCounts) {
  $sw = [Diagnostics.Stopwatch]::StartNew()
  $cr = New-Object System.Windows.Automation.CacheRequest
  foreach ($p in $PROPS) { $cr.Add($AE::$p) }
  $cr.TreeScope = $TS::Subtree
  if ($cr.PSObject.Methods['Push']) { $cr.Push() } else { $cr.Activate() }
  $n = 0; $sink = 0
  try {
    $all = $root.FindAll($TS::Descendants, $TC)
    $n = $all.Count
    foreach ($el in $all) {
      foreach ($p in $PROPS) {
        $v = $el.GetCachedPropertyValue($AE::$p)
        if ($null -ne $v) { $sink++ }
      }
    }
  } finally {
    try { $cr.Pop() } catch { try { $cr.Deactivate() } catch { } }
  }
  $sw.Stop()
  return [pscustomobject]@{ variant = 'cached'; nodes = $n; ms = [int]$sw.ElapsedMilliseconds; sink = $sink }
}

function Measure-Lazy($root, [string[]]$propNames) {
  $sw = [Diagnostics.Stopwatch]::StartNew()
  $n = 0; $sink = 0
  $all = $root.FindAll($TS::Descendants, $TC)
  $n = $all.Count
  foreach ($el in $all) {
    foreach ($p in $propNames) {
      $v = $el.Current.$p
      if ($null -ne $v) { $sink++ }
    }
  }
  $sw.Stop()
  return [pscustomobject]@{ variant = 'lazy'; nodes = $n; ms = [int]$sw.ElapsedMilliseconds; sink = $sink }
}

function Measure-Minimal($root) {
  $sw = [Diagnostics.Stopwatch]::StartNew()
  $n = 0; $sink = 0
  $all = $root.FindAll($TS::Descendants, $TC)
  $n = $all.Count
  foreach ($el in $all) {
    $v = $el.Current.ControlType
    if ($null -ne $v) { $sink++ }
    $v = $el.Current.Name
    if ($null -ne $v) { $sink++ }
  }
  $sw.Stop()
  return [pscustomobject]@{ variant = 'minimal'; nodes = $n; ms = [int]$sw.ElapsedMilliseconds; sink = $sink }
}

if ($ListWindows) {
  $rows = foreach ($el in $AE::RootElement.FindAll($TS::Children, $TC)) {
    try {
      $c = $el.Current
      if ($c.ControlType -ne [System.Windows.Automation.ControlType]::Window) { continue }
      if ($c.IsOffscreen) { continue }
      [pscustomobject]@{ id = 'w-' + [int64]$c.NativeWindowHandle; title = $c.Name; pid = $c.ProcessId }
    } catch { continue }
  }
  $rows | ConvertTo-Json -Depth 3
  return
}

if (-not $Window) { throw '需要 -Window（或先跑 -ListWindows）' }

$root = Get-Root $Window
$lazyProps = @('Name','ControlType','AutomationId','IsEnabled','IsOffscreen','ClassName','IsKeyboardFocusable')
$rows = @()
for ($i = 0; $i -lt $Repeat; $i++) {
  $rows += Measure-Cached $root
  $rows += Measure-Lazy $root $lazyProps
  $rows += Measure-Minimal $root
}

$summary = $rows | Group-Object variant | ForEach-Object {
  $ms = ($_.Group | ForEach-Object { $_.ms } | Sort-Object)
  $nodes = ($_.Group | ForEach-Object { $_.nodes } | Sort-Object)[0]
  $med = $ms[[int][Math]::Floor($ms.Count / 2)]
  $perNode = if ($nodes -gt 0) { [Math]::Round($med / $nodes, 2) } else { $null }
  [pscustomobject]@{
    variant = $_.Name
    runs = $ms.Count
    nodes = $nodes
    medianMs = $med
    minMs = $ms[0]
    maxMs = $ms[-1]
    msPerNode = $perNode
  }
}
[pscustomobject]@{ window = $Window; repeat = $Repeat; rows = $rows; summary = $summary } | ConvertTo-Json -Depth 5