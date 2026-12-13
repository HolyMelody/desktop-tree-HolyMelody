<#
  drill_recover.ps1 — 恢复轴：任务跑到一半被人动过窗口，还能不能在 30 s 内续上。

  为什么单开一条靶子：§3 的代价模型里有一项"恢复项"，到第十七版为止只定性没测过。
  恢复不是"能不能重试"，而是"打断之后重新观测还能不能认出原来的目标"。

  打断方式取最常见的一种：窗口被最小化再还原（人切走 / 抢前台 / 系统弹窗后的典型形态）。
  判据仍然是状态：三个开关的日志里必须有各自的 True；额外记每步耗时，看恢复的代价。

  用法：pwsh -NoProfile -File bench\drill_recover.ps1 -Base E:\target-drive
#>
[CmdletBinding()]
param([string]$Base = 'E:\target-drive')

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent (Split-Path -Parent $PSCommandPath)
$drive = Join-Path $root 'scripts\drive.ps1'
$taskPath = Join-Path $Base 'drive-task-recover.json'
if (-not (Test-Path $Base)) { New-Item -ItemType Directory -Path $Base -Force | Out-Null }

$log = Join-Path $Base ('recover-' + (Get-Date -Format 'HHmmss') + '.log')
if (Test-Path $log) { Remove-Item -LiteralPath $log -Force }
$form = Start-Process pwsh -ArgumentList @('-NoProfile', '-STA', '-File', (Join-Path $root 'bench\toggle_target.ps1'), '-Log', $log) -PassThru
Start-Sleep -Milliseconds 2500
. (Join-Path $root 'bench\_win.ps1')
$wid = $null
for ($i = 0; $i -lt 12 -and -not $wid; $i++) {
  Start-Sleep -Milliseconds 300
  $wid = Find-WindowId -ProcessId $form.Id -ClassLike 'WindowsForms10'
}
if (-not $wid) { throw '找不到窗体句柄' }

$ws = Join-Path $root 'bench\window_state.ps1'
$task = [ordered]@{
  name     = 'recover: 八步任务，中间把窗口最小化三步再还原'
  budgetMs = 90000
  steps    = @(
    [ordered]@{ id = 's1-A-on'; op = 'invoke'; window = $wid; name = '选项A'; settleMs = 350
      verify = [ordered]@{ logContains = [ordered]@{ path = $log; text = '选项A=True' } }; retry = 2 },
    [ordered]@{ id = 's2-B-on'; op = 'invoke'; window = $wid; name = '选项B'; settleMs = 350
      verify = [ordered]@{ logContains = [ordered]@{ path = $log; text = '选项B=True' } }; retry = 2 },
    [ordered]@{ id = 's3-minimize'; op = 'exec'; cmd = "pwsh -NoProfile -File `"$ws`" -WindowId $wid -State minimize"
      verify = [ordered]@{ windowState = [ordered]@{ window=$wid; equals='minimized' } }; retry = 0 },
    [ordered]@{ id = 's4-C-on'; op = 'invoke'; window = $wid; name = '选项C'; settleMs = 350
      verify = [ordered]@{ logContains = [ordered]@{ path = $log; text = '选项C=True' } }; retry = 2 },
    [ordered]@{ id = 's5-A-off'; op = 'invoke'; window = $wid; name = '选项A'; settleMs = 350
      verify = [ordered]@{ logContains = [ordered]@{ path = $log; text = '选项A=False' } }; retry = 2 },
    [ordered]@{ id = 's6-restore'; op = 'exec'; cmd = "pwsh -NoProfile -File `"$ws`" -WindowId $wid -State restore"
      verify = [ordered]@{ windowState = [ordered]@{ window=$wid; equals='restored' } }; retry = 0 },
    [ordered]@{ id = 's7-B-off'; op = 'invoke'; window = $wid; name = '选项B'; settleMs = 350
      verify = [ordered]@{ logContains = [ordered]@{ path = $log; text = '选项B=False' } }; retry = 2 },
    [ordered]@{ id = 's8-C-off'; op = 'invoke'; window = $wid; name = '选项C'; settleMs = 350
      verify = [ordered]@{ logContains = [ordered]@{ path = $log; text = '选项C=False' } }; retry = 2 }
  )
}
$task | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $taskPath -Encoding UTF8
$mark = $null

try {
  & pwsh -NoProfile -File $drive -Task $taskPath -Out (Join-Path $Base 'report-recover.json')
  "report: " + (Join-Path $Base 'report-recover.json')
  "--- 收尾诊断 ---"
  $alive = Get-Process -Id $form.Id -ErrorAction SilentlyContinue
  "窗体进程存活: " + [bool]$alive
  "窗体是否可见: " + [DrillWin.Native]::IsWindowVisible([IntPtr][int64]($wid -replace '^w-', ''))
  "--- 控件日志（含时间戳，可与 s3/s6 的 exec 耗时对齐）---"
  Get-Content -LiteralPath $log -Encoding UTF8 | Where-Object { $_ -ne '' }
} finally {
  Stop-Process -Id $form.Id -Force -ErrorAction SilentlyContinue
}
