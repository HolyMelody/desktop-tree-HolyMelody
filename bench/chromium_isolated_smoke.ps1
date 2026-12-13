[CmdletBinding()]
param([switch]$AllowVisibleWindow)
$ErrorActionPreference = 'Stop'
$pwsh = Join-Path $env:LOCALAPPDATA 'Microsoft/WindowsApps/pwsh.exe'
$edge = 'C:/Program Files (x86)/Microsoft/Edge/Application/msedge.exe'
$handc = Join-Path $PSScriptRoot '..\native\handc\target\release\handc.exe'
if (!(Test-Path -LiteralPath $edge)) { throw "Edge executable missing: $edge" }
if (!(Test-Path -LiteralPath $handc)) { throw 'handc.exe is not built. Run cargo build --release in native/handc first.' }
if (!$AllowVisibleWindow) { throw 'This experiment creates a visible isolated Edge window and may affect foreground focus. Pass -AllowVisibleWindow only in a session where that UI impact is acceptable.' }

$base = Join-Path $env:TEMP ('desktop-tree-chromium-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0,6))
$browserProfilePath = Join-Path $base 'profile'
$ready = Join-Path $base 'ready.json'
$pipe = 'holy-chromium-' + [guid]::NewGuid().ToString('N')
$null = New-Item -ItemType Directory -Path $browserProfilePath -Force
$token = [guid]::NewGuid().ToString('N').Substring(0,8)
$beforeTitle = "BEFORE_$token"
$clickedTitle = "CLICKED_$token"
$html = @"
<!doctype html><meta charset="utf-8"><title>$beforeTitle</title>
<button id="target">HolyMelody Test Button</button>
<script>document.querySelector('#target').addEventListener('click',()=>{document.title='$clickedTitle'; document.querySelector('#target').textContent='Clicked'})</script>
"@
$page = Join-Path $base 'target.html'
[IO.File]::WriteAllText($page,$html,[Text.UTF8Encoding]::new($false))

Add-Type @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;
public static class ChromiumSmokeNative {
  public delegate bool EnumWindowsProc(IntPtr hwnd, IntPtr lparam);
  public sealed class WindowRow { public long hwnd; public int pid; public string title; public bool visible; }
  [StructLayout(LayoutKind.Sequential)] public struct Point { public int X; public int Y; }
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumWindowsProc callback, IntPtr lparam);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hwnd, out uint pid);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr hwnd, StringBuilder text, int count);
  [DllImport("user32.dll")] public static extern bool IsWindow(IntPtr hwnd);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hwnd);
  [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll")] public static extern bool GetCursorPos(out Point point);
  public static WindowRow[] Windows() {
    var rows = new List<WindowRow>();
    EnumWindows((hwnd, lp) => {
      uint pid; GetWindowThreadProcessId(hwnd, out pid);
      var title = new StringBuilder(512); GetWindowTextW(hwnd, title, title.Capacity);
      rows.Add(new WindowRow { hwnd=hwnd.ToInt64(), pid=(int)pid, title=title.ToString(), visible=IsWindowVisible(hwnd) });
      return true;
    }, IntPtr.Zero);
    return rows.ToArray();
  }
  public static string Text(long hwnd) { var b = new StringBuilder(512); GetWindowTextW(new IntPtr(hwnd), b, b.Capacity); return b.ToString(); }
  public static Point Cursor() { Point p; GetCursorPos(out p); return p; }
}
'@

function Invoke-Handc([hashtable]$Request) {
  $json = $Request | ConvertTo-Json -Compress -Depth 5
  $sw = [Diagnostics.Stopwatch]::StartNew()
  for ($attempt = 1; $attempt -le 20; $attempt++) {
    $lines = & $handc --pipe $pipe --json $json 2>&1
    $exit = $LASTEXITCODE
    if ($exit -eq 0) { break }
    if ($exit -ne 2 -or $attempt -eq 20) { throw "handc exited $exit for op=$($Request.op): $($lines -join ' ')" }
    Start-Sleep -Milliseconds 50
  }
  $sw.Stop()
  return [pscustomobject]@{reply=(($lines -join '') | ConvertFrom-Json);elapsedMs=$sw.ElapsedMilliseconds;connectAttempts=$attempt}
}

$browser = $null
$server = $null
$hwnd = [int64]0
$failure = $null
$cpuPath = (Get-Counter -ListSet Processor).Paths[0].Replace('(*)','(_Total)')
$cpuBefore = (Get-Counter -Counter $cpuPath -SampleInterval 1 -MaxSamples 1).CounterSamples.CookedValue
$clock = [Diagnostics.Stopwatch]::StartNew()
try {
  $uri = ([Uri]$page).AbsoluteUri
  $browser = Start-Process -FilePath $edge -ArgumentList @("--user-data-dir=$browserProfilePath",'--no-first-run','--no-default-browser-check','--no-activate','--new-window',$uri,'--window-size=900,650') -PassThru
  $deadline = (Get-Date).AddSeconds(20)
  $window = $null
  $browserRows = @()
  while ((Get-Date) -lt $deadline -and !$window) {
    $browserRows = @(Get-CimInstance Win32_Process -Filter "name='msedge.exe'" | Where-Object { $_.CommandLine -and $_.CommandLine.Contains($browserProfilePath) })
    $pids = @($browserRows | ForEach-Object { [int]$_.ProcessId })
    $window = [ChromiumSmokeNative]::Windows() | Where-Object { $_.visible -and $_.pid -in $pids -and $_.title -like "*$beforeTitle*" } | Select-Object -First 1
    if (!$window) { Start-Sleep -Milliseconds 100 }
  }
  if (!$window) {
    $seen = [ChromiumSmokeNative]::Windows() | Where-Object { $_.visible } | Select-Object -First 15
    throw "Isolated Edge window not found. matchingProcesses=$($browserRows.Count); visibleWindows=$($seen | ConvertTo-Json -Compress -Depth 3)"
  }
  $hwnd = [int64]$window.hwnd
  if ([ChromiumSmokeNative]::Text($hwnd) -notlike "*$beforeTitle*") { throw 'Initial top-level window title readback mismatch' }

  $server = Start-Process -FilePath $pwsh -ArgumentList @('-NoProfile','-File',(Join-Path $PSScriptRoot '..\scripts\hand.ps1'),'-Serve','-PipeName',$pipe) -PassThru -WindowStyle Hidden
  $readyUntil = (Get-Date).AddSeconds(10)
  $ping = $null
  while ((Get-Date) -lt $readyUntil) {
    try { $ping = Invoke-Handc @{op='ping'}; if ($ping.reply.ok) { break } } catch { Start-Sleep -Milliseconds 100 }
  }
  if (!$ping -or !$ping.reply.ok) { throw 'Isolated hand service did not answer ping' }

  $wid = 'w-' + $hwnd
  $dump = Invoke-Handc @{op='dump';window=$wid;max=600;patterns=$false}
  if (!$dump.reply.ok) { throw "UIA dump failed: $($dump.reply.code)" }
  $negative = Invoke-Handc @{op='locate';window=$wid;name="Missing_$token"}
  $negativeState = [ChromiumSmokeNative]::Text($hwnd)
  if ($negative.reply.ok -or $negative.reply.code -ne 'NOT_FOUND' -or $negativeState -notlike "*$beforeTitle*") { throw 'Negative locate control failed or changed page state' }

  $positive = Invoke-Handc @{op='locate';window=$wid;name='HolyMelody Test Button'}
  if (!$positive.reply.ok -or @($positive.reply.at).Count -ne 2) { throw "Positive locate failed: $($positive.reply | ConvertTo-Json -Compress)" }
  $foregroundAfterLocate = [ChromiumSmokeNative]::GetForegroundWindow().ToInt64()

  $foregroundBefore = [ChromiumSmokeNative]::GetForegroundWindow().ToInt64()
  $cursorBefore = [ChromiumSmokeNative]::Cursor()
  Start-Sleep -Milliseconds 1200
  $foregroundSettled = [ChromiumSmokeNative]::GetForegroundWindow().ToInt64()
  $cursorSettled = [ChromiumSmokeNative]::Cursor()
  if ($foregroundBefore -ne $foregroundSettled -or $cursorBefore.X -ne $cursorSettled.X -or $cursorBefore.Y -ne $cursorSettled.Y) { throw "Foreground/cursor did not settle before action: hwnd $foregroundBefore -> $foregroundSettled; cursor $($cursorBefore.X),$($cursorBefore.Y) -> $($cursorSettled.X),$($cursorSettled.Y)" }
  $action = Invoke-Handc @{op='click';window=$wid;x=[int]$positive.reply.at[0];y=[int]$positive.reply.at[1];mode='post'}
  $foregroundImmediate = [ChromiumSmokeNative]::GetForegroundWindow().ToInt64()
  $cursorImmediate = [ChromiumSmokeNative]::Cursor()
  $waitUntil = (Get-Date).AddSeconds(8)
  $observed = [ChromiumSmokeNative]::Text($hwnd)
  while ($observed -notlike "*$clickedTitle*" -and (Get-Date) -lt $waitUntil) { Start-Sleep -Milliseconds 80; $observed=[ChromiumSmokeNative]::Text($hwnd) }
  $foregroundAfter = [ChromiumSmokeNative]::GetForegroundWindow().ToInt64()
  $cursorAfter = [ChromiumSmokeNative]::Cursor()
  if (!$action.reply.ok -or $observed -notlike "*$clickedTitle*") { throw "Post click failed independent title verification: $observed" }
  if ($foregroundBefore -ne $foregroundImmediate) { throw "Foreground HWND changed immediately after post click: $foregroundBefore [$([ChromiumSmokeNative]::Text($foregroundBefore))] -> $foregroundImmediate [$([ChromiumSmokeNative]::Text($foregroundImmediate))]" }
  if ($foregroundBefore -ne $foregroundAfter) { throw "Foreground HWND changed before final observation: $foregroundBefore [$([ChromiumSmokeNative]::Text($foregroundBefore))] -> $foregroundAfter [$([ChromiumSmokeNative]::Text($foregroundAfter))]" }
  if ($cursorBefore.X -ne $cursorAfter.X -or $cursorBefore.Y -ne $cursorAfter.Y) { throw 'Cursor position changed during post click' }

  [pscustomobject]@{date=(Get-Date -Format 'yyyy-MM-dd HH:mm:ss zzz');pwsh=$PSVersionTable.PSVersion.ToString();edgeVersion=(Get-Item $edge).VersionInfo.FileVersion;profile=$browserProfilePath;window=$wid;negativeCode=$negative.reply.code;negativeState=$negativeState;actionReply=$action.reply;independentTitle=$observed;foregroundAfterLocate=$foregroundAfterLocate;foregroundBefore=$foregroundBefore;foregroundImmediate=$foregroundImmediate;foregroundAfter=$foregroundAfter;cursorBefore=@($cursorBefore.X,$cursorBefore.Y);cursorAfter=@($cursorAfter.X,$cursorAfter.Y);foregroundStable=$true;cursorStable=$true;dumpMs=$dump.elapsedMs;negativeLocateMs=$negative.elapsedMs;positiveLocateMs=$positive.elapsedMs;clickMs=$action.elapsedMs;pidList=$pids;outputDir=$base} | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $ready -Encoding utf8
} catch {
  $failure = $_.Exception.Message
  [pscustomobject]@{date=(Get-Date -Format 'yyyy-MM-dd HH:mm:ss zzz');outcome='failed';failure=$failure;edgeVersion=(Get-Item $edge).VersionInfo.FileVersion;profile=$browserProfilePath;outputDir=$base} | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path $base 'failure.json') -Encoding utf8
  throw
} finally {
  if ($server -and !$server.HasExited) { Stop-Process -Id $server.Id -Force; $null=$server.WaitForExit(5000) }
  $matching = @(Get-CimInstance Win32_Process -Filter "name='msedge.exe'" -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -and $_.CommandLine.Contains($browserProfilePath) })
  foreach ($proc in $matching) { Stop-Process -Id $proc.ProcessId -Force -ErrorAction SilentlyContinue }
  $browserRemaining = @(Get-CimInstance Win32_Process -Filter "name='msedge.exe'" -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -and $_.CommandLine.Contains($browserProfilePath) })
  $hwndSurvived = if ($hwnd) { [ChromiumSmokeNative]::IsWindow([IntPtr]$hwnd) } else { $false }
  $clock.Stop()
  $cpuAfter = (Get-Counter -Counter $cpuPath -SampleInterval 1 -MaxSamples 1).CounterSamples.CookedValue
  $serverExited = !$server -or $server.HasExited
  [pscustomobject]@{browserProcessesRemaining=$browserRemaining.Count;windowSurvived=$hwndSurvived;handServerExited=$serverExited;wallMs=$clock.ElapsedMilliseconds;cpuBeforePct=[math]::Round($cpuBefore,1);cpuAfterPct=[math]::Round($cpuAfter,1)} | ConvertTo-Json -Compress | Set-Content -LiteralPath (Join-Path $base 'cleanup.json') -Encoding utf8
  if (Test-Path -LiteralPath $ready) {
    $result = Get-Content -LiteralPath $ready -Raw | ConvertFrom-Json
    $result | Add-Member -NotePropertyName cleanup -NotePropertyValue ([pscustomobject]@{browserProcessesRemaining=$browserRemaining.Count;windowSurvived=$hwndSurvived;handServerExited=$serverExited}) -Force
    $result | Add-Member -NotePropertyName wallMs -NotePropertyValue $clock.ElapsedMilliseconds -Force
    $result | Add-Member -NotePropertyName cpuBeforePct -NotePropertyValue ([math]::Round($cpuBefore,1)) -Force
    $result | Add-Member -NotePropertyName cpuAfterPct -NotePropertyValue ([math]::Round($cpuAfter,1)) -Force
    $result | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $ready -Encoding utf8
  }
  if ($browserRemaining.Count -gt 0 -or $hwndSurvived -or ($server -and !$server.HasExited)) { throw 'Chromium smoke cleanup verification failed' }
}
Get-Content -Raw $ready
Get-Content -Raw (Join-Path $base 'cleanup.json')
