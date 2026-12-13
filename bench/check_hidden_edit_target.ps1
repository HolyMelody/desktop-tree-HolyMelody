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
$cleanupState = [ordered]@{}
$ready = Join-Path $base 'ready.json'
$target = Start-Process -FilePath $pwsh -ArgumentList @('-NoProfile','-File',(Join-Path $PSScriptRoot 'hidden_edit_target.ps1'),'-ReadyPath',$ready) -PassThru -WindowStyle Hidden
function Read-TargetText([int64]$Handle) {
  $buffer = [System.Text.StringBuilder]::new(256)
  $null = [HiddenCheckNative]::SendMessageW([IntPtr]$Handle, 0x000D, 256, $buffer)
  return $buffer.ToString()
}
function Invoke-HandcRequest([string]$Executable, [string]$Pipe, [hashtable]$Request) {
  $json = $Request | ConvertTo-Json -Compress -Depth 5
  $timer = [Diagnostics.Stopwatch]::StartNew()
  $lines = & $Executable --pipe $Pipe --json $json 2>&1
  $exit = $LASTEXITCODE
  $timer.Stop()
  if ($exit -ne 0) { throw "handc exited $exit for op=$($Request.op): $($lines -join ' ')" }
  $reply = ($lines -join '') | ConvertFrom-Json
  return [pscustomobject]@{reply=$reply;elapsedMs=$timer.ElapsedMilliseconds;request=$Request}
}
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
    $handReadback = Read-TargetText $state.editHwnd
    $handExpected = "hand-$Runs-$Steps"
    if ($handReadback -ne $handExpected) { throw "Independent hand readback mismatch: expected $handExpected, got $handReadback" }

    $handc = Join-Path $PSScriptRoot '..\native\handc\target\release\handc.exe'
    if (!(Test-Path -LiteralPath $handc)) { throw 'handc.exe is not built. Run cargo build --release in native/handc first.' }
    $wid = 'w-' + $state.hwnd
    $nativeCalls = [Collections.Generic.List[object]]::new()
    $nativeCalls.Add((Invoke-HandcRequest $handc $pipe @{op='dump';window=$wid;max=600;patterns=$false}))
    if (!$nativeCalls[0].reply.ok) { throw "handc dump failed: $($nativeCalls[0].reply.code)" }
    $nativeCalls.Add((Invoke-HandcRequest $handc $pipe @{op='find';class='Edit'}))
    if (!$nativeCalls[1].reply.ok) { throw "handc find failed: $($nativeCalls[1].reply.code)" }
    $ref = [int]$nativeCalls[1].reply.ref
    $nativeCalls.Add((Invoke-HandcRequest $handc $pipe @{op='setvalue';ref=$ref;value='native-final'}))
    if (!$nativeCalls[2].reply.ok) { throw "handc setvalue failed: $($nativeCalls[2].reply.code)" }
    $nativeCalls.Add((Invoke-HandcRequest $handc $pipe @{op='get';ref=$ref}))
    if (!$nativeCalls[3].reply.ok -or $nativeCalls[3].reply.value -ne 'native-final') { throw 'handc get readback mismatch' }
    if ((Read-TargetText $state.editHwnd) -ne 'native-final') { throw 'Independent handc HWND readback mismatch' }
    $nativeCalls | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $base 'handc.json') -Encoding utf8
  } finally {
    if ($hand -and !$hand.HasExited) { Stop-Process -Id $hand.Id -Force }
    if ($hand) {
      $null = $hand.WaitForExit(5000)
      $hand.Refresh()
      $cleanupState.handServiceExited = $hand.HasExited
      if (!$hand.HasExited) { throw 'hand service process survived cleanup' }
    }
  }
  $text = Read-TargetText $state.editHwnd
  if ($text -ne 'native-final') { throw "Independent WM_GETTEXT readback mismatch: expected native-final, got $text" }
  $cpuAfter = (Get-Counter '\Processor(_Total)\% Processor Time' -SampleInterval 1 -MaxSamples 1).CounterSamples.CookedValue
  $clock.Stop()
  [pscustomobject]@{date=(Get-Date -Format 'yyyy-MM-dd HH:mm:ss zzz');pwsh=$PSVersionTable.PSVersion.ToString();runs=$Runs;stepsPerRun=$Steps;expectedAttempts=$Runs*$Steps;target=$state;hwndAlive=$alive;handIndependentReadback=$handReadback;handcIndependentReadback=$text;handcCalls=$nativeCalls.Count;handcCallMilliseconds=@($nativeCalls | ForEach-Object elapsedMs);childPid=$target.Id;wallMs=$clock.ElapsedMilliseconds;cpuBeforePct=[math]::Round($cpuBefore,1);cpuAfterPct=[math]::Round($cpuAfter,1);outputDir=$base} | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $base 'result.json') -Encoding utf8
  Get-Content -Raw (Join-Path $base 'result.json')
} finally {
  if ($target -and !$target.HasExited) { Stop-Process -Id $target.Id -Force }
  if ($target) {
    $null = $target.WaitForExit(5000)
    $target.Refresh()
    $cleanupState.targetProcessExited = $target.HasExited
    if (!$target.HasExited) { throw 'hidden target process survived cleanup' }
  }
  if ((Test-Path -LiteralPath $ready) -and ('HiddenCheckNative' -as [type])) {
    $cleanupState.targetHwndSurvived = [HiddenCheckNative]::IsWindow([IntPtr]$state.hwnd)
    if ($cleanupState.targetHwndSurvived) { throw 'hidden target HWND survived process cleanup' }
  }
  if (Test-Path -LiteralPath $base) {
    $cleanupState | ConvertTo-Json -Compress | Set-Content -LiteralPath (Join-Path $base 'cleanup.json') -Encoding utf8
  }
}
