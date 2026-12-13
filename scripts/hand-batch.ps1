# hand-batch.ps1 —— 一次解释器启动，跑 K 步。
#
# 为什么需要它：
#   hand.ps1 的一次性客户端每步都要新起一个 pwsh（本机 2.2–2.6 s），引擎本身只占 10–30 ms。
#   真正落到"每步"的调用方（agent 的 tool call、批处理脚本）往往没法常驻，于是有了这条折中：
#   一次进程、一条连接、连发 K 条 JSON，把解释器启动摊成 K 分之一。
#
# 用法：
#   pwsh -NoProfile -File hand-batch.ps1 -OpsFile ops.json          # JSON 数组，每个元素是一个请求
#   pwsh -NoProfile -File hand-batch.ps1 -Window w-123 -Repeat 20 -Op locate -Name '关闭'
#   选项：-PipeName / -ConnectTimeoutMs / -Warmup（先在进程里预热 JSON，默认开）/ -Quiet
#
# 输出：末行是汇总 JSON（含每步 ms、总耗时、成功率），前面的行是每一步的原文回包（-Quiet 可关）。

[CmdletBinding()]
param(
  [string]$OpsFile,
  [string]$Window,
  [ValidateSet('ping','windows','dump','find','locate','invoke','setvalue','get','shutdown')]
  [string]$Op = 'ping',
  [string]$Name,
  [string]$Ref,
  [string]$Value,
  [string]$Type,
  [string]$Class,
  [int]$Max = 600,
  [int]$Repeat = 1,
  [string]$PipeName = 'desktop-tree-hand',
  [int]$ConnectTimeoutMs = 2000,
  [switch]$Warmup,
  [switch]$Quiet
)

$ErrorActionPreference = 'Stop'

# 默认预热：首帧 ConvertFrom-Json 会连带加载 Utility 模块（约 1 s），
# 不预热会把这一笔算到第一步头上。实测这 1 s 与业务无关。
if ($Warmup -or $PSBoundParameters.ContainsKey('Warmup') -eq $false) {
  $null = '{"op":"ping","window":null,"ref":-1,"max":10}' | ConvertFrom-Json
  $null = ([pscustomobject]@{ ok = $true }) | ConvertTo-Json -Compress
}

# ---- 组装请求列表 ----
$ops = @()
if ($OpsFile) {
  if (-not (Test-Path -LiteralPath $OpsFile)) { throw "找不到 OpsFile: $OpsFile" }
  $raw = Get-Content -LiteralPath $OpsFile -Raw -Encoding UTF8 | ConvertFrom-Json
  $ops = @($raw)
} else {
  for ($i = 0; $i -lt [Math]::Max(1, $Repeat); $i++) {
    $ops += [pscustomobject]@{ op = $Op; window = $Window; name = $Name; ref = $Ref; value = $Value; type = $Type; class = $Class; max = $Max }
  }
}
if ($ops.Count -eq 0) { throw '没有请求可发' }

# ---- 连接（只连一次） ----
$t0 = Get-Date
$client = New-Object System.IO.Pipes.NamedPipeClientStream('.', $PipeName, [System.IO.Pipes.PipeDirection]::InOut)
try { $client.Connect($ConnectTimeoutMs) } catch {
  Write-Error "连不上 hand 服务（pipe=$PipeName）。先运行：pwsh -NoProfile -File hand.ps1 -Serve"
  exit 2
}
$connectedMs = [int]((Get-Date) - $t0).TotalMilliseconds

$w = New-Object System.IO.StreamWriter($client, (New-Object System.Text.UTF8Encoding($false)))
$r = New-Object System.IO.StreamReader($client, [System.Text.Encoding]::UTF8)
$w.AutoFlush = $true

$marks = New-Object System.Collections.Generic.List[object]
$okCount = 0
foreach ($req in $ops) {
  $line = ($req | ConvertTo-Json -Compress)
  $s = Get-Date
  $w.WriteLine($line)
  $reply = $r.ReadLine()
  $ms = [int]((Get-Date) - $s).TotalMilliseconds
  $ok = $false
  try { $ok = ([bool](($reply | ConvertFrom-Json).ok)) } catch { $ok = $false }
  if ($ok) { $okCount++ }
  $marks.Add([pscustomobject]@{ i = $marks.Count; ms = $ms; ok = $ok; reply = $reply })
  if (-not $Quiet) { $reply }
}

$w.Dispose(); $r.Dispose(); $client.Dispose()

$all = @($marks | ForEach-Object { $_.ms })
$sorted = @($all | Sort-Object)
$median = if ($sorted.Count % 2 -eq 1) { $sorted[[int](($sorted.Count - 1) / 2)] } else { [int](($sorted[$sorted.Count / 2 - 1] + $sorted[$sorted.Count / 2]) / 2) }
$totalMs = [int]($all | Measure-Object -Sum).Sum

[pscustomobject]@{
  ok        = ($okCount -eq $marks.Count)
  steps     = $marks.Count
  okCount   = $okCount
  connectMs = $connectedMs
  totalMs   = $totalMs
  medianMs  = $median
  p95Ms     = $sorted[[Math]::Min($sorted.Count - 1, [int][Math]::Floor($sorted.Count * 0.95))]
  minMs     = $sorted[0]
  maxMs     = $sorted[-1]
  perStepMs = [int]($totalMs / $marks.Count)
} | ConvertTo-Json -Compress