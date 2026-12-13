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
  [switch]$RecordProfileFailures,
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
  $pending = $sr.ReadLineAsync()
  if (-not $pending.Wait(5000)) { throw 'HAND_REPLY_TIMEOUT' }
  $line = $pending.GetAwaiter().GetResult()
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

  if ($spec.PSObject.Properties.Name -contains 'windowState') {
    $s = $spec.windowState
    if (-not ('DriveState.Native' -as [type])) {
      Add-Type -Namespace DriveState -Name Native -MemberDefinition '[System.Runtime.InteropServices.DllImport("user32.dll")] public static extern bool IsWindow(System.IntPtr h); [System.Runtime.InteropServices.DllImport("user32.dll")] public static extern bool IsIconic(System.IntPtr h); [System.Runtime.InteropServices.DllImport("user32.dll")] public static extern bool IsZoomed(System.IntPtr h);'
    }
    $handle = [IntPtr][int64]($s.window -replace '^w-', '')
    if (-not [DriveState.Native]::IsWindow($handle)) { return [pscustomobject]@{ok=$false;why='窗口不存在'} }
    if ($s.equals -notin @('minimized','restored','maximized')) { throw 'windowState.equals 必须是 minimized/restored/maximized' }
    $actual = if ([DriveState.Native]::IsIconic($handle)) { 'minimized' } elseif ([DriveState.Native]::IsZoomed($handle)) { 'maximized' } else { 'restored' }
    return [pscustomobject]@{ok=($actual -eq $s.equals);why="窗口状态=$actual，期望=$($s.equals)"}
  }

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
    if (Test-Path -LiteralPath $f -PathType Leaf) { return [pscustomobject]@{ ok = $true; why = '文件在' } }
    return [pscustomobject]@{ ok = $false; why = '文件不在' }
  }

  if ($spec.PSObject.Properties.Name -contains 'fileCount') {
    $s = $spec.fileCount
    if (-not (Test-Path -LiteralPath $s.dir -PathType Container)) { return [pscustomobject]@{ok=$false;why='目录不存在'} }
    $pat = if ($s.pattern) { $s.pattern } else { '*' }
    $n = @(Get-ChildItem -LiteralPath $s.dir -Filter $pat -File -Recurse -ErrorAction Stop).Count
    if ($null -ne $s.equals -and $n -eq [int]$s.equals) { return [pscustomobject]@{ ok = $true; why = "文件数 $n" } }
    if ($null -ne $s.min -and $n -ge [int]$s.min) { return [pscustomobject]@{ ok = $true; why = "文件数 $n ≥ $($s.min)" } }
    return [pscustomobject]@{ ok = $false; why = "文件数 $n 不符合（$($s.equals)/$($s.min)）" }
  }

  if ($spec.PSObject.Properties.Name -contains 'logContains') {
    $s = $spec.logContains
    if (-not (Test-Path -LiteralPath $s.path)) { return [pscustomobject]@{ ok = $false; why = '日志不存在' } }
    $allLines = @(Get-Content -LiteralPath $s.path -Encoding UTF8)
    $offset = $script:logOffsets[[string]$s.path]
    $currentLength = (Get-Item -LiteralPath $s.path).Length
    if ($allLines.Count -lt $offset.lineCount -or $currentLength -lt $offset.length) { return [pscustomobject]@{ok=$false;why='日志截断，无法确认新事件'} }
    $tail = @($allLines | Select-Object -Skip $offset.lineCount)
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

# ---------------------------------------------------------------- 失败契约（纲领层接口）
# 上层编排（人或模型）读这份契约决定下一步：code 是机器判读的键；
# evidence 只汇编"已经发生"的观测（失败路径不做额外观测，避免失败变贵）；
# nextSuggestions 按台账教训排好、每条带编号——纲领可采纳可忽略，采纳与否仍要过判据。
function Get-ChannelDesc($ch) {
  $t = [string]$ch.op
  if ($ch.name) { $t += "(name=$($ch.name))" }
  elseif ($null -ne $ch.x -and $null -ne $ch.y) { $t += "(x=$($ch.x),y=$($ch.y),mode=$($ch.mode ?? 'post'))" }
  elseif ($ch.class) { $t += "(class=$($ch.class))" }
  elseif ($ch.cmd) { $t += "(cmd=$($ch.cmd))" }
  return $t
}

function Get-FailCode([string]$why) {
  if ($why -match '超出总预算') { return 'BUDGET_EXCEEDED' }
  if ($why -match '^动作失败：(.+)$') { return $Matches[1] }
  if ($why -match '^动作异常：hand 服务不可用') { return 'HAND_UNAVAILABLE' }
  if ($why -match '^动作异常：') { return 'ACTION_ERROR' }
  if ($why -match '^判据未过') { return 'VERIFY_FAIL' }
  return 'UNKNOWN'
}

function Get-NextSuggestions($code) {
  switch -Regex ($code) {
    '^LOCATE_NOT_FOUND$' { @(
      '先核窗口与树：hand dump 该窗口看 count/truncated（漏传 max 会假性空树，#54）',
      'Chromium 懒树"查不到但点得到"：改 click(name=...)，或 OCR/像素锚定后 click(x,y,mode=post)（#78/#80）',
      '若目标确实不存在：本步应改判据或删除（负向对照 #72）'); break }
    '^LOCATE_' { @(
      '定位层出错（非"未命中"）：先核窗口还在不在（hand windows / agent-desktop list-windows）——窗口重建后 id 会变（#66/#73）',
      '窗口在再看树：dump 的 count/truncated（#54）',
      '仍找不到则按 NOT_FOUND 处理：懒树 click(name)、OCR/像素锚定（#78/#80）、负向改判据（#72）'); break }
    '^NO_PATTERN$' { @(
      '自绘控件语义不落地（#67/#68）：改 click(name=...)（hand 自算坐标）或像素定位后 click(x,y,mode=post)；cursor 仅限用户明确同意'); break }
    '^HAND_UNAVAILABLE$' { @(
      '起常驻手 hand.ps1 -Serve 或改一次性客户端；ERROR_PIPE_BUSY 先看服务端日志（#64）'); break }
    '^VERIFY_FAIL$' { @(
      '判据过严会造假失败（#77）：放宽为关键片段；若确未生效，换下一通道（post→cursor→CDP），勿在同通道重试'); break }
    '^EXIT_' { @(
      'exec 失败看 out 输出；单次 exec 含 pwsh 启动 1.2–4.7 s 税（#74），常调工具应改调已编译 exe'); break }
    '^ACTION_ERROR$' { @(
      '看 evidence.lastAction.why 的异常消息；STALE_REF 类：动作前必须重新观测（ref 一次性，#66）'); break }
    '^BUDGET_EXCEEDED$' { @(
      '提高 budgetMs 或拆小任务'); break }
    default { @('人工确认目标状态') }
  }
}

function Get-FailureContract($Step, $Channels, $Attempts, [string]$Why) {
  $code = Get-FailCode $Why
  $last = if ($Attempts.Count -gt 0) { $Attempts | Select-Object -Last 1 } else { $null }
  $ch = if ($Channels.Count -gt 0) { $Channels | Select-Object -Last 1 } else { $Step }
  [pscustomobject]@{
    code            = $code
    evidence        = [pscustomobject]@{
      op         = $Step.op
      window     = $Step.window
      target     = (Get-ChannelDesc $ch)
      attempts   = $Attempts.Count
      lastAction = $last
    }
    triedChannels   = @($Channels | ForEach-Object { Get-ChannelDesc $_ })
    nextSuggestions = @(Get-NextSuggestions $code)
  }
}

function Resolve-WindowProcessName([string]$WindowId) {
  if ($WindowId -notmatch '^w-(\d+)$') { return $null }
  if (-not ('DriveProfile.Native' -as [type])) {
    Add-Type -Namespace DriveProfile -Name Native -MemberDefinition '[System.Runtime.InteropServices.DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(System.IntPtr h, out uint pid);'
  }
  $hwnd = [IntPtr][int64]$Matches[1]
  $windowProcessId = [uint32]0
  [void][DriveProfile.Native]::GetWindowThreadProcessId($hwnd, [ref]$windowProcessId)
  if ($windowProcessId -eq 0) { return $null }
  $proc = Get-Process -Id $windowProcessId -ErrorAction SilentlyContinue
  if ($proc) { return $proc.ProcessName }
  return $null
}

# ---------------------------------------------------------------- 主循环
if (-not (Test-Path -LiteralPath $Task)) { throw "找不到任务文件：$Task" }
$job = Get-Content -LiteralPath $Task -Raw -Encoding UTF8 | ConvertFrom-Json
if (@($job.steps).Count -eq 0) { throw '任务必须包含步骤' }
$ids = @{}
foreach ($step in $job.steps) {
  if (-not $step.id -or $ids.ContainsKey([string]$step.id)) { throw '步骤 id 缺失或重复' }
  $ids[[string]$step.id] = $true
  $variants = @($step)
  foreach ($variant in @($step.via)) { if ($variant) { $variants += $variant } }
  foreach ($variant in $variants) {
    $verification = if ($variant.verify) { $variant.verify } else { $step.verify }
    if (-not $verification -or @($verification.PSObject.Properties).Count -ne 1) { throw '每个通道必须恰有一个判据，禁止静默忽略判据' }
    $knownVerifies = @('exists','gone','value','nodes','fileExists','fileCount','logContains','windowState')
    $verificationName = @($verification.PSObject.Properties | ForEach-Object { $_.Name })[0]
    if ($verificationName -notin $knownVerifies) { throw "任务含未知判据：$verificationName" }
  }
  if ($null -ne $step.retry -and ($step.retry -lt 0 -or $step.retry -gt 10)) { throw 'retry 必须在 0 到 10 之间' }
}
$budget = if ($job.budgetMs) { [int]$job.budgetMs } else { 300000 }
if ($budget -lt 1) { throw 'budgetMs 必须为正数' }

$serverOk = Ensure-Server
$t0 = [Diagnostics.Stopwatch]::StartNew()
$rows = @()
$failures = @()
$done = 0
$passed = 0

try {
  foreach ($step in $job.steps) {
    if ($t0.ElapsedMilliseconds -gt $budget) {
      $rows += [pscustomobject]@{ id = $step.id; op = $step.op; ok = $false; attempts = 0; ms = 0; why = '超出总预算，跳过' }
      $failures += [pscustomobject]@{ id = $step.id; failure = (Get-FailureContract -Step $step -Channels @() -Attempts @() -Why '超出总预算，跳过') }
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
    $script:logOffsets = @{}
    foreach ($channel in $channels) {
      if ($channel.verify.logContains) {
        $path = [string]$channel.verify.logContains.path
        if (Test-Path -LiteralPath $path -PathType Leaf) { $script:logOffsets[$path] = @{lineCount=@(Get-Content -LiteralPath $path -Encoding UTF8).Count;length=(Get-Item -LiteralPath $path).Length} } else { $script:logOffsets[$path] = @{lineCount=0;length=0} }
      }
    }
    $uncertainMutation = $false

    $ci = 0
    foreach ($ch in $channels) {
      $ci++
      if ($stepOk -or $uncertainMutation) { break }
      for ($a = 1; $a -le ($retry + 1); $a++) {
        if ($stepOk) { break }
        if ($t0.ElapsedMilliseconds -gt $budget) {
          $attempts += [pscustomobject]@{via=$ci;op=$ch.op;attempt=$a;actOk=$false;ok=$false;ms=0;why='超出总预算，停止重试';rawError=$null}
          break
        }
        $swA = [Diagnostics.Stopwatch]::StartNew()
        $why = ''
        $actOk = $false
        $r = $null
        try {
          if (-not $serverOk -and $ch.op -notin @('exec', 'wait')) { throw 'hand 服务不可用' }
          $r = Invoke-Action $ch
          $actOk = [bool]$r.ok
          if (-not $actOk) { $why = "动作失败：$($r.code)"; $rawError = $r.error } else { $rawError = $null }
        } catch {
          $why = "动作异常：$($_.Exception.Message)"
          $rawError = $null
        }

        $confirmedNotDelivered = -not $actOk -and $ch.op -in @('invoke','setvalue','click') -and $r -and $r.code -eq 'LOCATE_NOT_FOUND'
        $mustVerifyState = $actOk -or ($ch.op -in @('invoke','setvalue','click','exec') -and -not $confirmedNotDelivered)
        if ($mustVerifyState) {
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
        $attempts += [pscustomobject]@{ via = $ci; op = $ch.op; attempt = $a; actOk = $actOk; ok = $stepOk; ms = [int]$swA.ElapsedMilliseconds; why = $why; rawError = $rawError }
        if ($stepOk) { break }
        if ($ch.op -in @('invoke','setvalue','click','exec') -and -not $confirmedNotDelivered) {
          $uncertainMutation = $true
          break
        }
        Start-Sleep -Milliseconds (200 * $a)
      }
    }

    $swStep.Stop()
    $verifiedAfterDeadline = $stepOk -and ($t0.ElapsedMilliseconds -gt $budget)
    if ($verifiedAfterDeadline) {
      $stepOk = $false
      $lastAttempt = $attempts | Select-Object -Last 1
      if ($lastAttempt) { $lastAttempt.why = '超出总预算，动作状态已核实但任务超时'; $lastAttempt | Add-Member -NotePropertyName verifiedAfterDeadline -NotePropertyValue $true }
    }
    if ($stepOk) { $passed++ }
    $rows += [pscustomobject]@{
      id = $step.id; op = $step.op; ok = $stepOk; attempts = $attempts.Count
      via = $winVia; channels = $channels.Count
      ms = [int]$swStep.ElapsedMilliseconds; why = ($attempts | Select-Object -Last 1).why; verifiedAfterDeadline=$verifiedAfterDeadline
      detail = $attempts
    }
    if (-not $stepOk) {
      $failures += [pscustomobject]@{ id = $step.id; failure = (Get-FailureContract -Step $step -Channels $channels -Attempts $attempts -Why (($attempts | Select-Object -Last 1).why)) }
    }
  }
} finally {
  $t0.Stop()
  Stop-Server
}

$report = [pscustomobject]@{
  task        = $job.name
  server      = $(if ($serverOk) { 'ready' } else { 'unavailable' })
  steps       = @($job.steps).Count
  attemptedSteps = $done
  skippedSteps = @($job.steps).Count - $done
  passed      = $passed
  p_hat       = $(if (@($job.steps).Count -gt 0) { [Math]::Round($passed / @($job.steps).Count, 4) } else { 0 })
  totalMs     = [int]$t0.ElapsedMilliseconds
  budgetMs    = $budget
  msPerStep   = $(if ($done -gt 0) { [int]($t0.ElapsedMilliseconds / $done) } else { 0 })
  rows        = $rows
  failures    = $failures
}

$profileWritebacks = @()
if ($RecordProfileFailures -and $failures.Count -gt 0) {
  $groups = @{}
  foreach ($entry in $failures) {
    $step = $job.steps | Where-Object { [string]$_.id -eq [string]$entry.id } | Select-Object -First 1
    $windowId = [string]$entry.failure.evidence.window
    if (-not $windowId -and $step) { $windowId = [string]$step.window }
    if (-not $windowId -and $step -and $step.via) {
      $windowId = [string](@($step.via | Where-Object window | Select-Object -ExpandProperty window -First 1)[0])
    }
    $appKey = Resolve-WindowProcessName $windowId
    if (-not $appKey) {
      $profileWritebacks += [pscustomobject]@{status='SKIPPED_NO_LIVE_WINDOW_PROCESS';stepId=$entry.id;failureCode=$entry.failure.code}
      continue
    }
    $code = [string]$entry.failure.code
    $key = $appKey + '|' + $code
    if (-not $groups.ContainsKey($key)) { $groups[$key] = [pscustomobject]@{app=$appKey;code=$code;count=0} }
    $groups[$key].count++
  }
  $onboardScript = Join-Path $root 'onboard.ps1'
  $pwshPath = Join-Path $PSHOME 'pwsh.exe'
  foreach ($group in $groups.Values) {
    try {
      $writeOutput = & $pwshPath -NoProfile -File $onboardScript -RecordFailure -App $group.app -FailureCode $group.code -FailureCount $group.count -Json 2>&1
      $writeExit = $LASTEXITCODE
      $writeResult = (($writeOutput | Select-Object -Last 1) -join '') | ConvertFrom-Json
      $writeStatus = if ($writeExit -eq 0 -and $writeResult.status -eq 'RECORDED') { 'RECORDED' } elseif ($writeExit -eq 4 -and $writeResult.status -eq 'NO_PROFILE') { 'SKIPPED_NO_PROFILE' } else { 'WRITE_FAILED' }
      $profileWritebacks += [pscustomobject]@{status=$writeStatus;app=$group.app;failureCode=$group.code;count=$group.count;failures=$writeResult.failures;backup=$writeResult.backup;detail=$(if ($writeStatus -eq 'WRITE_FAILED') { ($writeOutput -join ' ') } else { $null })}
    } catch {
      $profileWritebacks += [pscustomobject]@{status='WRITE_FAILED';app=$group.app;failureCode=$group.code;count=$group.count;detail=$_.Exception.Message}
    }
  }
}
$report | Add-Member -NotePropertyName profileWritebacks -NotePropertyValue @($profileWritebacks) -Force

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
  if ($failures.Count -gt 0) {
    ""
    "失败契约 : $($failures.Count) 条待升级（report.failures[]，code/evidence/triedChannels/nextSuggestions）"
    $failures | ForEach-Object {
      "  [{0}] code={1}" -f $_.id, $_.failure.code
      $_.failure.nextSuggestions | ForEach-Object { "    - $_" }
    }
  }
}
