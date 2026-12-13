<#
  bench_cpu.ps1 —— 量"一步"的 CPU 时间，判据先校验成功步数。

  为什么另写一个：此前直接读 5 次 CPU 百分比，得到 46.9 / 146.9 / 150.8 / 0 / 0 ms。
  后两次 0 是因为连接失败、一步都没跑成，却照样被计入——那不是"CPU 很省"，是没测到。
  这里改成：每一轮先数响应里 ok:true 的条数，等于预期步数才采信这一轮的 CPU。

  用法：
    pwsh -NoProfile -File bench_cpu.ps1 -Window w-348456106 -Name 关闭 -Rounds 5 -Steps 20

  输出一行 JSON：每轮 {round, steps, okCount, wallMs, cpuMs, cpuMsPerStep, wallMsPerStep, ms[]}
  cpuMs 是**服务端进程**的 TotalProcessorTime 增量（跨核累加），不含客户端 handc。
#>
[CmdletBinding()]
param(
  [string]$Window,
  [string]$Name = '关闭',
  [string]$Request,          # 直接给一条请求 JSON；给了就不按 -Window/-Name 拼 locate
  [int]$Rounds = 5,
  [int]$Steps = 20,
  [string]$PipeName = 'benchcpu'
)

$ErrorActionPreference = 'Stop'
if (-not $Request -and -not $Window) { throw '需要 -Window（拼 locate）或 -Request（自定义请求）' }
$here = Split-Path -Parent $PSCommandPath
$root = Split-Path -Parent $here
$hand = Join-Path $root 'scripts\hand.ps1'
$handc = Join-Path $root 'native\handc\target\release\handc.exe'
if (-not (Test-Path $handc)) { throw "缺 handc.exe：$handc（先 cargo build --release）" }

$pwshExe = (Get-Command pwsh).Source
$proc = Start-Process -FilePath $pwshExe -ArgumentList @('-NoProfile', '-File', $hand, '-Serve', '-PipeName', $PipeName) -PassThru -WindowStyle Hidden
$pipePath = "\\.\pipe\$PipeName"
$t0 = [Diagnostics.Stopwatch]::StartNew()
while (-not (Test-Path $pipePath)) {
  if ($t0.Elapsed.TotalSeconds -gt 40) { throw "服务端 40 s 未就绪（pipe=$PipeName）" }
  Start-Sleep -Milliseconds 50
}
$readyMs = [int]$t0.ElapsedMilliseconds

# 预热：第一个请求要付 JSON 序列化模块的加载费，不计入任何一轮。
# 管道刚出现时可能还不可连（ERROR_PIPE_BUSY），所以这里必须重试并确认 ping 成功，
# 否则后面每一轮都会在"连不上"里空转，CPU 数字却照样被采信（这正是旧读数的病因）。
$primed = $false
for ($i = 0; $i -lt 40; $i++) {
  $p = & $handc --pipe $PipeName --json '{"op":"ping"}' 2>&1
  if ($LASTEXITCODE -eq 0 -and "$p" -match '"ok":true') { $primed = $true; break }
  Start-Sleep -Milliseconds 100
}
if (-not $primed) { throw "ping 预热失败（pipe=$PipeName）：$p" }

$steps_lines = if ($Request) {
  1..$Steps | ForEach-Object { $Request }
} else {
  1..$Steps | ForEach-Object { "{`"op`":`"locate`",`"window`":`"$Window`",`"name`":`"$Name`"}" }
}

$rows = @()
for ($i = 1; $i -le $Rounds; $i++) {
  $proc.Refresh()
  $c0 = $proc.TotalProcessorTime
  $sw = [Diagnostics.Stopwatch]::StartNew()
  $out = $steps_lines | & $handc --pipe $PipeName --batch 2>&1
  $sw.Stop()
  $proc.Refresh()
  $cpuMs = ($proc.TotalProcessorTime - $c0).TotalMilliseconds
  $lines = @($out | Where-Object { $_ -match '^\s*\{' })
  $ok = @($lines | Where-Object { $_ -match '"ok":true' }).Count
  $ms = @($lines | ForEach-Object { try { ([string]$_ | ConvertFrom-Json).ms } catch { $null } } | Where-Object { $null -ne $_ })
  $med = if ($ms.Count) { ($ms | Sort-Object)[[int][Math]::Floor($ms.Count / 2)] } else { $null }
  $rows += [pscustomobject]@{
    round         = $i
    steps         = $Steps
    replies       = $lines.Count
    okCount       = $ok
    wallMs        = [int]$sw.ElapsedMilliseconds
    cpuMs         = [int][Math]::Round($cpuMs)
    cpuMsPerStep  = if ($ok -eq $Steps) { [Math]::Round($cpuMs / $Steps, 2) } else { $null }
    wallMsPerStep = [Math]::Round($sw.Elapsed.TotalMilliseconds / [Math]::Max(1, $ok), 2)
    stepMedianMs  = $med
  }
}

$null = & $handc --pipe $PipeName --json '{"op":"shutdown"}'
Start-Sleep -Milliseconds 300
try { if (-not $proc.HasExited) { $proc.Kill() } } catch { }

$valid = @($rows | Where-Object { $_.okCount -eq $Steps })
$agg = if ($valid.Count) {
  $cpus = $valid | ForEach-Object { $_.cpuMsPerStep } | Sort-Object
  [pscustomobject]@{
    validRounds   = $valid.Count
    cpuPerStepMed = $cpus[[int][Math]::Floor($cpus.Count / 2)]
    cpuPerStepMin = $cpus[0]
    cpuPerStepMax = $cpus[-1]
  }
} else { [pscustomobject]@{ validRounds = 0 } }

[pscustomobject]@{ window = $Window; name = $Name; steps = $Steps; readyMs = $readyMs; rows = $rows; agg = $agg } | ConvertTo-Json -Depth 5