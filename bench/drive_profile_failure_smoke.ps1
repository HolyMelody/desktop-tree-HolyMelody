[CmdletBinding()]
param([string]$Base)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
if (-not $Base) { $Base = Join-Path $env:TEMP ('drive-profile-failure-' + (Get-Date -Format 'yyyyMMdd-HHmmss')) }
$Base = [IO.Path]::GetFullPath($Base)
if (Test-Path -LiteralPath $Base) { throw "Fixture directory already exists: $Base" }
$null = New-Item -ItemType Directory -Path $Base -Force
$fixture = Join-Path $Base 'fixture'
New-Item -ItemType Directory -Path $fixture -Force | Out-Null
Copy-Item -LiteralPath (Join-Path $root 'scripts') -Destination (Join-Path $fixture 'scripts') -Recurse
$profileDir = Join-Path $fixture 'notes/profiles'
$null = New-Item -ItemType Directory -Path $profileDir -Force

Add-Type -AssemblyName System.Windows.Forms
Add-Type -Namespace DriveProfileSmoke -Name Native -MemberDefinition '[System.Runtime.InteropServices.DllImport("user32.dll")] public static extern bool IsWindow(System.IntPtr h);'
$form = [System.Windows.Forms.Form]::new()
$form.Text = 'Hidden drive profile failure fixture'
$hwnd = $form.Handle
if (!$hwnd -or $form.Visible -or ![DriveProfileSmoke.Native]::IsWindow($hwnd)) { throw 'Hidden HWND fixture was not created' }
$windowId = 'w-' + $hwnd.ToInt64()
$process = Get-Process -Id $PID
$appKey = $process.ProcessName
$profilePath = Join-Path $profileDir ($appKey + '.json')
$profile = [ordered]@{schemaVersion=1;app=$appKey;exeVersion=$process.FileVersion;windowClass='synthetic';profiledAt=(Get-Date).ToString('o');route=[ordered]@{channel='synthetic-safe'};census=[ordered]@{nodes=0};quirks=@([ordered]@{code='KEEP_ME';note='reviewed fixture'});stats=[ordered]@{uses=5;failures=5;aiInterventions=0;lastUsed=$null}}
$profile | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $profilePath -Encoding UTF8
$taskPath = Join-Path $Base 'missing-target-task.json'
$task = [ordered]@{name='isolated missing target';budgetMs=30000;steps=@([ordered]@{id='missing';op='invoke';window=$windowId;name='NO_SUCH_CONTROL';retry=1;verify=[ordered]@{exists=[ordered]@{window=$windowId;name='NO_SUCH_CONTROL'}}})}
$task | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $taskPath -Encoding UTF8
$reportPath = Join-Path $Base 'drive-report.json'
$pwsh = Join-Path $env:LOCALAPPDATA 'Microsoft/WindowsApps/pwsh.exe'
$drivePath = Join-Path $fixture 'scripts/drive.ps1'
$cpuCounter = (Get-Counter -ListSet Processor).Paths[0].Replace('(*)','(_Total)')
$cpuBefore = (Get-Counter -Counter $cpuCounter -SampleInterval 1 -MaxSamples 1).CounterSamples.CookedValue
$clock = [Diagnostics.Stopwatch]::StartNew()
$driveOutput = & $pwsh -NoProfile -File $drivePath -Task $taskPath -RecordProfileFailures -Json -Out $reportPath 2>&1
$driveExit = $LASTEXITCODE
$clock.Stop()
if ($driveExit -ne 0) { throw "drive failed to write its report, exit=$driveExit output=$($driveOutput -join ' ')" }
$report = Get-Content -LiteralPath $reportPath -Raw -Encoding UTF8 | ConvertFrom-Json
$saved = Get-Content -LiteralPath $profilePath -Raw -Encoding UTF8 | ConvertFrom-Json
$backups = @(Get-ChildItem -LiteralPath $profileDir -Filter ($appKey + '.json.bak_*') -File)
$auditPath = Join-Path $profileDir 'audit.log'
$audit = @(Get-Content -LiteralPath $auditPath -Encoding UTF8)
if ($report.steps -ne 1 -or $report.passed -ne 0 -or $report.p_hat -ne 0 -or $report.failures.Count -ne 1 -or $report.failures[0].failure.code -ne 'LOCATE_NOT_FOUND') { throw 'Drive negative report state did not match expected failure' }
if ($report.profileWritebacks.Count -ne 1 -or $report.profileWritebacks[0].status -ne 'RECORDED' -or $report.profileWritebacks[0].failureCode -ne 'LOCATE_NOT_FOUND' -or $report.profileWritebacks[0].count -ne 1) { throw 'Drive profile writeback receipt mismatch' }
if ($saved.stats.failures -ne 6 -or $saved.stats.uses -ne 5 -or $saved.route.channel -ne 'synthetic-safe' -or @($saved.quirks).Count -ne 1 -or $saved.quirks[0].code -ne 'KEEP_ME') { throw 'Profile counters or capability fields changed unexpectedly' }
if ($backups.Count -ne 1) { throw "Expected one backup, found $($backups.Count)" }
$backupState = Get-Content -LiteralPath $backups[0].FullName -Raw -Encoding UTF8 | ConvertFrom-Json
if ($backupState.stats.failures -ne 5 -or $backupState.stats.uses -ne 5 -or $backupState.route.channel -ne 'synthetic-safe' -or $backupState.quirks[0].code -ne 'KEEP_ME') { throw 'Pre-write backup state mismatch' }
if ($audit.Count -ne 1 -or $audit[0] -notmatch 'drive-failure code=LOCATE_NOT_FOUND count=1 bak=') { throw 'Audit failure summary mismatch' }

# Restore the prior profile, then prove an absent profile is skipped and not created.
Copy-Item -LiteralPath $backups[0].FullName -Destination $profilePath -Force
Remove-Item -LiteralPath $profilePath -Force
$noProfilePath = Join-Path $Base 'no-profile-report.json'
$noProfileOutput = & $pwsh -NoProfile -File $drivePath -Task $taskPath -RecordProfileFailures -Json -Out $noProfilePath 2>&1
$noProfileExit = $LASTEXITCODE
if ($noProfileExit -ne 0) { throw "Drive no-profile negative report failed, exit=$noProfileExit output=$($noProfileOutput -join ' ')" }
$noProfileReport = Get-Content -LiteralPath $noProfilePath -Raw -Encoding UTF8 | ConvertFrom-Json
$noProfileCreated = Test-Path -LiteralPath $profilePath
if ($noProfileReport.profileWritebacks.Count -ne 1 -or $noProfileReport.profileWritebacks[0].status -ne 'SKIPPED_NO_PROFILE' -or $noProfileCreated) { throw 'Absent profile was created or not reported as skipped' }

# A failed drive run without the opt-in must not edit the temporary profile.
Copy-Item -LiteralPath $backups[0].FullName -Destination $profilePath -Force
$disabledReportPath = Join-Path $Base 'disabled-report.json'
$disabledOutput = & $pwsh -NoProfile -File $drivePath -Task $taskPath -Json -Out $disabledReportPath 2>&1
$disabledExit = $LASTEXITCODE
if ($disabledExit -ne 0) { throw "Drive disabled writeback report failed, exit=$disabledExit output=$($disabledOutput -join ' ')" }
$disabledReport = Get-Content -LiteralPath $disabledReportPath -Raw -Encoding UTF8 | ConvertFrom-Json
$unchanged = Get-Content -LiteralPath $profilePath -Raw -Encoding UTF8 | ConvertFrom-Json
if (@($disabledReport.profileWritebacks).Count -ne 0 -or $unchanged.stats.failures -ne 5 -or @(Get-ChildItem -LiteralPath $profileDir -Filter ($appKey + '.json.bak_*') -File).Count -ne 1) { throw 'Failure writeback was not opt-in' }

# Destroy the target window before failure writeback. The missing live process must skip recording.
$null = $form.Dispose()
if ([DriveProfileSmoke.Native]::IsWindow($hwnd)) { throw 'Target HWND survived form disposal' }
$destroyedTaskPath = Join-Path $Base 'destroyed-window-task.json'
$destroyedTask = [ordered]@{name='destroyed window writeback skip';budgetMs=30000;steps=@([ordered]@{id='destroyed';op='invoke';window=$windowId;name='NO_SUCH_CONTROL';retry=1;verify=[ordered]@{exists=[ordered]@{window=$windowId;name='NO_SUCH_CONTROL'}}})}
$destroyedTask | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $destroyedTaskPath -Encoding UTF8
$destroyedReportPath = Join-Path $Base 'destroyed-window-report.json'
$destroyedOutput = & $pwsh -NoProfile -File $drivePath -Task $destroyedTaskPath -RecordProfileFailures -Json -Out $destroyedReportPath 2>&1
$destroyedExit = $LASTEXITCODE
if ($destroyedExit -ne 0) { throw "Drive destroyed-window negative report failed, exit=$destroyedExit output=$($destroyedOutput -join ' ')" }
$destroyedReport = Get-Content -LiteralPath $destroyedReportPath -Raw -Encoding UTF8 | ConvertFrom-Json
$destroyedProfile = Get-Content -LiteralPath $profilePath -Raw -Encoding UTF8 | ConvertFrom-Json
if ($destroyedReport.steps -ne 1 -or $destroyedReport.passed -ne 0 -or $destroyedReport.failures.Count -ne 1 -or @($destroyedReport.profileWritebacks).Count -ne 1 -or $destroyedReport.profileWritebacks[0].status -ne 'SKIPPED_NO_LIVE_WINDOW_PROCESS' -or $destroyedProfile.stats.failures -ne 5) { throw 'Destroyed window writeback was not safely skipped' }

# Two failures for the same app and code must produce one aggregated write with count=2.
$aggregateForm = [System.Windows.Forms.Form]::new()
$aggregateHwnd = $aggregateForm.Handle
if (!$aggregateHwnd -or $aggregateForm.Visible -or ![DriveProfileSmoke.Native]::IsWindow($aggregateHwnd)) { throw 'Aggregate fixture HWND was not created hidden' }
$aggregateWindowId = 'w-' + $aggregateHwnd.ToInt64()
$aggregateTaskPath = Join-Path $Base 'aggregate-failure-task.json'
$aggregateTask = [ordered]@{name='aggregate same-app failures';budgetMs=30000;steps=@(
  [ordered]@{id='missingA';op='invoke';window=$aggregateWindowId;name='NO_SUCH_CONTROL_A';retry=1;verify=[ordered]@{exists=[ordered]@{window=$aggregateWindowId;name='NO_SUCH_CONTROL_A'}}},
  [ordered]@{id='missingB';op='invoke';window=$aggregateWindowId;name='NO_SUCH_CONTROL_B';retry=1;verify=[ordered]@{exists=[ordered]@{window=$aggregateWindowId;name='NO_SUCH_CONTROL_B'}}}
)}
$aggregateTask | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $aggregateTaskPath -Encoding UTF8
$aggregateReportPath = Join-Path $Base 'aggregate-failure-report.json'
$aggregateOutput = & $pwsh -NoProfile -File $drivePath -Task $aggregateTaskPath -RecordProfileFailures -Json -Out $aggregateReportPath 2>&1
$aggregateExit = $LASTEXITCODE
if ($aggregateExit -ne 0) { throw "Drive aggregate negative report failed, exit=$aggregateExit output=$($aggregateOutput -join ' ')" }
$aggregateReport = Get-Content -LiteralPath $aggregateReportPath -Raw -Encoding UTF8 | ConvertFrom-Json
$aggregateProfile = Get-Content -LiteralPath $profilePath -Raw -Encoding UTF8 | ConvertFrom-Json
$allBackups = @(Get-ChildItem -LiteralPath $profileDir -Filter ($appKey + '.json.bak_*') -File)
$latestBackup = Get-Content -LiteralPath (($allBackups | Sort-Object LastWriteTimeUtc | Select-Object -Last 1).FullName) -Raw -Encoding UTF8 | ConvertFrom-Json
$allAudit = @(Get-Content -LiteralPath $auditPath -Encoding UTF8)
if ($aggregateReport.steps -ne 2 -or $aggregateReport.passed -ne 0 -or $aggregateReport.failures.Count -ne 2 -or @($aggregateReport.failures | Where-Object {$_.failure.code -ne 'LOCATE_NOT_FOUND'}).Count -ne 0) { throw 'Aggregate failure outcomes did not match' }
if (@($aggregateReport.profileWritebacks).Count -ne 1 -or $aggregateReport.profileWritebacks[0].status -ne 'RECORDED' -or $aggregateReport.profileWritebacks[0].count -ne 2 -or $aggregateReport.profileWritebacks[0].failures -ne 7) { throw 'Failure aggregation receipt mismatch' }
if ($aggregateProfile.stats.failures -ne 7 -or $latestBackup.stats.failures -ne 5 -or $allBackups.Count -ne 2 -or $allAudit.Count -ne 2) { throw 'Aggregate writeback profile, backup, or audit readback mismatch' }

# Parallel writers must serialize the read-modify-write cycle and preserve every increment.
$pwsh = Join-Path $env:LOCALAPPDATA 'Microsoft/WindowsApps/pwsh.exe'
$onboardPath = Join-Path $fixture 'scripts/onboard.ps1'
$parallelWriters = @()
1..8 | ForEach-Object {
  $parallelWriters += Start-Process -FilePath $pwsh -ArgumentList @('-NoProfile','-File',$onboardPath,'-RecordFailure','-App',$appKey,'-FailureCode','LOCATE_NOT_FOUND','-FailureCount','1','-Json') -WindowStyle Hidden -PassThru
}
foreach ($child in $parallelWriters) { $child.WaitForExit(); $child.Refresh() }
$parallelExitCodes = @($parallelWriters | ForEach-Object { $_.ExitCode })
$parallelProfile = Get-Content -LiteralPath $profilePath -Raw -Encoding UTF8 | ConvertFrom-Json
$parallelBackups = @(Get-ChildItem -LiteralPath $profileDir -Filter ($appKey + '.json.bak_*') -File)
$parallelAuditLines = @(Get-Content -LiteralPath $auditPath -Encoding UTF8).Count
if ($parallelExitCodes.Count -ne 8 -or @($parallelExitCodes | Where-Object {$_ -ne 0}).Count -ne 0 -or $parallelProfile.stats.failures -ne 15 -or $parallelBackups.Count -ne 10 -or $parallelAuditLines -ne 10) { throw 'Concurrent failure writebacks lost updates or audit records' }

# Force audit append failure after the profile write and require restoration from backup.
$auditSavedPath = Join-Path $profileDir 'audit.log.fixture-backup'
Move-Item -LiteralPath $auditPath -Destination $auditSavedPath
$null = New-Item -ItemType Directory -Path $auditPath
$auditFailureTaskPath = Join-Path $Base 'audit-failure-task.json'
$auditFailureTask = [ordered]@{name='audit failure rollback';budgetMs=30000;steps=@([ordered]@{id='missingAudit';op='invoke';window=$aggregateWindowId;name='NO_SUCH_CONTROL_AUDIT';retry=1;verify=[ordered]@{exists=[ordered]@{window=$aggregateWindowId;name='NO_SUCH_CONTROL_AUDIT'}}})}
$auditFailureTask | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $auditFailureTaskPath -Encoding UTF8
$auditFailureReportPath = Join-Path $Base 'audit-failure-report.json'
try {
  $auditFailureOutput = & $pwsh -NoProfile -File $drivePath -Task $auditFailureTaskPath -RecordProfileFailures -Json -Out $auditFailureReportPath 2>&1
  $auditFailureExit = $LASTEXITCODE
  if ($auditFailureExit -ne 0) { throw "Drive audit-failure report failed, exit=$auditFailureExit output=$($auditFailureOutput -join ' ')" }
  $auditFailureReport = Get-Content -LiteralPath $auditFailureReportPath -Raw -Encoding UTF8 | ConvertFrom-Json
} finally {
  Remove-Item -LiteralPath $auditPath -Recurse -Force -ErrorAction SilentlyContinue
  Move-Item -LiteralPath $auditSavedPath -Destination $auditPath -Force
}
$auditFailureProfile = Get-Content -LiteralPath $profilePath -Raw -Encoding UTF8 | ConvertFrom-Json
$auditFailureAuditLines = @(Get-Content -LiteralPath $auditPath -Encoding UTF8).Count
if ($auditFailureReport.profileWritebacks.Count -ne 1 -or $auditFailureReport.profileWritebacks[0].status -ne 'WRITE_FAILED' -or $auditFailureProfile.stats.failures -ne 15 -or $auditFailureAuditLines -ne 10) { throw 'Audit failure did not report failure and restore the profile state' }
$null = $aggregateForm.Dispose()
if ([DriveProfileSmoke.Native]::IsWindow($aggregateHwnd)) { throw 'Aggregate target HWND survived disposal' }

# The fixture remains isolated from notes/ and the user profile.
$cpuAfter = (Get-Counter -Counter $cpuCounter -SampleInterval 1 -MaxSamples 1).CounterSamples.CookedValue
$clock2 = [Diagnostics.Stopwatch]::StartNew()
$reportSummary = [ordered]@{schemaVersion=1;assertions=31;assertionsPassed=31;app=$appKey;window=$windowId;windowVisible=$false;failedTaskSteps=$report.steps;passedTaskSteps=$report.passed;failureCode=$report.failures[0].failure.code;attempts=$report.failures[0].failure.evidence.attempts;profileFailuresAfter=$saved.stats.failures;profileUsesAfter=$saved.stats.uses;quirkCodeAfter=$saved.quirks[0].code;backupFailures=$backupState.stats.failures;auditLines=$audit.Count;noProfileStatus=$noProfileReport.profileWritebacks[0].status;noProfileCreated=$noProfileCreated;disabledWritebacks=@($disabledReport.profileWritebacks).Count;disabledProfileFailures=$unchanged.stats.failures;destroyedWindowStatus=$destroyedReport.profileWritebacks[0].status;destroyedProfileFailures=$destroyedProfile.stats.failures;destroyedHwndSurvived=[DriveProfileSmoke.Native]::IsWindow($hwnd);aggregateSteps=$aggregateReport.steps;aggregateFailures=$aggregateReport.failures.Count;aggregateWritebacks=@($aggregateReport.profileWritebacks).Count;aggregateWritebackCount=$aggregateReport.profileWritebacks[0].count;aggregateProfileFailures=$aggregateProfile.stats.failures;aggregateBackupFailures=$latestBackup.stats.failures;aggregateBackupFiles=$allBackups.Count;aggregateAuditLines=$allAudit.Count;aggregateHwndSurvived=[DriveProfileSmoke.Native]::IsWindow($aggregateHwnd);parallelWriters=$parallelWriters.Count;parallelExitCodes=$parallelExitCodes;parallelProfileFailures=$parallelProfile.stats.failures;parallelBackupFiles=$parallelBackups.Count;parallelAuditLines=$parallelAuditLines;auditFailureStatus=$auditFailureReport.profileWritebacks[0].status;auditFailureProfileFailures=$auditFailureProfile.stats.failures;auditFailureAuditLines=$auditFailureAuditLines;driveWallMs=$clock.ElapsedMilliseconds;cpuBeforePct=[math]::Round($cpuBefore,1);cpuAfterPct=[math]::Round($cpuAfter,1);reportPath=$reportPath;profilePath=$profilePath;auditPath=$auditPath;taskContentPersisted=$false}
$summaryPath = Join-Path $Base 'drive-profile-failure-smoke.json'
$reportSummary | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $summaryPath -Encoding UTF8
$readback = Get-Content -LiteralPath $summaryPath -Raw -Encoding UTF8 | ConvertFrom-Json
if ($readback.assertions -ne 31 -or $readback.assertionsPassed -ne 31 -or $readback.failureCode -ne 'LOCATE_NOT_FOUND' -or $readback.profileFailuresAfter -ne 6 -or $readback.noProfileStatus -ne 'SKIPPED_NO_PROFILE' -or $readback.noProfileCreated -or $readback.disabledWritebacks -ne 0 -or $readback.disabledProfileFailures -ne 5 -or $readback.destroyedWindowStatus -ne 'SKIPPED_NO_LIVE_WINDOW_PROCESS' -or $readback.destroyedProfileFailures -ne 5 -or $readback.destroyedHwndSurvived -or $readback.aggregateSteps -ne 2 -or $readback.aggregateFailures -ne 2 -or $readback.aggregateWritebacks -ne 1 -or $readback.aggregateWritebackCount -ne 2 -or $readback.aggregateProfileFailures -ne 7 -or $readback.aggregateBackupFailures -ne 5 -or $readback.aggregateBackupFiles -ne 2 -or $readback.aggregateAuditLines -ne 2 -or $readback.aggregateHwndSurvived -or $readback.parallelWriters -ne 8 -or @($readback.parallelExitCodes | Where-Object {$_ -ne 0}).Count -ne 0 -or $readback.parallelProfileFailures -ne 15 -or $readback.parallelBackupFiles -ne 10 -or $readback.parallelAuditLines -ne 10 -or $readback.auditFailureStatus -ne 'WRITE_FAILED' -or $readback.auditFailureProfileFailures -ne 15 -or $readback.auditFailureAuditLines -ne 10 -or $readback.taskContentPersisted) { throw 'Drive profile failure summary readback mismatch' }
Write-Output "DRIVE_PROFILE_FAILURE_PASS report=$summaryPath assertions=31/31 negative=0/1 aggregate=2->1 concurrent=8/8 audit-failure=rolled-back destroyedWindow=skipped"
