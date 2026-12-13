<# Exercise onboard -MarkUse backup and audit behavior against a hidden synthetic HWND and isolated profile. #>
[CmdletBinding()]
param([string]$Base)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
if (-not $Base) { $Base = Join-Path $env:TEMP ('profile-mark-use-' + (Get-Date -Format 'yyyyMMdd-HHmmss')) }
$Base = [IO.Path]::GetFullPath($Base)
if (Test-Path -LiteralPath $Base) { throw "Fixture directory already exists: $Base" }
$null = New-Item -ItemType Directory -Path $Base
$scripts = Join-Path $Base 'scripts'; $profileDir = Join-Path $Base 'notes/profiles'; $shimDir = Join-Path $Base 'appdata/npm'
New-Item -ItemType Directory -Path $scripts,$profileDir,$shimDir -Force | Out-Null
Copy-Item -LiteralPath (Join-Path $root 'scripts/onboard.ps1') -Destination (Join-Path $scripts 'onboard.ps1')
$shim = @'
[CmdletBinding()]
param([string]$Command)
[ordered]@{data=@([ordered]@{id=$env:PROFILE_SMOKE_WINDOW;app_name='synthetic-profile-target';title='synthetic-profile-target'})}|ConvertTo-Json -Depth 4 -Compress
'@
[IO.File]::WriteAllText((Join-Path $shimDir 'agent-desktop.ps1'),$shim,[Text.UTF8Encoding]::new($true))
Add-Type -AssemblyName System.Windows.Forms
Add-Type -Namespace ProfileSmoke -Name Native -MemberDefinition '[System.Runtime.InteropServices.DllImport("user32.dll", CharSet=System.Runtime.InteropServices.CharSet.Unicode)] public static extern int GetClassName(System.IntPtr h, System.Text.StringBuilder sb, int max);'
$form = [System.Windows.Forms.Form]::new()
$form.Text = 'Hidden profile fixture'
$handle = $form.Handle
if (-not $handle -or $form.Visible) { throw 'Could not create a hidden fixture HWND' }
$windowId = 'w-' + $handle.ToInt64()
$process = Get-Process -Id $PID
$appKey = $process.ProcessName
$classBuffer = [System.Text.StringBuilder]::new(256)
[void][ProfileSmoke.Native]::GetClassName($handle,$classBuffer,256)
$windowClass = $classBuffer.ToString()
$profilePath = Join-Path $profileDir ($appKey + '.json')
$profile = [ordered]@{schemaVersion=1;app=$appKey;exeVersion=$process.FileVersion;windowClass=$windowClass;profiledAt=(Get-Date).ToString('o');route=[ordered]@{channel='synthetic'};quirks=@();stats=[ordered]@{uses=5;failures=0}}
$profile | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $profilePath -Encoding UTF8
$oldAppData = $env:APPDATA; $oldWindow = $env:PROFILE_SMOKE_WINDOW
$env:APPDATA = Join-Path $Base 'appdata'; $env:PROFILE_SMOKE_WINDOW = $windowId
$pwsh = Join-Path $PSHOME 'pwsh.exe'; $onboard = Join-Path $scripts 'onboard.ps1'
try {
  $freshOutput = & $pwsh -NoProfile -File $onboard -Window $windowId -Check -Json
  $freshExit = $LASTEXITCODE
  $freshState = ($freshOutput -join '') | ConvertFrom-Json
  if ($freshExit -ne 0 -or $freshState.verdict -ne 'FRESH') { throw 'Fresh profile check readback failed' }
  $fixtureProfile = Get-Content -LiteralPath $profilePath -Raw -Encoding UTF8 | ConvertFrom-Json
  $fixtureProfile.schemaVersion = 99
  $fixtureProfile | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $profilePath -Encoding UTF8
  $staleOutput = & $pwsh -NoProfile -File $onboard -Window $windowId -Check -Json
  $staleExit = $LASTEXITCODE
  $staleState = ($staleOutput -join '') | ConvertFrom-Json
  if ($staleExit -ne 3 -or $staleState.verdict -ne 'STALE') { throw 'Stale profile check readback failed' }
  $fixtureProfile.schemaVersion = 1
  $fixtureProfile | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $profilePath -Encoding UTF8
  foreach ($run in 1..2) {
    & $pwsh -NoProfile -File $onboard -Window $windowId -MarkUse
    if ($LASTEXITCODE -ne 0) { throw "MarkUse run $run failed, exit=$LASTEXITCODE" }
  }
  $saved = Get-Content -LiteralPath $profilePath -Raw -Encoding UTF8 | ConvertFrom-Json
  $backups = @(Get-ChildItem -LiteralPath $profileDir -Filter ($appKey + '.json.bak_*') -File)
  $auditPath = Join-Path $profileDir 'audit.log'
  $audit = @(Get-Content -LiteralPath $auditPath -Encoding UTF8)
  if ($saved.stats.uses -ne 7 -or -not $saved.stats.lastUsed) { throw 'MarkUse profile state readback failed' }
  if ($backups.Count -ne 2 -or @($backups.Name | Select-Object -Unique).Count -ne 2) { throw "Expected two distinct backups, found $($backups.Count)" }
  if ($audit.Count -ne 2 -or $audit[-1] -notmatch 'mark-use uses=7 bak=') { throw 'MarkUse audit readback failed' }
  $rollbackBackup = $backups | Where-Object { (Get-Content -LiteralPath $_.FullName -Raw -Encoding UTF8 | ConvertFrom-Json).stats.uses -eq 6 } | Select-Object -First 1
  if (-not $rollbackBackup) { throw 'Backup containing the prior uses count is missing' }
  Copy-Item -LiteralPath $rollbackBackup.FullName -Destination $profilePath -Force
  $rolledBack = Get-Content -LiteralPath $profilePath -Raw -Encoding UTF8 | ConvertFrom-Json
  if ($rolledBack.stats.uses -ne 6) { throw 'Backup restore readback failed' }
  $saved | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $profilePath -Encoding UTF8
  & $pwsh -NoProfile -File $onboard -Window $windowId -MergeQuirkCode 'SYNTHETIC_QUIRK' -MergeQuirkNote 'isolated governance fixture'
  if ($LASTEXITCODE -ne 0) { throw "MergeQuirk failed, exit=$LASTEXITCODE" }
  $merged = Get-Content -LiteralPath $profilePath -Raw -Encoding UTF8 | ConvertFrom-Json
  $allBackups = @(Get-ChildItem -LiteralPath $profileDir -Filter ($appKey + '.json.bak_*') -File)
  $allAudit = @(Get-Content -LiteralPath $auditPath -Encoding UTF8)
  if ($merged.quirks.Count -ne 1 -or $merged.stats.failures -ne 1) { throw 'MergeQuirk profile readback failed' }
  if ($allBackups.Count -ne 3 -or @($allBackups.Name | Select-Object -Unique).Count -ne 3) { throw 'Expected three unique backups across MarkUse and MergeQuirk' }
  if ($allAudit.Count -ne 3 -or $allAudit[-1] -notmatch 'merge-quirk code=SYNTHETIC_QUIRK bak=') { throw 'MergeQuirk audit readback failed' }
  $mergeBackup = $allBackups | Where-Object { $candidate = Get-Content -LiteralPath $_.FullName -Raw -Encoding UTF8 | ConvertFrom-Json; $candidate.stats.uses -eq 7 -and $candidate.stats.failures -eq 0 -and @($candidate.quirks).Count -eq 0 } | Select-Object -First 1
  if (-not $mergeBackup) { throw 'Pre-MergeQuirk backup is missing' }
  Copy-Item -LiteralPath $mergeBackup.FullName -Destination $profilePath -Force
  $mergeRolledBack = Get-Content -LiteralPath $profilePath -Raw -Encoding UTF8 | ConvertFrom-Json
  if ($mergeRolledBack.stats.failures -ne 0 -or @($mergeRolledBack.quirks).Count -ne 0) { throw 'MergeQuirk backup restore readback failed' }
  $report = [ordered]@{schemaVersion=2;assertions=12;assertionsPassed=12;window=$windowId;windowVisible=$false;appKey=$appKey;freshExit=$freshExit;freshVerdict=$freshState.verdict;staleExit=$staleExit;staleVerdict=$staleState.verdict;markUseRuns=2;usesAfterRuns=$saved.stats.uses;backupCount=$allBackups.Count;distinctBackupNames=@($allBackups.Name|Select-Object -Unique).Count;auditLines=$allAudit.Count;rollbackMarkUseUses=$rolledBack.stats.uses;mergeQuirkCount=$merged.quirks.Count;mergeFailures=$merged.stats.failures;mergeRollbackFailures=$mergeRolledBack.stats.failures;mergeRollbackQuirks=@($mergeRolledBack.quirks).Count;profilePath=$profilePath;auditPath=$auditPath}
  $reportPath = Join-Path $Base 'profile-mark-use-smoke.json'
  $report | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $reportPath -Encoding UTF8
  $check = Get-Content -LiteralPath $reportPath -Raw -Encoding UTF8 | ConvertFrom-Json
  if ($check.assertions -ne 12 -or $check.assertionsPassed -ne 12 -or $check.freshExit -ne 0 -or $check.freshVerdict -ne 'FRESH' -or $check.staleExit -ne 3 -or $check.staleVerdict -ne 'STALE' -or $check.usesAfterRuns -ne 7 -or $check.backupCount -ne 3 -or $check.distinctBackupNames -ne 3 -or $check.auditLines -ne 3 -or $check.rollbackMarkUseUses -ne 6 -or $check.mergeRollbackFailures -ne 0 -or $check.mergeRollbackQuirks -ne 0) { throw 'Smoke report readback failed' }
  Write-Output "PROFILE_GOVERNANCE_PASS report=$reportPath fresh=0 stale=3 markUse=2 mergeQuirk=1 backups=3 audit=3 rollback=verified window=hidden"
} finally {
  $env:APPDATA = $oldAppData
  if ($null -eq $oldWindow) { Remove-Item Env:PROFILE_SMOKE_WINDOW -ErrorAction SilentlyContinue } else { $env:PROFILE_SMOKE_WINDOW = $oldWindow }
  $form.Dispose()
}
