[CmdletBinding()]
param(
  [int]$Runs = 3,
  [int]$Steps = 20
)
$ErrorActionPreference = 'Stop'
$pwsh = Join-Path $env:LOCALAPPDATA 'Microsoft/WindowsApps/pwsh.exe'
$base = Join-Path $env:TEMP ('holy-hidden-check-' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
$base = $base + '-' + [guid]::NewGuid().ToString('N').Substring(0,6)
$null = New-Item -ItemType Directory -Path $base
$ready = Join-Path $base 'ready.json'
$target = Start-Process -FilePath $pwsh -ArgumentList @('-NoProfile','-File',(Join-Path $PSScriptRoot 'hidden_edit_target.ps1'),'-ReadyPath',$ready) -PassThru -WindowStyle Hidden
try {
  $until = (Get-Date).AddSeconds(10)
  while (!(Test-Path $ready) -and (Get-Date) -lt $until) { Start-Sleep -Milliseconds 100 }
  if (!(Test-Path $ready)) { throw 'Ready JSON was not produced' }
  $state = Get-Content -Raw $ready | ConvertFrom-Json
  Add-Type 'using System; using System.Text; using System.Runtime.InteropServices; public static class HiddenCheckNative { [DllImport("user32.dll")] public static extern bool IsWindow(IntPtr h); [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int SendMessageW(IntPtr h, int m, int w, StringBuilder s); }'
  $alive = [HiddenCheckNative]::IsWindow([IntPtr]$state.hwnd)
  if (!$alive -or $state.visible) { throw 'Hidden target state failed' }
  $py = 'C:/Users/xyh/Doubao/skills/_rivals/venv/Scripts/python.exe'
  $clock = [Diagnostics.Stopwatch]::StartNew()
  $cpuBefore = (Get-Counter '\Processor(_Total)\% Processor Time' -SampleInterval 1 -MaxSamples 1).CounterSamples.CookedValue
  & $py (Join-Path $PSScriptRoot 'bench_rivals.py') --hwnd ([string]$state.hwnd) --skip-mcp --runs $Runs | Tee-Object -FilePath (Join-Path $base 'pywinauto.json')
  if ($LASTEXITCODE -ne 0) { throw "pywinauto comparison exited $LASTEXITCODE" }
  $pipe = 'holy-hidden-' + [guid]::NewGuid().ToString('N')
  $hand = Start-Process -FilePath $pwsh -ArgumentList @('-NoProfile','-File',(Join-Path $PSScriptRoot '..\scripts\hand.ps1'),'-Serve','-PipeName',$pipe) -PassThru -WindowStyle Hidden
  try {
    $log = Join-Path $base 'hand.jsonl'
    & $pwsh -NoProfile -File (Join-Path $PSScriptRoot '..\scripts\bench-hand.ps1') -Window ('w-' + $state.hwnd) -Steps $Steps -Runs $Runs -PipeName $pipe -LogPath $log | Tee-Object -FilePath (Join-Path $base 'hand.txt')
    if ($LASTEXITCODE -ne 0) { throw "hand comparison exited $LASTEXITCODE" }
  } finally { if ($hand -and !$hand.HasExited) { Stop-Process -Id $hand.Id -Force } }
  $text = [System.Text.StringBuilder]::new(256)
  $null = [HiddenCheckNative]::SendMessageW([IntPtr]$state.editHwnd, 0x000D, 256, $text)
  $expected = "hand-$Runs-$Steps"
  if ($text.ToString() -ne $expected) { throw "Independent WM_GETTEXT readback mismatch: expected $expected, got $($text.ToString())" }
  $cpuAfter = (Get-Counter '\Processor(_Total)\% Processor Time' -SampleInterval 1 -MaxSamples 1).CounterSamples.CookedValue
  $clock.Stop()
  [pscustomobject]@{date=(Get-Date -Format 'yyyy-MM-dd HH:mm:ss zzz');pwsh=$PSVersionTable.PSVersion.ToString();runs=$Runs;stepsPerRun=$Steps;expectedAttempts=$Runs*$Steps;target=$state;hwndAlive=$alive;independentTextReadback=$text.ToString();childPid=$target.Id;wallMs=$clock.ElapsedMilliseconds;cpuBeforePct=[math]::Round($cpuBefore,1);cpuAfterPct=[math]::Round($cpuAfter,1);outputDir=$base} | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $base 'result.json') -Encoding utf8
  Get-Content -Raw (Join-Path $base 'result.json')
} finally {
  if ($target -and !$target.HasExited) { Stop-Process -Id $target.Id -Force }
}
