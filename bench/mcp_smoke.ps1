<# MCP stdio protocol and verified-action smoke against an owned WinForms target. #>
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Base)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent (Split-Path -Parent $PSCommandPath)
$Base = [IO.Path]::GetFullPath($Base)
New-Item -ItemType Directory -Path $Base -Force | Out-Null
$metrics = Join-Path $Base 'mcp-usage.jsonl'
$pipeOverride = ''
$testServers = [Collections.Generic.List[Diagnostics.Process]]::new()
. (Join-Path $root 'bench/_win.ps1')
$log = Join-Path $Base 'mcp-target.log'
$target = Start-Process pwsh -ArgumentList @('-NoProfile','-STA','-File',(Join-Path $root 'bench/toggle_target.ps1'),'-Log',$log) -PassThru
$mcp = $null
try {
  $window = $null
  for ($i=0; $i -lt 30 -and -not $window; $i++) { Start-Sleep -Milliseconds 200; $window = Find-WindowId -ProcessId $target.Id -ClassLike 'WindowsForms10' }
  if (-not $window) { throw 'MCP 靶窗未出现' }
  function Start-McpProcess {
    $psi = [Diagnostics.ProcessStartInfo]::new((Join-Path $PSHOME 'pwsh.exe'))
    $psi.ArgumentList.Add('-NoProfile'); $psi.ArgumentList.Add('-File'); $psi.ArgumentList.Add((Join-Path $root 'mcp/desktop_tree_mcp.ps1'))
    $psi.UseShellExecute=$false; $psi.RedirectStandardInput=$true; $psi.RedirectStandardOutput=$true; $psi.RedirectStandardError=$true; $psi.CreateNoWindow=$true
    $psi.StandardInputEncoding=[Text.UTF8Encoding]::new($false); $psi.StandardOutputEncoding=[Text.UTF8Encoding]::new($false); $psi.StandardErrorEncoding=[Text.UTF8Encoding]::new($false)
    $psi.Environment['DT_METRICS_PATH']=$metrics
    $psi.Environment['DT_HAND_PIPE']=$pipeOverride
    return [Diagnostics.Process]::Start($psi)
  }
  function Invoke-McpRequest([Diagnostics.Process]$Process,[int]$Id,[string]$Method,$Params,[bool]$Modern=$false) {
    $request = @{jsonrpc='2.0';id=$Id;method=$Method}
    if ($null -ne $Params) { $request.params=$Params }
    if ($Modern -and $request.params) { $request.params._meta=@{'io.modelcontextprotocol/protocolVersion'='2026-07-28';'io.modelcontextprotocol/clientInfo'=@{name='mcp-smoke';version='1'};'io.modelcontextprotocol/clientCapabilities'=@{tools=@{listChanged=$false}}} }
    $script:lastMcpRequest=$request|ConvertTo-Json -Depth 12 -Compress
    $Process.StandardInput.WriteLine($script:lastMcpRequest); $Process.StandardInput.Flush()
    $pending = $Process.StandardOutput.ReadLineAsync()
    if (-not $pending.Wait(15000)) { throw "MCP 响应超时: $Method" }
    $line = $pending.GetAwaiter().GetResult()
    if (-not $line) { throw 'MCP stdout 空行' }
    return ($line | ConvertFrom-Json)
  }
  $mcp = Start-McpProcess
  $init = Invoke-McpRequest $mcp 1 'initialize' @{protocolVersion='2025-11-25';capabilities=@{};clientInfo=@{name='mcp-smoke';version='1'}}
  if ($init.result.serverInfo.name -ne 'desktop-tree-HolyMelody') { throw 'initialize 协议读回失败' }
  $mcp.StandardInput.WriteLine((@{jsonrpc='2.0';method='notifications/initialized'} | ConvertTo-Json -Compress)); $mcp.StandardInput.Flush()
  $tools = Invoke-McpRequest $mcp 2 'tools/list' @{}
  if ($tools.result.tools.Count -ne 2 -or $tools.result.tools[0].name -ne 'run_verified_task' -or $tools.result.tools[1].name -ne 'inspect_window') { throw 'tools/list 读回失败' }
  $inspected=Invoke-McpRequest $mcp 20 'tools/call' @{name='inspect_window';arguments=@{window=$window;max=100}}
  if($inspected.result.isError -or @($inspected.result.structuredContent.nodes|Where-Object name -eq '选项A').Count -ne 1 -or $inspected.result.structuredContent.pid -ne $target.Id){throw ('MCP read-only window inspection failed its owned-target readback: '+($inspected|ConvertTo-Json -Depth 8 -Compress))}
  $task = @{name='MCP verified toggle legacy';budgetMs=30000;steps=@(@{id='toggle-A';op='invoke';window=$window;name='选项A';settleMs=600;verify=@{logContains=@{path=$log;text='选项A=True'}};retry=0})}
  $called = Invoke-McpRequest $mcp 3 'tools/call' @{name='run_verified_task';arguments=@{task=$task}}
  if ($called.result.isError -or $called.result.structuredContent.report.passed -ne 1 -or $called.result.structuredContent.report.p_hat -ne 1.0) { throw ('MCP 正向任务状态读回失败: ' + ($called | ConvertTo-Json -Depth 12 -Compress)) }
  $stateLines = @(Get-Content -LiteralPath $log -Encoding UTF8 | Where-Object { $_ -match '^选项A=True[ ]' })
  if ($stateLines.Count -ne 1) { throw 'MCP 返回成功但控件地面真值不符' }
  $mcp.StandardInput.Close(); if (-not $mcp.WaitForExit(3000)) { Stop-Process -Id $mcp.Id -Force }; $mcp=$null
  $mcp = Start-McpProcess
  $modernMeta=@{'io.modelcontextprotocol/protocolVersion'='2026-07-28';'io.modelcontextprotocol/clientInfo'=@{name='mcp-smoke';version='1'};'io.modelcontextprotocol/clientCapabilities'=@{tools=@{listChanged=$false}}}
  $discovery=@{jsonrpc='2.0';id=10;method='server/discover';params=@{_meta=$modernMeta}}
  $mcp.StandardInput.WriteLine(($discovery|ConvertTo-Json -Depth 8 -Compress));$mcp.StandardInput.Flush()
  $pending=$mcp.StandardOutput.ReadLineAsync();if(-not $pending.Wait(10000)){throw 'modern discovery timeout'};$discovered=$pending.GetAwaiter().GetResult()|ConvertFrom-Json
  if ($discovered.result.supportedVersions -notcontains '2026-07-28' -or $discovered.result.cacheScope -ne 'public') { throw 'modern discovery response invalid' }
  $tools = Invoke-McpRequest $mcp 11 'tools/list' @{_meta=$modernMeta} $true
  if ($tools.result.resultType -ne 'complete' -or $tools.result.tools.Count -ne 2 -or $tools.result.tools[1].name -ne 'inspect_window' -or -not $tools.result._meta.'io.modelcontextprotocol/serverInfo') { throw 'modern tools/list response invalid' }
  $task = @{name='MCP verified toggle modern';budgetMs=30000;steps=@(@{id='toggle-B';op='invoke';window=$window;name='选项B';settleMs=600;verify=@{logContains=@{path=$log;text='选项B=True'}};retry=0})}
  $called = Invoke-McpRequest $mcp 12 'tools/call' @{name='run_verified_task';arguments=@{task=$task};_meta=$modernMeta} $true
  if ($called.result.isError -or $called.result.resultType -ne 'complete' -or $called.result.structuredContent.report.passed -ne 1) { throw ('modern tools/call failed: ' + ($called|ConvertTo-Json -Depth 12 -Compress)) }
  $modernState = @(Get-Content -LiteralPath $log -Encoding UTF8 | Where-Object { $_ -match '^选项B=True[ ]' })
  if ($modernState.Count -ne 1) { throw 'modern MCP result disagrees with target log' }
  $mcp.StandardInput.Close(); if (-not $mcp.WaitForExit(3000)) { Stop-Process -Id $mcp.Id -Force }; $mcp=$null
  $realPipe='dt-real-'+[guid]::NewGuid().ToString('N')
  $pipeOverride='dt-mock-'+[guid]::NewGuid().ToString('N')
  $realHand=Start-Process pwsh -WindowStyle Hidden -PassThru -ArgumentList @('-NoProfile','-File',(Join-Path $root 'scripts/hand.ps1'),'-Serve','-PipeName',$realPipe)
  $bridge=Start-Process pwsh -WindowStyle Hidden -PassThru -ArgumentList @('-NoProfile','-File',(Join-Path $root 'bench/hand_reply_loss.ps1'),'-PipeName',$pipeOverride,'-RealPipeName',$realPipe)
  $testServers.Add($realHand);$testServers.Add($bridge)
  function Test-PipeReady([string]$Name) {
    $client=[IO.Pipes.NamedPipeClientStream]::new('.',$Name,[IO.Pipes.PipeDirection]::InOut)
    try {
      $client.Connect(500)
      $w=[IO.StreamWriter]::new($client,[Text.UTF8Encoding]::new($false));$w.AutoFlush=$true;$w.WriteLine('{"op":"ping"}')
      $r=[IO.StreamReader]::new($client,[Text.Encoding]::UTF8);$pending=$r.ReadLineAsync();if(-not $pending.Wait(2000)){return $false}
      return [bool](($pending.GetAwaiter().GetResult()|ConvertFrom-Json).ok)
    } catch {return $false} finally {$client.Dispose()}
  }
  $ready=$false
  for($i=0;$i -lt 30 -and -not $ready;$i++){Start-Sleep -Milliseconds 200;$ready=(Test-PipeReady $realPipe) -and (Test-PipeReady $pipeOverride)}
  if(-not $ready){throw 'reply-loss test pipes did not become ready'}
  $mcp=Start-McpProcess
  $task=@{name='MCP must verify despite lost action reply';budgetMs=30000;steps=@(@{id='toggle-C';op='invoke';window=$window;name='选项C';settleMs=600;verify=@{logContains=@{path=$log;text='选项C=True'}};retry=0})}
  $lostReply=Invoke-McpRequest $mcp 15 'tools/call' @{name='run_verified_task';arguments=@{task=$task};_meta=$modernMeta} $true
  $lostRow=$lostReply.result.structuredContent.report.rows[0]
  if($lostReply.result.isError -or $lostRow.attempts -ne 1 -or $lostRow.detail[0].actOk -ne $false -or $lostRow.detail[0].ok -ne $true){throw ('lost reply was not resolved from state: '+($lostReply|ConvertTo-Json -Depth 12 -Compress))}
  $thirdState=@(Get-Content -LiteralPath $log -Encoding UTF8 | Where-Object {$_ -match '^选项C=True[ ]'})
  $rejected = Invoke-McpRequest $mcp 13 'tools/call' @{name='run_verified_task';arguments=@{task=@{name='must reject exec';budgetMs=30000;steps=@(@{id='unsafe';op='exec';cmd='whoami';verify=@{fileExists=$log}})}};_meta=$modernMeta} $true
  $retryRejected = Invoke-McpRequest $mcp 14 'tools/call' @{name='run_verified_task';arguments=@{task=@{name='mutation retry';budgetMs=30000;steps=@(@{id='unsafe-retry';op='invoke';window=$window;name='选项C';retry=1;verify=@{logContains=@{path=$log;text='选项C=True'}}})}};_meta=$modernMeta} $true
  if (-not $retryRejected.result.isError) { throw ('MCP 接受了可重复切换操作: '+($retryRejected|ConvertTo-Json -Depth 10 -Compress)+' request='+$script:lastMcpRequest) }
  $outsidePath=Join-Path $env:WINDIR 'win.ini'
  $outsideRejected=Invoke-McpRequest $mcp 16 'tools/call' @{name='run_verified_task';arguments=@{task=@{name='must reject external file probe';budgetMs=30000;steps=@(@{id='outside';op='wait';settleMs=1;verify=@{fileExists=$outsidePath}})}};_meta=$modernMeta} $true
  if(-not $outsideRejected.result.isError){throw 'MCP accepted a filesystem probe outside TEMP'}
  $usage = @(Get-Content -LiteralPath $metrics -Encoding UTF8 | ForEach-Object { $_ | ConvertFrom-Json })
  if ($usage.Count -ne 6 -or @($usage | Where-Object outcome -eq 'complete').Count -ne 3 -or @($usage | Where-Object outcome -eq 'rejected').Count -ne 3) { throw 'MCP usage counters readback mismatch' }
  $reportPath = Join-Path $Base 'mcp-smoke.json'
  [ordered]@{protocols=@('2025-11-25 handshake','2026-07-28 request metadata');positive='3/3 independently verified';inspectionNodes=$inspected.result.structuredContent.count;negative='exec, mutation retry, and external file probe rejected';targetWindow=$window;targetPid=$target.Id;stateReadback=@($stateLines[0],$modernState[0],$thirdState[0]);lostReplyReadback=@{actOk=$lostRow.detail[0].actOk;verified=$lostRow.detail[0].ok;attempts=$lostRow.attempts};mcpToolEvents=$usage.Count;serverVersion=$init.result.serverInfo.version} | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $reportPath -Encoding UTF8
  $readback = Get-Content -LiteralPath $reportPath -Raw -Encoding UTF8 | ConvertFrom-Json
  if ($readback.stateReadback[0] -ne $stateLines[0] -or $readback.stateReadback[1] -ne $modernState[0] -or $readback.stateReadback[2] -ne $thirdState[0] -or $readback.mcpToolEvents -ne 6 -or $readback.lostReplyReadback.attempts -ne 1) { throw 'MCP smoke report readback failed' }
  Write-Output "MCP_SMOKE_PASS report=$reportPath state=$($readback.stateReadback)"
} finally {
  if ($mcp -and -not $mcp.HasExited) { $mcp.StandardInput.Close(); if (-not $mcp.WaitForExit(3000)) { Stop-Process -Id $mcp.Id -Force } }
  foreach($server in $testServers){if($server -and -not $server.HasExited){Stop-Process -Id $server.Id -Force -ErrorAction SilentlyContinue}}
  if ($target -and -not $target.HasExited) { Stop-Process -Id $target.Id -Force -ErrorAction SilentlyContinue }
}
