<#
  drive.ps1 — 任务级驱动器：把 observe → act → verify → 重试 串成一条循环，由脚本自己跑完一件"事"。

  为什么需要它：hand.ps1 解决"一步多快"，archive.ps1 解决"一类事怎么做"，但"做完这件事算不算完成"
  一直由人（或模型）在对话里临场判断。判断一旦落在对话里，就有两个后果：步骤不可复盘、成功率不可测。
  这个脚本把判断也搬进脚本：每一步都带一个可执行的判据，跑完给出逐步骤结果与任务级成功率。

  三条硬规矩（都是前面靶子用代价换来的）：
    1. 每次动作前重新观测，绝不复用上一次的 ref（ref 跨动作必失效）。
    2. 判据不认返回值，只认可读的状态：元素在不在、值对不对、节点数够不够、文件在不在、日志里有没有那行。
    3. 一步失败不判任务失败：按 retry 重来，并把每次失败的原因留在日志里。

  任务文件（JSON）：
    {
      "name": "示例",
      "budgetMs": 120000,
      "steps": [
        { "id": "s1", "op": "invoke", "window": "w-1234", "name": "关闭", "settleMs": 600,
          "verify": { "gone": { "window": "w-1234", "name": "关闭" } }, "retry": 2 },
        { "id": "s2", "op": "exec", "cmd": "scripts\\archive.ps1 -Root D:\\in -Out D:\\out",
          "verify": { "fileExists": "D:\\out\\manifest.json" } }
      ]
    }

  支持的 op：locate / invoke / setvalue / get / dump / exec / wait
  支持的 verify：exists / gone / value / nodes / fileExists / fileCount / logContains

  用法：
    pwsh -NoProfile -File scripts\drive.ps1 -Task task.json
    pwsh -NoProfile -File scripts\drive.ps1 -Task task.json -Json -Out report.json
    pwsh -NoProfile -File scripts\drive.ps1 -Task task.json -NoAutoServe     # 不自动起 hand 服务
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)][string]$Task,
  [string]$PipeName = 'desktop-tree-hand',
  [switch]$NoAutoServe,
  [switch]$Json,
  [string]$Out
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSCommandPath
$handScript = Join-Path $root 'hand.ps1'

# ---------------------------------------------------------------- 管道客户端
# 一个请求一次连接：hand 服务端是"一客户端一实例"，长连接反而容易在服务端重建时挂住。
function Send-Hand($req) {
  $pc = New-Object System.IO.Pipes.NamedPipeClientStream('.', $PipeName, [System.IO.Pipes.PipeDirection]::InOut)
  try {
    $pc.Connect(1500)
    $sw = New-Object System.IO.StreamWriter($pc, (New-Object System.Text.UTF8Encoding($false)))
    $sw.AutoFlush = $true
    $sw.WriteLine(($req | ConvertTo-Json -Depth 6 -Compress))
    $sr = New-Object System.IO.StreamReader($pc, [System.Text.Encoding]::UTF8)
    $line = $sr.ReadLine()
    if (-not $line) { return [pscustomobject]@{ ok = $false; code = 'EMPTY_REPLY' } }
    return ($line | ConvertFrom-Json)
  } finally {
    $pc.Dispose()
  }
}

$script:serverProc = $null
function Ensure-Server {
  $p = $null
  try { $p = Send-Hand @{ op = 'ping' } } catch { $p = $null }
  if ($p -and $p.ok) { return $true }
  if ($NoAutoServe) { return $false }
  $script:serverProc = Start-Process pwsh -ArgumentList @('-NoProfile', '-File', $handScript, '-Serve', '-PipeName', $PipeName) -PassThru -WindowStyle Hidden
  for ($i = 0; $i -lt 25; $i++) {
    Start-Sleep -Milliseconds 320
    try { $p = Send-Hand @{ op = 'ping' } } catch { $p = $null }
    if ($p -and $p.ok) { return $true }
  }
  return $false
}

function Stop-Server {
  if ($script:serverProc -and -not $script:serverProc.HasExited) {
    try { Stop-Process -Id $script:serverProc.Id -Force -ErrorAction SilentlyContinue } catch {}
  }
}

# ---------------------------------------------------------------- 判据
# 每个判据只读"可观测的状态"，不读任何动作的返回值。
function Test-Verify($spec, $step) {
  if (-not $spec) { return [pscustomobject]@{ ok = $true; why = '无判据（不推荐）' } }

  if ($spec.PSObject.Properties.Name -contains 'exists') {
    $s = $spec.exists
    $r = Send-Hand @{ op = 'locate'; window = $s.window; name = $s.name }
    if ($s.class) { $r = Send-Hand @{ op = 'locate'; window = $s.window; class = $s.class } }
    if ($r.ok) { return [pscustomobject]@{ ok = $true; why = "元素在（$($r.ms) ms）" } }
    return [pscustomobject]@{ ok = $false; why = "元素不在：$($r.code)" }
  }

  if ($spec.PSObject.Properties.Name -contains 'gone') {
    $s = $spec.gone
    $r = Send-Hand @{ op = 'locate'; window = $s.window; name = $s.name }
    if (-not $r.ok -and $r.code -eq 'NOT_FOUND') { return [pscustomobject]@{ ok = $true; why = '已消失' } }
    if ($r.ok) { return [pscustomobject]@{ ok = $false; why = '仍在' } }
    return [pscustomobject]@{ ok = $false; why = "判不了：$($r.code)" }
  }

  if ($spec.PSObject.Properties.Name -contains 'value') {
    $s = $spec.value
    $l = Send-Hand @{ op = 'locate'; window = $s.window; name = $s.name }
    if (-not $l.ok) { return [pscustomobject]@{ ok = $false; why = "定位失败：$($l.code)" } }
    $g = Send-Hand @{ op = 'get'; ref = [int]$l.ref }
    if (-not $g.ok) { return [pscustomobject]@{ ok = $false; why = "读值失败：$($g.code)" } }
    if ([string]$g.value -eq [string]$s.equals) { return [pscustomobject]@{ ok = $true; why = "值=$($g.value)" } }
    return [pscustomobject]@{ ok = $false; why = "值不符：读到 '$($g.value)'，期望 '$($s.equals)'" }
  }

  if ($spec.PSObject.Properties.Name -contains 'nodes') {
    $s = $spec.nodes
    $d = Send-Hand @{ op = 'dump'; window = $s.window; max = [int]($s.max ?? 50) }
    if (-not $d.ok) { return [pscustomobject]@{ ok = $false; why = "dump 失败：$($d.code)" } }
    if ([int]$d.count -ge [int]$s.min) { return [pscustomobject]@{ ok = $true; why = "节点 $($d.count) ≥ $($s.min)" } }
    return [pscustomobject]@{ ok = $false; why = "节点 $($d.count) < $($s.min)" }
  }

  if ($spec.PSObject.Properties.Name -contains 'fileExists') {
    $f = $spec.fileExists
    if (Test-Path -LiteralPath $f) { return [pscustomobject]@{ ok = $true; why = '文件在' } }
    return [pscustomobject]@{ ok = $false; why = '文件不在' }
  }

  if ($spec.PSObject.Properties.Name -contains 'fileCount') {
    $s = $spec.fileCount
    $pat = if ($s.pattern) { $s.pattern } else { '*' }
    $n = @(Get-ChildItem -LiteralPath $s.dir -Filter $pat -File -Recurse -ErrorAction SilentlyContinue).Count
    if ($null -ne $s.equals -and $n -eq [int]$s.equals) { return [pscustomobject]@{ ok = $true; why = "文件数 $n" } }
    if ($null -ne $s.min -and $n -ge [int]$s.min) { return [pscustomobject]@{ ok = $true; why = "文件数 $n ≥ $($s.min)" } }
    return [pscustomobject]@{ ok = $false; why = "文件数 $n 不符合（$($s.equals)/$($s.min)）" }
  }

  if ($spec.PSObject.Properties.Name -contains 'logContains') {
    $s = $spec.logContains
    if (-not (Test-Path -LiteralPath $s.path)) { return [pscustomobject]@{ ok = $false; why = '日志不存在' } }
    $tail = Get-Content -LiteralPath $s.path -Tail 30 -Encoding UTF8
    $hit = @($tail | Where-Object { $_ -like "*$($s.text)*" })
    if ($hit.Count -ge [int]($s.minCount ?? 1)) { return [pscustomobject]@{ ok = $true; why = "日志命中 $($hit.Count) 行" } }
    return [pscustomobject]@{ ok = $false; why = "日志未命中 '$($s.text)'" }
  }

  throw "不认识的判据：$($spec.PSObject.Properties.Name -join ',')"
}

# ---------------------------------------------------------------- 动作
function Invoke-Action($step) {
  switch ($step.op) {
    'locate' {
      $q = @{ op = 'locate'; window = $step.window }
      if ($step.name) { $q.name = $step.name }
      if ($step.class) { $q.class = $step.class }
      return (Send-Hand $q)
    }
    'invoke' {
      # 先定位再动作：ref 只在这一次定位内有效
      $q = @{ op = 'locate'; window = $step.window }
      if ($step.name) { $q.name = $step.name }
      if ($step.class) { $q.class = $step.class }
      $l = Send-Hand $q
      if (-not $l.ok) { return [pscustomobject]@{ ok = $false; code = 'LOCATE_' + $l.code } }
      return (Send-Hand @{ op = 'invoke'; ref = [int]$l.ref })
    }
    'setvalue' {
      $q = @{ op = 'locate'; window = $step.window }
      if ($step.name) { $q.name = $step.name }
      if ($step.class) { $q.class = $step.class }
      $l = Send-Hand $q
      if (-not $l.ok) { return [pscustomobject]@{ ok = $false; code = 'LOCATE_' + $l.code } }
      return (Send-Hand @{ op = 'setvalue'; ref = [int]$l.ref; value = [string]$step.value })
    }
    'get' {
      $q = @{ op = 'locate'; window = $step.window }
      if ($step.name) { $q.name = $step.name }
      $l = Send-Hand $q
      if (-not $l.ok) { return [pscustomobject]@{ ok = $false; code = 'LOCATE_' + $l.code } }
      return (Send-Hand @{ op = 'get'; ref = [int]$l.ref })
    }
    'click' {
      # 坐标点击。mode: post（合成消息，不动物理指针）| cursor（真指针）
      $q = @{ op = 'click'; window = $step.window }
      if ($null -ne $step.x) { $q.x = [int]$step.x }
      if ($null -ne $step.y) { $q.y = [int]$step.y }
      if ($step.name) { $q.name = [string]$step.name }
      if ($step.class) { $q.class = [string]$step.class }
      if ($step.mode) { $q.mode = [string]$step.mode }
      if ($null -ne $step.holdMs) { $q.holdMs = [int]$step.holdMs }
      return (Send-Hand $q)
    }
    'dump' {
      return (Send-Hand @{ op = 'dump'; window = $step.window; max = [int]($step.max ?? 200) })
    }
    'exec' {
      $sw = [Diagnostics.Stopwatch]::StartNew()
      $outText = & pwsh -NoProfile -Command $step.cmd 2>&1 | Out-String
      $sw.Stop()
      $code = $LASTEXITCODE
      return [pscustomobject]@{ ok = ($code -eq 0); code = "EXIT_$code"; ms = [int]$sw.ElapsedMilliseconds; out = $outText.Trim() }
    }
    'wait' {
      Start-Sleep -Milliseconds ([int]($step.settleMs ?? 500))
      return [pscustomobject]@{ ok = $true; code = 'WAITED' }
    }
    default { throw "不认识的 op：$($step.op)" }
  }
}

# ---------------------------------------------------------------- 主循环
if (-not (Test-Path -LiteralPath $Task)) { throw "找不到任务文件：$Task" }
$job = Get-Content -LiteralPath $Task -Raw -Encoding UTF8 | ConvertFrom-Json
$budget = if ($job.budgetMs) { [int]$job.budgetMs } else { 300000 }

$serverOk = Ensure-Server
$t0 = [Diagnostics.Stopwatch]::StartNew()
$rows = @()
$done = 0
$passed = 0

try {
  foreach ($step in $job.steps) {
    if ($t0.ElapsedMilliseconds -gt $budget) {
      $rows += [pscustomobject]@{ id = $step.id; op = $step.op; ok = $false; attempts = 0; ms = 0; why = '超出总预算，跳过' }
      continue
    }
    $done++
    $retry = if ($null -ne $step.retry) { [int]$step.retry } else { 1 }
    # 一条步骤可以写多个通道（via），按顺序试，谁先过判据就用谁：
    #   语义 → 合成点击 → 真指针点击
    # 这才是"失败换方法"；只在同一条通道上重试，等于拿同一个办法撞墙。
    $channels = @()
    if ($step.PSObject.Properties.Name -contains 'via' -and $step.via) {
      foreach ($v in $step.via) {
        $merged = [ordered]@{}
        foreach ($p in $step.PSObject.Properties) { $merged[$p.Name] = $p.Value }
        foreach ($p in $v.PSObject.Properties) { $merged[$p.Name] = $p.Value }
        $channels += [pscustomobject]$merged
      }
    } else {
      $channels = @($step)
    }
    $attempts = @()
    $stepOk = $false
    $winVia = $null
    $swStep = [Diagnostics.Stopwatch]::StartNew()

    $ci = 0
    foreach ($ch in $channels) {
      $ci++
      if ($stepOk) { break }
      for ($a = 1; $a -le ($retry + 1); $a++) {
        if ($stepOk) { break }
        $swA = [Diagnostics.Stopwatch]::StartNew()
        $why = ''
        $actOk = $false
        try {
          if (-not $serverOk -and $ch.op -notin @('exec', 'wait')) { throw 'hand 服务不可用' }
          $r = Invoke-Action $ch
          $actOk = [bool]$r.ok
          if (-not $actOk) { $why = "动作失败：$($r.code)" }
        } catch {
          $why = "动作异常：$($_.Exception.Message)"
        }

        if ($actOk) {
          # 自适应 settle：固定 sleep 是按"最坏情况的 UI 更新延迟"付费（实测占任务每步的 6 成）。
          # 改为先给 60 ms 最小反应窗，然后轮询判据（80 ms 间隔），判据一过立刻走，settleMs 只当上限。
          # 无判据的步骤保留原语义：settleMs（默认 250）是唯一节奏，轮询无从谈起。
          $cap = if ($ch.settleMs) { [int]$ch.settleMs } else { 250 }
          $v = $null
          if (-not $ch.verify) {
            Start-Sleep -Milliseconds $cap
          } else {
            Start-Sleep -Milliseconds 60
            $pollSw = [Diagnostics.Stopwatch]::StartNew()
            while ($true) {
              try { $v = Test-Verify $ch.verify $ch } catch {
                $v = [pscustomobject]@{ ok = $false; why = "判据异常：$($_.Exception.Message)" }
              }
              if ($v.ok) { break }
              if ($pollSw.ElapsedMilliseconds -ge $cap) { break }
              Start-Sleep -Milliseconds 80
            }
          }
          if ($v -and $v.ok) { $stepOk = $true; $winVia = $ci; $why = "判据通过：$($v.why)" }
          else { $why = if ($v) { "判据未过：$($v.why)" } else { '判据未过（无判据）' } }
        }
        $swA.Stop()
        $attempts += [pscustomobject]@{ via = $ci; op = $ch.op; attempt = $a; actOk = $actOk; ok = $stepOk; ms = [int]$swA.ElapsedMilliseconds; why = $why }
        if ($stepOk) { break }
        Start-Sleep -Milliseconds (200 * $a)
      }
    }

    $swStep.Stop()
    if ($stepOk) { $passed++ }
    $rows += [pscustomobject]@{
      id = $step.id; op = $step.op; ok = $stepOk; attempts = $attempts.Count
      via = $winVia; channels = $channels.Count
      ms = [int]$swStep.ElapsedMilliseconds; why = ($attempts | Select-Object -Last 1).why
      detail = $attempts
    }
  }
} finally {
  $t0.Stop()
  Stop-Server
}

$report = [pscustomobject]@{
  task        = $job.name
  server      = $(if ($serverOk) { 'ready' } else { 'unavailable' })
  steps       = $done
  passed      = $passed
  p_hat       = $(if ($done -gt 0) { [Math]::Round($passed / $done, 4) } else { 0 })
  totalMs     = [int]$t0.ElapsedMilliseconds
  budgetMs    = $budget
  msPerStep   = $(if ($done -gt 0) { [int]($t0.ElapsedMilliseconds / $done) } else { 0 })
  rows        = $rows
}

if ($Out) { $report | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $Out -Encoding UTF8 }

if ($Json) {
  $report | ConvertTo-Json -Depth 6
} else {
  "任务   : {0}（hand {1}）" -f $report.task, $report.server
  "结果   : {0}/{1} 步通过  p_hat={2}  总 {3} ms  {4} ms/步" -f $report.passed, $report.steps, $report.p_hat, $report.totalMs, $report.msPerStep
  ""
  $rows | ForEach-Object {
    $mark = if ($_.ok) { 'OK  ' } else { 'FAIL' }
    "  {0} {1,-8} {2,-8} 试 {3} 次  {4,6} ms  {5} {6}" -f $mark, $_.id, $_.op, $_.attempts, $_.ms, $(if ($_.via) { "[通道$($_.via)/$($_.channels)]" } else { '' }), $_.why
  }
}