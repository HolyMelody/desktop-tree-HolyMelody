<# Repeatable negative control. It must report 0/1 and LOCATE_NOT_FOUND after 3 attempts. #>
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Base)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent (Split-Path -Parent $PSCommandPath)
$Base = [IO.Path]::GetFullPath($Base)
New-Item -ItemType Directory -Path $Base -Force | Out-Null
$log = Join-Path $Base 'neg-toggle.log'
$report = Join-Path $Base 'report-neg.json'
$cpuCounterPath=[string][char]92+'Processor(_Total)'+[char]92+'% Processor Time'
$measurements=[Collections.Generic.List[object]]::new()
function Get-CpuBefore {
  try{return @((Get-Counter -Counter $cpuCounterPath -SampleInterval 1 -MaxSamples 3 -ErrorAction Stop).CounterSamples|ForEach-Object{[math]::Round($_.CookedValue,1)})}catch{return @()}
}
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
  $cpu=Get-CpuBefore;$sw=[Diagnostics.Stopwatch]::StartNew()
  & pwsh -NoProfile -File (Join-Path $root 'scripts/drive.ps1') -Task $taskPath -Out $report | Out-Null
  $sw.Stop();$outerWall=$sw.ElapsedMilliseconds
  if ($LASTEXITCODE -ne 0) { throw "drive.ps1 exit=$LASTEXITCODE" }
  $state = Get-Content -LiteralPath $report -Raw -Encoding UTF8 | ConvertFrom-Json
  $failure = @($state.failures | Where-Object { $_.id -eq 'n1-ghost' })
  if ($state.steps -ne 1 -or $state.passed -ne 0 -or $state.p_hat -ne 0.0 -or $failure.Count -ne 1 -or $failure[0].failure.code -ne 'LOCATE_NOT_FOUND' -or $failure[0].failure.evidence.attempts -ne 3) {
    throw "负向判据不符：steps=$($state.steps), passed=$($state.passed), p_hat=$($state.p_hat), failures=$($failure.Count)"
  }
  Write-Output "NEGATIVE_CONTROL_PASS report=$report p_hat=$($state.p_hat) code=$($failure[0].failure.code) attempts=$($failure[0].failure.evidence.attempts)"
  $measurements.Add([pscustomobject]@{label='negative';cpuBeforePercent=$cpu;wallMs=$outerWall;taskMs=$state.totalMs;report=$report})
  $stateTask = [ordered]@{name='negative: restored window must not pass minimized';budgetMs=60000;steps=@(@{id='wrong-window-state';op='wait';settleMs=80;retry=0;verify=@{windowState=@{window=$wid;equals='minimized'}}})}
  $stateTaskPath = Join-Path $Base 'task-state-neg.json'
  $stateReportPath = Join-Path $Base 'report-state-neg.json'
  $stateTask | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $stateTaskPath -Encoding UTF8
  $cpu=Get-CpuBefore;$sw=[Diagnostics.Stopwatch]::StartNew()
  & pwsh -NoProfile -File (Join-Path $root 'scripts/drive.ps1') -Task $stateTaskPath -Out $stateReportPath | Out-Null
  $sw.Stop()
  $stateNegative = Get-Content -LiteralPath $stateReportPath -Raw -Encoding UTF8 | ConvertFrom-Json
  if ($stateNegative.passed -ne 0 -or $stateNegative.steps -ne 1 -or $stateNegative.failures[0].failure.code -ne 'VERIFY_FAIL') { throw '窗口状态负向对照未拒绝错误状态' }
  Write-Output 'WINDOW_STATE_NEGATIVE_PASS 0/1 VERIFY_FAIL'
  $measurements.Add([pscustomobject]@{label='state-neg';cpuBeforePercent=$cpu;wallMs=$sw.ElapsedMilliseconds;taskMs=$stateNegative.totalMs;report=$stateReportPath})
  $checks = @(
    @{name='missing-directory';verify=@{fileCount=@{dir=(Join-Path $Base 'absent');equals=0}}},
    @{name='directory-as-file';verify=@{fileExists=$Base}},
    @{name='stale-log';verify=@{logContains=@{path=$log;text='OLD_SUCCESS'}}}
  )
  Add-Content -LiteralPath $log -Value 'OLD_SUCCESS' -Encoding UTF8
  foreach ($check in $checks) {
    $p = Join-Path $Base ('task-' + $check.name + '.json')
    $r = Join-Path $Base ('report-' + $check.name + '.json')
    @{name=$check.name;steps=@(@{id=$check.name;op='wait';settleMs=1;retry=0;verify=$check.verify})} | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $p -Encoding UTF8
    $cpu=Get-CpuBefore;$sw=[Diagnostics.Stopwatch]::StartNew()
    & pwsh -NoProfile -File (Join-Path $root 'scripts/drive.ps1') -Task $p -Out $r | Out-Null
    $sw.Stop()
    $observed = Get-Content -LiteralPath $r -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($LASTEXITCODE -ne 0 -or $observed.p_hat -ne 0 -or $observed.failures[0].failure.code -ne 'VERIFY_FAIL') { throw "负向判据失守 $($check.name)" }
    $measurements.Add([pscustomobject]@{label=$check.name;cpuBeforePercent=$cpu;wallMs=$sw.ElapsedMilliseconds;taskMs=$observed.totalMs;report=$r})
  }
  $p = Join-Path $Base 'task-budget.json'
  $r = Join-Path $Base 'report-budget.json'
  @{name='budget-denominator';budgetMs=100;steps=@(@{id='first';op='wait';settleMs=200;retry=0;verify=@{fileExists=$taskPath}},@{id='skipped';op='wait';verify=@{fileExists=$taskPath}})} | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $p -Encoding UTF8
  $cpu=Get-CpuBefore;$sw=[Diagnostics.Stopwatch]::StartNew()
  & pwsh -NoProfile -File (Join-Path $root 'scripts/drive.ps1') -Task $p -Out $r | Out-Null
  $sw.Stop()
  $observed = Get-Content -LiteralPath $r -Raw -Encoding UTF8 | ConvertFrom-Json
  if ($observed.steps -ne 2 -or $observed.passed -ne 0 -or $observed.attemptedSteps -ne 1 -or $observed.skippedSteps -ne 1 -or $observed.p_hat -ne 0.0 -or @($observed.failures | Where-Object {$_.failure.code -eq 'BUDGET_EXCEEDED'}).Count -ne 2 -or -not $observed.rows[0].verifiedAfterDeadline) { throw '预算截止负向对照失守' }
  $measurements.Add([pscustomobject]@{label='budget';cpuBeforePercent=$cpu;wallMs=$sw.ElapsedMilliseconds;taskMs=$observed.totalMs;report=$r})
  $suite=[ordered]@{schemaVersion=1;timestamp=(Get-Date).ToString('o');powershell=$PSVersionTable.PSVersion.ToString();computer=$env:COMPUTERNAME;cpuCounter=$cpuCounterPath;measurements=@($measurements);scope='wallMs measures drive child start through report write; target window startup excluded for individual rows'}
  $suitePath=Join-Path $Base 'negative-suite-summary.json'
  $suite|ConvertTo-Json -Depth 8|Set-Content -LiteralPath $suitePath -Encoding UTF8
  $readback=Get-Content -LiteralPath $suitePath -Raw -Encoding UTF8|ConvertFrom-Json
  if($readback.measurements.Count -ne 6 -or @($readback.measurements|Where-Object{$_.wallMs -lt 1 -or -not $_.label}).Count -ne 0){throw 'negative suite summary readback failed'}
} finally {
  if ($form -and -not $form.HasExited) { Stop-Process -Id $form.Id -Force -ErrorAction SilentlyContinue }
}
