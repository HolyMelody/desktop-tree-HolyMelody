<#
  elevated-run.ps1 —— 只由计划任务 HolyMelody-AgentElevated 启动的提权运行器。

  设计约束（重要，别改）：
    队列目录 %LOCALAPPDATA%\HolyMelody\elevate 是「用户可写」的，任何用户级程序都能往里投任务。
    所以这里绝不执行队列里携带的代码，只认「C:\Program Files\HolyMelody\jobs 下已批准脚本」的文件名。
    Program Files 只有管理员能写 —— 想新增一个提权动作，必须再要一次管理员权限把脚本放进去。
    这样就得到一个可控的提权通道：能触发的动作集合，恒等于管理员批准过的那几个脚本。

  用法：由计划任务调用，无参数。
  队列：%LOCALAPPDATA%\HolyMelody\elevate\job.json   {"op":"run","name":"01-self-test.ps1"}
  结果：同目录 result.json；日志：同目录 log.txt
#>
$ErrorActionPreference = 'Stop'

$QueueDir = Join-Path $env:LOCALAPPDATA 'HolyMelody\elevate'
$JobsDir  = 'C:\Program Files\HolyMelody\jobs'
$JobFile  = Join-Path $QueueDir 'job.json'
$ResFile  = Join-Path $QueueDir 'result.json'
$LogFile  = Join-Path $QueueDir 'log.txt'

function Write-Log([string]$msg) {
  try { Add-Content -LiteralPath $LogFile -Value ('{0} {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $msg) -Encoding UTF8 } catch {}
}

function Write-Result($obj) {
  $json = $obj | ConvertTo-Json -Depth 4 -Compress
  [System.IO.File]::WriteAllText($ResFile, $json, (New-Object System.Text.UTF8Encoding($false)))
}

$started = Get-Date
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

try {
  if (-not (Test-Path -LiteralPath $JobFile)) {
    Write-Result ([pscustomobject]@{ ok = $false; error = 'NO_JOB'; isAdmin = $isAdmin; at = (Get-Date).ToString('s') })
    Write-Log 'no job.json'
    return
  }

  $job = Get-Content -LiteralPath $JobFile -Raw -Encoding UTF8 | ConvertFrom-Json
  $name = [string]$job.name
  Write-Log ('job: op={0} name={1} isAdmin={2}' -f $job.op, $name, $isAdmin)

  if ($job.op -eq 'ping') {
    Write-Result ([pscustomobject]@{ ok = $true; op = 'ping'; isAdmin = $isAdmin; user = $env:USERNAME; at = (Get-Date).ToString('s') })
    return
  }

  if ($job.op -ne 'run') { throw "unsupported op: $($job.op)" }

  # 只允许 jobs 目录下的 .ps1，文件名不含路径分隔符
  if ($name -notmatch '^[A-Za-z0-9._\-]+\.ps1$') { throw "illegal job name: $name" }
  $target = Join-Path $JobsDir $name
  $full = [System.IO.Path]::GetFullPath($target)
  if (-not $full.StartsWith($JobsDir, [System.StringComparison]::OrdinalIgnoreCase)) { throw 'job outside approved dir' }
  if (-not (Test-Path -LiteralPath $full)) { throw "approved script not found: $name" }

  $output = ''
  $exit = 0
  try {
    $output = & $full *>&1 | Out-String
    if ($null -ne $LASTEXITCODE) { $exit = [int]$LASTEXITCODE }
  }
  catch {
    $output = ($output + "`n" + $_.Exception.Message)
    $exit = 1
  }

  $ended = Get-Date
  Write-Result ([pscustomobject]@{
    ok = ($exit -eq 0); op = 'run'; name = $name; isAdmin = $isAdmin; exit = $exit
    durationMs = [int]($ended - $started).TotalMilliseconds
    output = $output.Trim()
    at = $ended.ToString('s')
  })
  Write-Log ('done: exit={0} dur={1}ms' -f $exit, [int]($ended - $started).TotalMilliseconds)
}
catch {
  $ended = Get-Date
  Write-Result ([pscustomobject]@{ ok = $false; error = $_.Exception.Message; isAdmin = $isAdmin; durationMs = [int]($ended - $started).TotalMilliseconds; at = $ended.ToString('s') })
  Write-Log ('error: ' + $_.Exception.Message)
}