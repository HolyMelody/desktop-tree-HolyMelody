<# Exercise recognition and continuation after destroying and recreating a test window. #>
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Base)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent (Split-Path -Parent $PSCommandPath)
$Base = [IO.Path]::GetFullPath($Base)
New-Item -ItemType Directory -Path $Base -Force | Out-Null
. (Join-Path $root 'bench/_win.ps1')
if (-not ('RebuildProbe.Native' -as [type])) {
  Add-Type -Namespace RebuildProbe -Name Native -MemberDefinition '[System.Runtime.InteropServices.DllImport("user32.dll")] public static extern bool IsWindow(System.IntPtr h);'
}
$pipeName = 'dt-rebuild-' + [guid]::NewGuid().ToString('N')
$hand = Join-Path $root 'scripts/hand.ps1'
$target = Join-Path $root 'bench/toggle_target.ps1'
$server = Start-Process pwsh -WindowStyle Hidden -PassThru -ArgumentList @('-NoProfile','-File',$hand,'-Serve','-PipeName',$pipeName)
$forms = [Collections.Generic.List[object]]::new()
$timer = [Diagnostics.Stopwatch]::StartNew()
function Send-RebuildHand($request) {
  $client = New-Object System.IO.Pipes.NamedPipeClientStream('.', $pipeName, [System.IO.Pipes.PipeDirection]::InOut)
  try {
    $client.Connect(2000)
    $writer = New-Object System.IO.StreamWriter($client, [Text.UTF8Encoding]::new($false))
    $writer.AutoFlush = $true
    $writer.WriteLine(($request | ConvertTo-Json -Depth 6 -Compress))
    $reader = New-Object System.IO.StreamReader($client, [Text.Encoding]::UTF8)
    $line = $reader.ReadLine()
    if (-not $line) { throw 'hand 返回空行' }
    return ($line | ConvertFrom-Json)
  } finally { $client.Dispose() }
}
function Start-RebuildTarget([string]$LogPath) {
  $process = Start-Process pwsh -PassThru -ArgumentList @('-NoProfile','-STA','-File',$target,'-Log',$LogPath)
  $forms.Add($process)
  $window = $null
  for ($n=0; $n -lt 30 -and -not $window; $n++) {
    Start-Sleep -Milliseconds 200
    $window = Find-WindowId -ProcessId $process.Id -ClassLike 'WindowsForms10'
  }
  if (-not $window) { throw '新靶窗未出现' }
  return [pscustomobject]@{ process=$process; window=$window }
}
try {
  $ready = $false
  for ($n=0; $n -lt 30 -and -not $ready; $n++) {
    Start-Sleep -Milliseconds 200
    try { $ready = [bool](Send-RebuildHand @{op='ping'}).ok } catch { $ready = $false }
  }
  if (-not $ready) { throw '独立 hand 服务未就绪' }

  $log1 = Join-Path $Base 'rebuild-first.log'
  $first = Start-RebuildTarget $log1
  $locate1 = Send-RebuildHand @{op='locate';window=$first.window;name='选项A'}
  if (-not $locate1.ok) { throw "旧窗找不到选项A：$($locate1.code)" }
  $act1 = Send-RebuildHand @{op='invoke';ref=[int]$locate1.ref}
  if (-not $act1.ok) { throw "旧窗动作未投递：$($act1.code)" }
  Start-Sleep -Milliseconds 100
  $firstState = @(Get-Content -LiteralPath $log1 -Encoding UTF8 | Where-Object { $_ -match '^选项A=True\s' }).Count -eq 1
  if (-not $firstState) { throw '旧窗动作后的控件日志没有选项A=True' }

  $oldHandle = [IntPtr][int64]($first.window -replace '^w-','')
  Stop-Process -Id $first.process.Id -Force
  $first.process.WaitForExit(5000) | Out-Null
  $closed = $false
  for ($n=0; $n -lt 25; $n++) {
    $closed = -not [RebuildProbe.Native]::IsWindow($oldHandle)
    if ($closed) { break }
    Start-Sleep -Milliseconds 100
  }
  if (-not $closed) { throw '旧窗口句柄仍有效，不能确认窗口已重建' }

  $log2 = Join-Path $Base 'rebuild-second.log'
  $second = Start-RebuildTarget $log2
  if ($second.process.Id -eq $first.process.Id) { throw '重建后的窗体没有使用新进程' }
  $locate2 = Send-RebuildHand @{op='locate';window=$second.window;name='选项B'}
  if (-not $locate2.ok) { throw "新窗找不到选项B：$($locate2.code)" }
  $act2 = Send-RebuildHand @{op='invoke';ref=[int]$locate2.ref}
  if (-not $act2.ok) { throw "新窗动作未投递：$($act2.code)" }
  Start-Sleep -Milliseconds 100
  $secondState = @(Get-Content -LiteralPath $log2 -Encoding UTF8 | Where-Object { $_ -match '^选项B=True\s' }).Count -eq 1
  if (-not $secondState) { throw '新窗动作后的控件日志没有选项B=True' }

  $timer.Stop()
  $rows = @(
    [pscustomobject]@{id='old-window-action';ok=$firstState;state='log: 选项A=True';window=$first.window},
    [pscustomobject]@{id='old-window-destroyed';ok=$closed;state='IsWindow=false';window=$first.window},
    [pscustomobject]@{id='new-window-identified';ok=($second.process.Id -ne $first.process.Id);state=('new process pid ' + $second.process.Id);window=$second.window},
    [pscustomobject]@{id='new-window-action';ok=$secondState;state='log: 选项B=True';window=$second.window}
  )
  $report = [ordered]@{task='rebuild: close and recreate native test window';server='dedicated hand';steps=4;passed=4;p_hat=1.0;totalMs=$timer.ElapsedMilliseconds;budgetMs=30000;msPerStep=[math]::Round($timer.ElapsedMilliseconds/4);rows=$rows;failures=@();oldWindow=$first.window;newWindow=$second.window;oldPid=$first.process.Id;newPid=$second.process.Id;oldLog=$log1;newLog=$log2}
  $reportPath = Join-Path $Base 'report-rebuild.json'
  $report | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $reportPath -Encoding UTF8
  $readback = Get-Content -LiteralPath $reportPath -Raw -Encoding UTF8 | ConvertFrom-Json
  if ($readback.passed -ne 4 -or $readback.p_hat -ne 1.0 -or $readback.oldPid -eq $readback.newPid -or $readback.failures.Count -ne 0) { throw '重建报告复读不符' }
  Write-Output "REBUILD_PASS report=$reportPath old=$($readback.oldWindow) new=$($readback.newWindow) ms=$($readback.totalMs)"
} finally {
  foreach ($form in $forms) { if ($form -and -not $form.HasExited) { Stop-Process -Id $form.Id -Force -ErrorAction SilentlyContinue } }
  if ($server -and -not $server.HasExited) { Stop-Process -Id $server.Id -Force -ErrorAction SilentlyContinue }
}
