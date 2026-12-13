<#
  bench-flow.ps1 — 长流程衰减实测：同一个"观察→动作→复读"循环跑 N 步，记每步耗时与成败。

  为什么需要：单步成功率 p 与整任务成功率 p^n 是这套方案的核心假设，但一直只有单步数据。
  被测对象是临时记事本窗口（原生小树、可独立复读），每步完整做 observe -> act -> verify，
  失败按错误码分类，最后给出每步耗时、首次失败步位、实测 p_hat 与 N 步全通概率。
  只碰临时记事本进程，不触碰用户文件。

  用法：
    pwsh -NoProfile -File bench-flow.ps1 -Runs 5 -Steps 20
    pwsh -NoProfile -File bench-flow.ps1 -Runs 1 -Steps 5
#>
[CmdletBinding()]
param(
  [int]$Runs = 5,
  [int]$Steps = 20,
  [int]$SnapshotTimeoutMs = 6000,
  [string]$LogPath
)

$ErrorActionPreference = 'Stop'
$ad = Join-Path $env:APPDATA 'npm\agent-desktop.ps1'
if (-not $LogPath) { $LogPath = Join-Path $PSScriptRoot '..\notes\bench-flow.jsonl' }

function Invoke-Ad {
  param([string[]]$CliArgs)
  $out = & $ad @CliArgs 2>$null
  $txt = ($out -join '')
  try { return ($txt | ConvertFrom-Json) } catch {
    return [pscustomobject]@{ ok = $false; error = [pscustomobject]@{ code = 'PARSE_FAILED'; message = $txt } }
  }
}

function Get-WindowByProcId {
  param([int]$TargetPid, [int]$Polls = 10)
  for ($k = 0; $k -lt $Polls; $k++) {
    $o = Invoke-Ad @('list-windows')
    if ($o.ok) {
      foreach ($item in @($o.data)) {
        if ([int]$item.pid -eq $TargetPid) { return $item }
      }
    }
    Start-Sleep -Milliseconds 400
  }
  return $null
}

function Get-EditRef {
  param([string]$WindowId)
  $o = Invoke-Ad @('snapshot', '-i', '--window-id', $WindowId, '--timeout-ms', "$SnapshotTimeoutMs")
  if (-not $o.ok) { return [pscustomobject]@{ ok = $false; code = $o.error.code } }

  $flat = New-Object System.Collections.ArrayList
  $stack = New-Object System.Collections.Stack
  $stack.Push($o.data.tree)
  while ($stack.Count -gt 0) {
    $node = $stack.Pop()
    if ($null -eq $node) { continue }
    $acts = ''
    if ($node.available_actions) { $acts = (@($node.available_actions) -join ',') }
    [void]$flat.Add([pscustomobject]@{ ref = $node.ref_id; role = $node.role; name = $node.name; acts = $acts })
    foreach ($child in @($node.children)) { if ($null -ne $child) { $stack.Push($child) } }
  }

  $edit = $flat | Where-Object { $_.ref -and ($_.role -in @('textfield', 'edit', 'document')) } | Select-Object -First 1
  if (-not $edit) { return [pscustomobject]@{ ok = $false; code = 'NO_EDIT' } }
  return [pscustomobject]@{ ok = $true; ref = $edit.ref; role = $edit.role; complete = $o.data.complete }
}

$all = New-Object System.Collections.ArrayList
for ($r = 1; $r -le $Runs; $r++) {
  $launch = Invoke-Ad @('launch', 'notepad.exe')
  if (-not $launch.ok) { Write-Warning "run $r : launch 失败 $($launch.error.code)"; continue }
  $lp = [int]$launch.data.pid
  $w = Get-WindowByProcId -TargetPid $lp
  if (-not $w) { Write-Warning "run $r : 记事本窗口没出现（pid=$lp）"; continue }
  $wid = $w.id

  $failStep = 0; $failCode = ''; $stepRows = New-Object System.Collections.ArrayList

  for ($i = 1; $i -le $Steps; $i++) {
    $so = [Diagnostics.Stopwatch]::StartNew()
    $e = Get-EditRef -WindowId $wid
    $observeMs = [int]$so.ElapsedMilliseconds
    if (-not $e.ok) {
      $failStep = $i; $failCode = $e.code
      [void]$stepRows.Add([pscustomobject]@{ step = $i; observe_ms = $observeMs; act_ms = 0; verify_ms = 0; ok = $false; code = $e.code })
      break
    }

    $want = "line$i"
    $sa = [Diagnostics.Stopwatch]::StartNew()
    $act = Invoke-Ad @('set-value', $e.ref, $want)
    $actMs = [int]$sa.ElapsedMilliseconds
    if (-not $act.ok) {
      $failStep = $i; $failCode = $act.error.code
      [void]$stepRows.Add([pscustomobject]@{ step = $i; observe_ms = $observeMs; act_ms = $actMs; verify_ms = 0; ok = $false; code = $act.error.code })
      break
    }

    $sv = [Diagnostics.Stopwatch]::StartNew()
    $got = Invoke-Ad @('get', $e.ref, '--property', 'value')
    $verifyMs = [int]$sv.ElapsedMilliseconds
    $v = ''
    if ($got.ok -and $got.data) { $v = [string]$got.data.value }
    $okVerify = $v -match [regex]::Escape($want)
    if (-not $okVerify) {
      $failStep = $i
      if ($got.ok) { $failCode = 'VERIFY_MISMATCH' } else { $failCode = $got.error.code }
    }
    [void]$stepRows.Add([pscustomobject]@{ step = $i; observe_ms = $observeMs; act_ms = $actMs; verify_ms = $verifyMs; ok = $okVerify; code = $(if ($okVerify) { '' } else { $failCode }) })
    if (-not $okVerify) { break }
  }

  $doneSteps = @($stepRows | Where-Object { $_.ok }).Count
  $obsAvg = [int](($stepRows | Measure-Object -Property observe_ms -Average).Average)
  $actAvg = [int](($stepRows | Measure-Object -Property act_ms -Average).Average)
  $verAvg = [int](($stepRows | Measure-Object -Property verify_ms -Average).Average)
  $row = [pscustomobject]@{
    run = $r; window = $wid; steps_target = $Steps; steps_ok = $doneSteps
    complete = ($doneSteps -eq $Steps); fail_step = $failStep; fail_code = $failCode
    observe_avg_ms = $obsAvg; act_avg_ms = $actAvg; verify_avg_ms = $verAvg
  }
  [void]$all.Add($row)
  ([pscustomobject]@{ run = $r; rows = $stepRows } | ConvertTo-Json -Depth 6 -Compress) | Add-Content -Path $LogPath -Encoding utf8

  Stop-Process -Id $lp -Force -ErrorAction SilentlyContinue
  Start-Sleep -Milliseconds 300

  $fs = '-'; if ($failStep -gt 0) { $fs = $failStep }
  $fc = '-'; if ($failCode) { $fc = $failCode }
  Write-Host ("run {0}: {1}/{2} 步 ok, 首败步={3} 码={4}, 观察均 {5} ms / 动作均 {6} ms / 复读均 {7} ms" -f $r, $doneSteps, $Steps, $fs, $fc, $obsAvg, $actAvg, $verAvg)
}

Write-Host "`n=== 汇总 ==="
($all | Format-Table run, steps_ok, complete, fail_step, fail_code, observe_avg_ms, act_avg_ms, verify_avg_ms -AutoSize | Out-String -Width 160) | Write-Host
$totalOk = ($all | Measure-Object -Property steps_ok -Sum).Sum
$totalTry = ($all | Measure-Object -Property steps_target -Sum).Sum
if ($totalTry -gt 0) {
  $p = [math]::Round($totalOk / $totalTry, 3)
  Write-Host ("实测单步成功率 p_hat = {0}（{1}/{2} 步）" -f $p, $totalOk, $totalTry)
  Write-Host ("按此 p 推算 {0} 步全通概率 = {1}" -f $Steps, [math]::Round([math]::Pow($p, $Steps), 3))
}
Write-Host "明细已追加: $LogPath"
