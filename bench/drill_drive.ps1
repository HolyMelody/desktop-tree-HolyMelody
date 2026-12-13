<#
  drill_drive.ps1 — 给 drive.ps1 造两个"整件事"的任务，验它能不能自己判完成。

  两个靶子分别代表两类任务：
    files：纯文件任务（造 50 文件靶场 → 归档 → 核对分类 → 再跑一遍核对幂等）
    ui   ：界面任务（原生 WinForms 三个 CheckBox，真值取控件自写日志）

  判据一律落在"可读的状态"上，不看动作返回值。
  用法：
    pwsh -NoProfile -File bench\drill_drive.ps1 -Mode files -Base E:\target-drive
    pwsh -NoProfile -File bench\drill_drive.ps1 -Mode ui -Base E:\target-drive
#>
[CmdletBinding()]
param(
  [ValidateSet('files', 'ui')][string]$Mode = 'files',
  [string]$Base = 'E:\target-drive'
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent (Split-Path -Parent $PSCommandPath)
$drive = Join-Path $root 'scripts\drive.ps1'
$taskPath = Join-Path $env:TEMP ("drive-task-" + $Mode + ".json")

if (-not (Test-Path $Base)) { New-Item -ItemType Directory -Path $Base -Force | Out-Null }

if ($Mode -eq 'files') {
  $inbox = Join-Path $Base 'inbox'
  $arc = Join-Path $inbox '归档'
  if (Test-Path $inbox) { Remove-Item -LiteralPath $inbox -Recurse -Force }
  & pwsh -NoProfile -File (Join-Path $root 'bench\make_drill.ps1') -Path $inbox -Force | Out-Null

  $task = [ordered]@{
    name     = 'files: 归档 50 文件并核对'
    budgetMs = 120000
    steps    = @(
      [ordered]@{ id = 's1-archive'; op = 'exec'; cmd = "pwsh -NoProfile -File `"$root\scripts\archive.ps1`" -Root `"$inbox`" -Out `"$arc`""
        verify = [ordered]@{ fileExists = (Join-Path $arc 'manifest.json') }; retry = 0 },
      [ordered]@{ id = 's2-doc-bucket'; op = 'wait'; settleMs = 200
        verify = [ordered]@{ fileCount = [ordered]@{ dir = (Join-Path $arc '文档'); equals = 15 } }; retry = 1 },
      [ordered]@{ id = 's3-empty'; op = 'wait'; settleMs = 200
        verify = [ordered]@{ fileCount = [ordered]@{ dir = (Join-Path $arc '其他\_空文件'); equals = 3 } }; retry = 1 },
      [ordered]@{ id = 's4-rerun'; op = 'exec'; cmd = "pwsh -NoProfile -File `"$root\scripts\archive.ps1`" -Root `"$inbox`" -Out `"$arc`""
        verify = [ordered]@{ fileCount = [ordered]@{ dir = (Join-Path $arc '文档'); equals = 15 } }; retry = 0 }
    )
  }
  $task | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $taskPath -Encoding UTF8
  & pwsh -NoProfile -File $drive -Task $taskPath -Out (Join-Path $Base 'report-files.json')
  "report: " + (Join-Path $Base 'report-files.json')
  exit
}

# ---------------- ui：原生 CheckBox 三个，真值取控件自写日志 ----------------
$log = Join-Path $Base 'ui-toggle.log'
if (Test-Path $log) { Remove-Item -LiteralPath $log -Force }
$form = Start-Process pwsh -ArgumentList @('-NoProfile', '-STA', '-File', (Join-Path $root 'bench\toggle_target.ps1'), '-Log', $log) -PassThru
Start-Sleep -Milliseconds 2500
. (Join-Path $root 'bench\_win.ps1')
$wid = Find-WindowId -ProcessId $form.Id -ClassLike 'WindowsForms10'
if (-not $wid) { throw '找不到窗体句柄' }

$task = [ordered]@{
  name     = 'ui: 三个开关逐个切换并核对'
  budgetMs = 90000
  steps    = @(
    [ordered]@{ id = 's1-A'; op = 'invoke'; window = $wid; name = '选项A'; settleMs = 400
      verify = [ordered]@{ logContains = [ordered]@{ path = $log; text = '选项A=True' } }; retry = 2 },
    [ordered]@{ id = 's2-B'; op = 'invoke'; window = $wid; name = '选项B'; settleMs = 400
      verify = [ordered]@{ logContains = [ordered]@{ path = $log; text = '选项B=True' } }; retry = 2 },
    [ordered]@{ id = 's3-C'; op = 'invoke'; window = $wid; name = '选项C'; settleMs = 400
      verify = [ordered]@{ logContains = [ordered]@{ path = $log; text = '选项C=True' } }; retry = 2 }
  )
}
$task | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $taskPath -Encoding UTF8
try {
  & pwsh -NoProfile -File $drive -Task $taskPath -Out (Join-Path $Base 'report-ui.json')
  "report: " + (Join-Path $Base 'report-ui.json')
} finally {
  Stop-Process -Id $form.Id -Force -ErrorAction SilentlyContinue
}