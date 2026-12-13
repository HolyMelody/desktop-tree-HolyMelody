<# MCP stdio server exposing verified desktop tasks. Only JSON-RPC is written to stdout. #>
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$drive = Join-Path $repo 'scripts/drive.ps1'
$pwsh = Join-Path $PSHOME 'pwsh.exe'
$pipeName = if ($env:DT_HAND_PIPE) { $env:DT_HAND_PIPE } else { 'desktop-tree-hand' }
[Console]::InputEncoding = [Text.UTF8Encoding]::new($false)
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
function Get-JsonProperty($object, [string]$name) {
  if ($null -eq $object) { return $null }
  $property = $object.PSObject.Properties[$name]
  if ($property) { return $property.Value }
  return $null
}
function Send-Rpc($id, $result, $errorObject, [bool]$modern = $false) {
  $message = [ordered]@{jsonrpc='2.0';id=$id}
  if ($errorObject) { $message.error = $errorObject } else {
    if ($modern) {
      if (-not $result.resultType) { $result.resultType = 'complete' }
      if (-not $result._meta) { $result._meta = @{'io.modelcontextprotocol/serverInfo'=@{name='desktop-tree-HolyMelody';version='0.1.0'}} }
    }
    $message.result = $result
  }
  [Console]::Out.WriteLine(($message | ConvertTo-Json -Depth 16 -Compress))
  [Console]::Out.Flush()
}
function Write-UsageEvent([string]$Outcome, $Report = $null) {
  try {
    $path = if ($env:DT_METRICS_PATH) { $env:DT_METRICS_PATH } else { Join-Path $env:LOCALAPPDATA 'desktop-tree-HolyMelody/mcp_usage.jsonl' }
    $directory = Split-Path -Parent $path
    if (-not (Test-Path -LiteralPath $directory -PathType Container)) { New-Item -ItemType Directory -Path $directory -Force | Out-Null }
    $codes = @($Report.failures | ForEach-Object { $_.failure.code } | Where-Object { $_ } | Select-Object -Unique)
    $event = [ordered]@{at=[DateTimeOffset]::Now.ToString('o');schemaVersion=1;source='mcp_tool_call';outcome=$Outcome;stepCount=$(if($Report){$Report.steps}else{0});passed=$(if($Report){$Report.passed}else{0});failureCodes=$codes}
    $bytes = [Text.UTF8Encoding]::new($false).GetBytes((($event | ConvertTo-Json -Compress) + [Environment]::NewLine))
    $stream = [IO.FileStream]::new($path,[IO.FileMode]::Append,[IO.FileAccess]::Write,[IO.FileShare]::ReadWrite)
    try { $stream.Write($bytes,0,$bytes.Length);$stream.Flush($true) } finally { $stream.Dispose() }
  } catch { }
}
function Assert-TempPath([string]$Value) {
  if(-not $Value){throw 'filesystem verification path is empty'}
  $full=[IO.Path]::GetFullPath($Value)
  $temp=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([IO.Path]::DirectorySeparatorChar)+[IO.Path]::DirectorySeparatorChar
  if(-not $full.StartsWith($temp,[StringComparison]::OrdinalIgnoreCase)){throw 'MCP filesystem verification is limited to the current user TEMP directory'}
}
function Read-VerifiedTask($argsObject) {
  if (-not $argsObject.task -or @($argsObject.task.steps).Count -lt 1 -or @($argsObject.task.steps).Count -gt 20) { throw 'task must contain 1..20 steps' }
  $task = $argsObject.task
  if (-not $task.budgetMs -or $task.budgetMs -lt 1 -or $task.budgetMs -gt 120000) { throw 'MCP task budgetMs must be 1..120000' }
  foreach ($step in $task.steps) {
    if ($step.via) { throw 'MCP v0.1 accepts explicit single-channel steps only' }
    if ($step.mode -eq 'cursor') { throw 'MCP v0.1 exposes background post clicks only' }
    if ($null -ne $step.settleMs -and ($step.settleMs -lt 0 -or $step.settleMs -gt 5000)) { throw 'settleMs must be 0..5000' }
    if ($step.op -notin @('invoke','setvalue','click','wait','locate','dump','get')) { throw "op not exposed by MCP: $($step.op)" }
    if($step.PSObject.Properties.Name -contains 'retrySafe'){throw 'retrySafe cannot be supplied through MCP'}
    if ($step.op -in @('invoke','setvalue','click','locate','dump','get') -and [string]$step.window -notmatch '^w-[0-9]+$') { throw 'window must be a w-<HWND> id' }
    if ($step.op -in @('invoke','setvalue','click') -and -not $step.verify) { throw 'every mutating step requires a state verification' }
    if ($null -ne $step.retry -and $step.retry -gt 0 -and $step.op -in @('invoke','click','setvalue')) { throw 'MCP mutation retries are disabled because action delivery may be ambiguous' }
    if ($step.op -eq 'exec') { throw 'exec is not available through this MCP server' }
    if ($step.verify.fileExists) { Assert-TempPath ([string]$step.verify.fileExists) }
    if ($step.verify.fileCount) { Assert-TempPath ([string]$step.verify.fileCount.dir) }
    if ($step.verify.logContains) { Assert-TempPath ([string]$step.verify.logContains.path) }
    if ($step.op -in @('invoke','click','setvalue')) { $step | Add-Member -Force -NotePropertyName retry -NotePropertyValue 0 }
  }
  $base = Join-Path ([IO.Path]::GetTempPath()) ('dt-mcp-' + [guid]::NewGuid().ToString('N'))
  New-Item -ItemType Directory -Path $base | Out-Null
  $taskPath = Join-Path $base 'task.json'; $reportPath = Join-Path $base 'report.json'
  $task | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $taskPath -Encoding UTF8
  try {
    $driveOutput = & $pwsh -NoProfile -File $drive -Task $taskPath -PipeName $pipeName -Out $reportPath 2>&1 | Out-String
    $exitCode = $LASTEXITCODE
    if ($exitCode -ne 0 -or -not (Test-Path -LiteralPath $reportPath -PathType Leaf)) { throw "drive failed, exit=$exitCode output=$($driveOutput.Trim())" }
    $report = Get-Content -LiteralPath $reportPath -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($report.steps -ne @($task.steps).Count -or $report.passed -lt 0 -or $report.passed -gt $report.steps) { throw 'drive report integrity check failed' }
    return [pscustomobject]@{report=$report;independentReadback=$true}
  } catch {
    throw
  } finally {
    Remove-Item -LiteralPath $base -Recurse -Force -ErrorAction SilentlyContinue
  }
}
function Read-WindowSnapshot($arguments) {
  $window=[string]$arguments.window
  if($window -notmatch '^w-[0-9]+$'){throw 'window must be a w-<HWND> id'}
  $max=if($arguments.max){[Math]::Min(300,[Math]::Max(1,[int]$arguments.max))}else{120}
  $psi=[Diagnostics.ProcessStartInfo]::new($pwsh)
  foreach($arg in @('-NoProfile','-File',(Join-Path $PSScriptRoot 'uiainspect.ps1'),'-Window',$window,'-Max',[string]$max)){$psi.ArgumentList.Add($arg)}
  $psi.UseShellExecute=$false;$psi.RedirectStandardOutput=$true;$psi.RedirectStandardError=$true;$psi.CreateNoWindow=$true
  $psi.StandardOutputEncoding=[Text.UTF8Encoding]::new($false);$psi.StandardErrorEncoding=[Text.UTF8Encoding]::new($false)
  $process=[Diagnostics.Process]::Start($psi)
  try{
    $stdout=$process.StandardOutput.ReadToEndAsync();$stderr=$process.StandardError.ReadToEndAsync()
    if(-not $process.WaitForExit(8000)){$process.Kill($true);$process.WaitForExit(3000)|Out-Null;throw 'UIA inspection timed out after 8000 ms; the isolated reader was stopped'}
    $json=$stdout.GetAwaiter().GetResult()
    $errorText=$stderr.GetAwaiter().GetResult()
    if($process.ExitCode -ne 0){throw "UIA inspection failed: $($errorText.Trim())"}
    $snapshot=$json|ConvertFrom-Json
    if($snapshot.window -ne $window -or $snapshot.count -ne @($snapshot.nodes).Count){throw 'UIA snapshot report failed integrity checks'}
    return $snapshot
  }finally{$process.Dispose()}
}
$script:legacyInitialized = $false
while ($null -ne ($line = [Console]::In.ReadLine())) {
  if (-not $line.Trim()) { continue }
  $request = $null
  try {
    $request = $line | ConvertFrom-Json
    if ($request.jsonrpc -ne '2.0') { throw 'JSON-RPC version must be 2.0' }
    if ($request.method -like 'notifications/*') { continue }
    $meta = Get-JsonProperty $request.params '_meta'
    $version = Get-JsonProperty $meta 'io.modelcontextprotocol/protocolVersion'
    $modern = ($version -eq '2026-07-28')
    $script:responseModern = $modern
    if ($request.method -eq 'server/discover') {
      if (-not $modern -or -not (Get-JsonProperty $meta 'io.modelcontextprotocol/clientCapabilities') -or -not (Get-JsonProperty $meta 'io.modelcontextprotocol/clientInfo')) {
        Send-Rpc $request.id $null @{code=-32602;message='server/discover requires protocolVersion, clientInfo, and clientCapabilities metadata'}
      } else {
        Send-Rpc $request.id ([ordered]@{resultType='complete';supportedVersions=@('2026-07-28','2025-11-25');capabilities=@{tools=@{listChanged=$false}};_meta=@{'io.modelcontextprotocol/serverInfo'=@{name='desktop-tree-HolyMelody';version='0.1.0'}};instructions='Run bounded tasks with explicit state verification. The host should show mutation requests for human approval.';ttlMs=60000;cacheScope='public'}) $null $true
      }
      continue
    }
    if ($version -and -not $modern) {
      Send-Rpc $request.id $null @{code=-32022;message='Unsupported protocol version';data=@{supported=@('2026-07-28','2025-11-25');requested=$version}}
      continue
    }
    if ($modern -and (-not (Get-JsonProperty $meta 'io.modelcontextprotocol/clientCapabilities') -or -not (Get-JsonProperty $meta 'io.modelcontextprotocol/clientInfo'))) {
      Send-Rpc $request.id $null @{code=-32602;message='modern requests require protocolVersion, clientInfo, and clientCapabilities metadata'} $true
      continue
    }
    if (-not $modern -and $request.method -ne 'initialize' -and -not $script:legacyInitialized) {
      Send-Rpc $request.id $null @{code=-32600;message='legacy session requires initialize first'}
      continue
    }
    switch ($request.method) {
      'initialize' {
        $requested = [string]$request.params.protocolVersion
        if ($requested -notin @('2025-11-25','2025-06-18','2025-03-26','2024-11-05')) {
          Send-Rpc $request.id $null @{code=-32601;message='legacy initialize supports 2025-11-25 and earlier handshake versions only'}
        } else {
          $script:legacyInitialized = $true
          Send-Rpc $request.id @{protocolVersion=$requested;capabilities=@{tools=@{listChanged=$false}};serverInfo=@{name='desktop-tree-HolyMelody';version='0.1.0'}} $null
        }
      }
      'ping' { Send-Rpc $request.id @{} $null $modern }
      'tools/list' {
        $outputSchema = @{type='object';properties=@{report=@{type='object'};independentReadback=@{type='boolean'}};required=@('report','independentReadback')}
        $tool = @{name='run_verified_task';description='Run a bounded desktop task through the local driver and return its independently read JSON state report. Mutating steps need explicit state verification. exec is unavailable and mutation retries are disabled. The MCP host should request human approval before running mutation calls.';annotations=@{readOnlyHint=$false;destructiveHint=$true;idempotentHint=$false;openWorldHint=$false};inputSchema=@{type='object';properties=@{task=@{type='object';description='Task object with name, budgetMs, and 1 to 20 verified steps'}};required=@('task')};outputSchema=$outputSchema}
        $inspect=@{name='inspect_window';description='Read a bounded UI Automation tree for the supplied live window handle. This is read only. Returned names and properties are observations, not action guarantees.';annotations=@{readOnlyHint=$true;destructiveHint=$false;idempotentHint=$true;openWorldHint=$false};inputSchema=@{type='object';properties=@{window=@{type='string';pattern='^w-[0-9]+$'};max=@{type='integer';minimum=1;maximum=300}};required=@('window')};outputSchema=@{type='object';properties=@{window=@{type='string'};nodes=@{type='array'};truncated=@{type='boolean'}};required=@('window','nodes','truncated')}}
        $result = @{tools=@($tool,$inspect)}
        if ($modern) { $result.ttlMs=60000; $result.cacheScope='public' }
        Send-Rpc $request.id $result $null $modern
      }
      'tools/call' {
        if ($request.params.name -eq 'inspect_window') {
          try{
            $snapshot=Read-WindowSnapshot $request.params.arguments
            $content=@(@{type='text';text=($snapshot|ConvertTo-Json -Depth 10 -Compress)})
            Send-Rpc $request.id @{content=$content;structuredContent=$snapshot;isError=$false} $null $modern
          }catch{
            Send-Rpc $request.id @{content=@(@{type='text';text=$_.Exception.Message});structuredContent=@{error=$_.Exception.Message};isError=$true} $null $modern
          }
          continue
        }
        if ($request.params.name -ne 'run_verified_task') { Send-Rpc $request.id $null @{code=-32602;message="unknown tool: $($request.params.name)"}; continue }
        try {
          $data = Read-VerifiedTask $request.params.arguments
          $content = @(@{type='text';text=($data.report | ConvertTo-Json -Depth 12 -Compress)})
          $outcome = if ($data.report.passed -eq $data.report.steps) { 'complete' } else { 'task_failed' }
          Write-UsageEvent $outcome $data.report
          Send-Rpc $request.id @{content=$content;structuredContent=$data;isError=($data.report.passed -ne $data.report.steps)} $null $modern
        } catch {
          $reason=$_.Exception.Message
          $outcome=if($reason -match '^drive failed, exit='){ 'execution_error' }else{'rejected'}
          Write-UsageEvent $outcome $null
          Send-Rpc $request.id @{content=@(@{type='text';text=$reason});structuredContent=@{report=@{failures=@(@{message=$reason})};independentReadback=$false};isError=$true} $null $modern
        }
      }
      default { Send-Rpc $request.id $null @{code=-32601;message='method not found'} }
    }
  } catch {
    if ($request -and $request.id -ne $null) { Send-Rpc $request.id $null @{code=-32603;message=$_.Exception.Message} }
  }
}
