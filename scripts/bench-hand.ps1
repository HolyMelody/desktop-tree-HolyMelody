<#
  bench-hand.ps1 — 在单进程内经命名管道循环调用 hand 服务，测"常驻手"的单步代价。

  与 bench-flow.ps1 的区别：bench-flow 每步都要起一个 node（agent-desktop）进程，
  测出来的 2.4–2.8 s/步里含固定启动开销；本脚本只连一次管道，之后每步只有
  dump（观察）+ setvalue（动作）+ get（复读）三次往返，用来回答"启动开销到底占多少"。

  用法：
    pwsh -NoProfile -File bench-hand.ps1                       # 默认记事本、20 步 × 3 轮
    pwsh -NoProfile -File bench-hand.ps1 -Window w-247071092 -Steps 30 -Runs 5
    pwsh -NoProfile -File bench-hand.ps1 -LogPath ..\notes\bench-hand.jsonl

  前置：另开一个窗口跑 pwsh -NoProfile -File hand.ps1 -Serve
#>
[CmdletBinding()]
param(
  [string]$Window,
  [int]$Runs = 3,
  [int]$Steps = 20,
  [string]$PipeName = 'desktop-tree-hand',
  [string]$LogPath = (Join-Path $PSScriptRoot '..\notes\bench-hand.jsonl'),
  [int]$ConnectTimeoutMs = 3000
)

$ErrorActionPreference = 'Stop'

# ---- 定位目标窗口：优先用参数，否则找记事本 ----
if (-not $Window) {
  $np = Get-Process notepad -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowHandle -ne 0 } | Select-Object -First 1
  if (-not $np) { throw '找不到记事本窗口，先开一个记事本或用 -Window 指定' }
  $Window = 'w-' + $np.MainWindowHandle
}

$client = New-Object System.IO.Pipes.NamedPipeClientStream('.', $PipeName, [System.IO.Pipes.PipeDirection]::InOut)
try { $client.Connect($ConnectTimeoutMs) } catch { throw "连不上 hand 服务（pipe=$PipeName），先跑 hand.ps1 -Serve" }
$writer = New-Object System.IO.StreamWriter($client, (New-Object System.Text.UTF8Encoding($false)))
$reader = New-Object System.IO.StreamReader($client, [System.Text.Encoding]::UTF8)
$writer.AutoFlush = $true

function Send-Hand {
  param([hashtable]$Req)
  $writer.WriteLine(($Req | ConvertTo-Json -Compress))
  $line = $reader.ReadLine()
  if ($null -eq $line) { throw '管道被对端关闭' }
  return ($line | ConvertFrom-Json)
}

function Get-Cond {
  $os = Get-CimInstance Win32_OperatingSystem
  $cpu = (Get-Counter '\Processor(_Total)\% Processor Time' -SampleInterval 1 -MaxSamples 1).CounterSamples.CookedValue
  [pscustomobject]@{ cpu_pct = [math]::Round($cpu, 1); freemem_mb = [int]($os.FreePhysicalMemory / 1KB) }
}
$cond0 = Get-Cond

$ping = Send-Hand @{ op = 'ping' }
if (-not $ping.ok) { throw "hand 服务无响应：$($ping | ConvertTo-Json -Compress)" }

$rows = New-Object System.Collections.ArrayList
$logDir = Split-Path -Parent $LogPath
if ($logDir -and -not (Test-Path -LiteralPath $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }

$seq = 0
$totalFail = 0
$firstObserveMs = $null

for ($run = 1; $run -le $Runs; $run++) {
  $failAt = 0
  for ($step = 1; $step -le $Steps; $step++) {
    $seq++
    $expect = "hand-$run-$step"

    $sw = [Diagnostics.Stopwatch]::StartNew()
    $dump = Send-Hand @{ op = 'dump'; window = $Window; max = 600; patterns = $false }
    $find = Send-Hand @{ op = 'find'; class = 'Edit' }
    $sw.Stop()
    $observeMs = [int]$sw.ElapsedMilliseconds
    if ($null -eq $firstObserveMs) { $firstObserveMs = $observeMs }

    $ok = $true; $errCode = ''; $actMs = 0; $verifyMs = 0; $via = ''
    if (-not $dump.ok -or -not $find.ok) {
      $ok = $false
      $errCode = if (-not $dump.ok) { "dump:$($dump.code)" } else { "find:$($find.code)" }
    } else {
      $sw = [Diagnostics.Stopwatch]::StartNew()
      $set = Send-Hand @{ op = 'setvalue'; ref = $find.ref; value = $expect }
      $sw.Stop(); $actMs = [int]$sw.ElapsedMilliseconds
      $via = $set.via
      if (-not $set.ok) { $ok = $false; $errCode = "set:$($set.code)" }

      if ($ok) {
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $get = Send-Hand @{ op = 'get'; ref = $find.ref }
        $sw.Stop(); $verifyMs = [int]$sw.ElapsedMilliseconds
        if (-not $get.ok) { $ok = $false; $errCode = "get:$($get.code)" }
        elseif ([string]$get.value -ne $expect) { $ok = $false; $errCode = 'MISMATCH' }
        if (-not $via -and $get.via) { $via = $get.via }
      }
    }

    if (-not $ok -and $failAt -eq 0) { $failAt = $step; $totalFail++ }

    $row = [pscustomobject]@{
      ts = (Get-Date).ToString('s'); run = $run; step = $step; ok = $ok; err = $errCode
      observe_ms = $observeMs; act_ms = $actMs; verify_ms = $verifyMs
      total_ms = ($observeMs + $actMs + $verifyMs); via = $via
      nodes = $(if ($dump.ok) { $dump.count } else { 0 })
    }
    [void]$rows.Add($row)
    ($row | ConvertTo-Json -Compress) | Add-Content -LiteralPath $LogPath -Encoding UTF8
    if (-not $ok) { break }
  }
  "run$run 完成：失败步=$failAt"
}

$writer.Dispose(); $reader.Dispose(); $client.Dispose()

$all = $rows
$okRows = $all | Where-Object ok
$stat = {
  param($vals)
  if (-not $vals -or @($vals).Count -eq 0) { return [pscustomobject]@{ n = 0; mean = $null; sd = $null; p95 = $null } }
  $v = @($vals | Sort-Object)
  $mean = ($v | Measure-Object -Average).Average
  $sd = if ($v.Count -gt 1) { [Math]::Round([Math]::Sqrt((($v | ForEach-Object { ($_ - $mean) * ($_ - $mean) }) | Measure-Object -Sum).Sum / ($v.Count - 1)), 1) } else { 0 }
  $idx = [Math]::Min($v.Count - 1, [int][Math]::Ceiling($v.Count * 0.95) - 1)
  [pscustomobject]@{ n = $v.Count; mean = [Math]::Round($mean, 1); sd = $sd; p95 = $v[$idx] }
}

$cond1 = Get-Cond
$summary = [pscustomobject]@{
  cond_start    = $cond0
  cond_end      = $cond1
  window        = $Window
  runs          = $Runs
  steps_per_run = $Steps
  attempts      = $all.Count
  ok            = $okRows.Count
  p_hat         = [Math]::Round($okRows.Count / [Math]::Max(1, $all.Count), 4)
  cold_first_observe_ms = $firstObserveMs
  observe       = (& $stat ($okRows.observe_ms))
  act           = (& $stat ($okRows.act_ms))
  verify        = (& $stat ($okRows.verify_ms))
  step_total    = (& $stat ($okRows.total_ms))
  via           = ($okRows | Group-Object via | ForEach-Object { "$($_.Name)=$($_.Count)" }) -join ','
  errors        = ($all | Where-Object { -not $_.ok } | Group-Object err | ForEach-Object { "$($_.Name)=$($_.Count)" }) -join ','
}

"--- 常驻手：单次往返（进程内，无 node 启动） ---"
$summary | ConvertTo-Json -Depth 4
"注：cold_first_observe_ms 是连接后第一次 dump（含跨进程 UIA 提供程序初始化），后续为热值。"
"基线对照：bench-flow.ps1 每步 2.4–2.8 s（含每步 node 启动），见 docs/长流程与观测稳定性.md"
