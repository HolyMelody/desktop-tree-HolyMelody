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
$form = [System.Windows.Forms.Form]::new()
$form.Text = 'Hidden profile fixture'
$handle = $form.Handle
if (-not $handle -or $form.Visible) { throw 'Could not create a hidden fixture HWND' }
$windowId = 'w-' + $handle.ToInt64()
$appKey = (Get-Process -Id $PID).ProcessName
$profilePath = Join-Path $profileDir ($appKey + '.json')
$profile = [ordered]@{schemaVersion=1;app=$appKey;quirks=@();stats=[ordered]@{uses=5;failures=0}}
$profile | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $profilePath -Encoding UTF8
$oldAppData = $env:APPDATA; $oldWindow = $env:PROFILE_SMOKE_WINDOW
$env:APPDATA = Join-Path $Base 'appdata'; $env:PROFILE_SMOKE_WINDOW = $windowId
$pwsh = Join-Path $PSHOME 'pwsh.exe'; $onboard = Join-Path $scripts 'onboard.ps1'
try {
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
  $report = [ordered]@{schemaVersion=1;window=$windowId;appKey=$appKey;markUseRuns=2;usesAfterRuns=$saved.stats.uses;backupCount=$backups.Count;distinctBackupNames=@($backups.Name|Select-Object -Unique).Count;auditLines=$audit.Count;rollbackUses=$rolledBack.stats.uses;profilePath=$profilePath;auditPath=$auditPath}
  $reportPath = Join-Path $Base 'profile-mark-use-smoke.json'
  $report | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $reportPath -Encoding UTF8
  $check = Get-Content -LiteralPath $reportPath -Raw -Encoding UTF8 | ConvertFrom-Json
  if ($check.usesAfterRuns -ne 7 -or $check.backupCount -ne 2 -or $check.auditLines -ne 2 -or $check.rollbackUses -ne 6) { throw 'Smoke report readback failed' }
  Write-Output "PROFILE_MARK_USE_PASS report=$reportPath runs=2 backups=2 audit=2 rollbackUses=6 window=hidden"
} finally {
  $env:APPDATA = $oldAppData
  if ($null -eq $oldWindow) { Remove-Item Env:PROFILE_SMOKE_WINDOW -ErrorAction SilentlyContinue } else { $env:PROFILE_SMOKE_WINDOW = $oldWindow }
  $form.Dispose()
}
