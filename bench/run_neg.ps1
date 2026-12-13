<# Repeatable negative control. It must report 0/1 and LOCATE_NOT_FOUND after 3 attempts. #>
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Base)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent (Split-Path -Parent $PSCommandPath)
$Base = [IO.Path]::GetFullPath($Base)
New-Item -ItemType Directory -Path $Base -Force | Out-Null
$log = Join-Path $Base 'neg-toggle.log'
$report = Join-Path $Base 'report-neg.json'
if (Test-Path -LiteralPath $log) { Remove-Item -LiteralPath $log -Force }
$form = Start-Process pwsh -ArgumentList @('-NoProfile', '-STA', '-File', (Join-Path $root 'bench/toggle_target.ps1'), '-Log', $log) -PassThru
try {
  Start-Sleep -Milliseconds 2500
  . (Join-Path $root 'bench/_win.ps1')
  $wid = Find-WindowId -ProcessId $form.Id -ClassLike 'WindowsForms10'
  if (-not $wid) { throw '找不到负向对照窗体' }
  $task = [ordered]@{
    name = 'neg: 点一个不存在的按钮（应当失败）'
    budgetMs = 60000
    steps = @([ordered]@{
      id = 'n1-ghost'; op = 'invoke'; window = $wid; name = '不存在的按钮XYZ'; settleMs = 400
      verify = [ordered]@{ logContains = [ordered]@{ path = $log; text = 'GHOST' } }; retry = 2
    })
  }
  $taskPath = Join-Path $Base 'task-neg.json'
  $task | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $taskPath -Encoding UTF8
  & pwsh -NoProfile -File (Join-Path $root 'scripts/drive.ps1') -Task $taskPath -Out $report
  if ($LASTEXITCODE -ne 0) { throw "drive.ps1 exit=$LASTEXITCODE" }
  $state = Get-Content -LiteralPath $report -Raw -Encoding UTF8 | ConvertFrom-Json
  $failure = @($state.failures | Where-Object { $_.id -eq 'n1-ghost' })
  if ($state.steps -ne 1 -or $state.passed -ne 0 -or $state.p_hat -ne 0.0 -or $failure.Count -ne 1 -or $failure[0].failure.code -ne 'LOCATE_NOT_FOUND' -or $failure[0].failure.evidence.attempts -ne 3) {
    throw "负向判据不符：steps=$($state.steps), passed=$($state.passed), p_hat=$($state.p_hat), failures=$($failure.Count)"
  }
  Write-Output "NEGATIVE_CONTROL_PASS report=$report p_hat=$($state.p_hat) code=$($failure[0].failure.code) attempts=$($failure[0].failure.evidence.attempts)"
} finally {
  if ($form -and -not $form.HasExited) { Stop-Process -Id $form.Id -Force -ErrorAction SilentlyContinue }
}
