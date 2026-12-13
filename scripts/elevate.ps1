<#
  elevate.ps1 —— 用户级调用端：把「要提权的那件事」交给已注册的计划任务，不弹 UAC。

  前提：setup-elevated-task.ps1 跑过一次（桌面「设置管理员任务.cmd」双击一次）。

  用法：
    pwsh -NoProfile -File elevate.ps1 -Op status
    pwsh -NoProfile -File elevate.ps1 -Op list
    pwsh -NoProfile -File elevate.ps1 -Op run -Job 01-self-test.ps1 [-Wait 120]

  能跑的只有 C:\Program Files\HolyMelody\jobs 下的脚本（管理员批准过的）。这条不是限制，是安全边界：
  队列目录用户可写，若允许执行任意代码，等于给本机留了一个管理员后门。
#>
[CmdletBinding()]
param(
  [ValidateSet('status', 'run', 'list', 'install')]
  [string]$Op = 'status',
  [string]$Job,
  [int]$Wait = 120
)

$ErrorActionPreference = 'Stop'
$TaskName = 'HolyMelody-AgentElevated'
$Root     = 'C:\Program Files\HolyMelody'
$JobsDir  = Join-Path $Root 'jobs'
$QueueDir = Join-Path $env:LOCALAPPDATA 'HolyMelody\elevate'
$JobFile  = Join-Path $QueueDir 'job.json'
$ResFile  = Join-Path $QueueDir 'result.json'

function Get-TaskState {
  $out = & schtasks /query /tn $TaskName /fo LIST 2>&1 | Out-String
  [pscustomobject]@{
    exists = ($LASTEXITCODE -eq 0)
    raw    = if ($LASTEXITCODE -eq 0) { ($out -split "`r?`n" | Where-Object { $_ -match '状态|Status' } | Select-Object -First 1) } else { '' }
  }
}

switch ($Op) {
  'status' {
    $t = Get-TaskState
    $last = $null
    if (Test-Path -LiteralPath $ResFile) {
      try { $last = Get-Content -LiteralPath $ResFile -Raw -Encoding UTF8 | ConvertFrom-Json } catch {}
    }
    [pscustomobject]@{
      ok          = $t.exists
      task        = $TaskName
      task_exists = $t.exists
      runner      = (Test-Path -LiteralPath (Join-Path $Root 'elevated-run.ps1'))
      jobs        = if (Test-Path -LiteralPath $JobsDir) { @(Get-ChildItem -LiteralPath $JobsDir -Filter *.ps1).Count } else { 0 }
      last        = $last
      hint        = if ($t.exists) { '就绪' } else { '未安装：双击桌面「设置管理员任务.cmd」，只需一次' }
    } | ConvertTo-Json -Depth 5
  }

  'list' {
    if (-not (Test-Path -LiteralPath $JobsDir)) { '{"ok":false,"error":"jobs dir missing"}'; break }
    Get-ChildItem -LiteralPath $JobsDir -Filter *.ps1 | Select-Object Name, Length, LastWriteTime |
      ConvertTo-Json -Depth 3
  }

  'install' {
    [pscustomobject]@{ ok = $false; hint = '安装需要一次管理员权限：双击桌面「设置管理员任务.cmd」' } | ConvertTo-Json
  }

  'run' {
    if (-not $Job) { throw '-Job 必填，例如 -Job 01-self-test.ps1' }
    $t = Get-TaskState
    if (-not $t.exists) {
      [pscustomobject]@{
        ok = $false; error = 'TASK_NOT_INSTALLED'
        hint = '双击桌面「设置管理员任务.cmd」一次即可；之后不再需要'
      } | ConvertTo-Json -Depth 4
      exit 0
    }
    New-Item -ItemType Directory -Path $QueueDir -Force | Out-Null
    if (Test-Path -LiteralPath $ResFile) { Remove-Item -LiteralPath $ResFile -Force }
    $payload = @{ op = 'run'; name = $Job; ts = (Get-Date).ToString('s') } | ConvertTo-Json -Compress
    [System.IO.File]::WriteAllText($JobFile, $payload, (New-Object System.Text.UTF8Encoding($false)))
    & schtasks /run /tn $TaskName | Out-Null

    $deadline = (Get-Date).AddSeconds($Wait)
    while ((Get-Date) -lt $deadline) {
      Start-Sleep -Milliseconds 300
      if (Test-Path -LiteralPath $ResFile) {
        $raw = Get-Content -LiteralPath $ResFile -Raw -Encoding UTF8
        try { $r = $raw | ConvertFrom-Json } catch { continue }
        $raw
        if (-not $r.ok) { exit 1 }
        exit 0
      }
    }
    [pscustomobject]@{ ok = $false; error = 'TIMEOUT'; wait_s = $Wait; job = $Job; hint = "看日志 $QueueDir\log.txt" } | ConvertTo-Json
    exit 1
  }
}