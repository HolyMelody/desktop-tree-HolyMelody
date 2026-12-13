<#
  setup-elevated-task.ps1 —— 只跑一次：建立「免 UAC 的提权通道」。

  做的事：
    1. 把 elevated-run.ps1 装到 C:\Program Files\HolyMelody\（只有管理员能写）
    2. 建 C:\Program Files\HolyMelody\jobs\，放一个自检脚本
    3. 注册计划任务 HolyMelody-AgentElevated（最高权限、按需触发）
    4. 自检：触发一次，读回结果

  之后：任何提权动作都用 elevate.ps1 -Op run -Job <jobs 里的脚本名>，不再弹 UAC。
  新增一个提权动作 = 把脚本放进 jobs 目录（这一步需要管理员，也就是再点一次本脚本的“安装”）。

  直接双击桌面「设置管理员任务.cmd」，或
    pwsh -NoProfile -File setup-elevated-task.ps1
#>
$ErrorActionPreference = 'Stop'

$TaskName  = 'HolyMelody-AgentElevated'
$Root      = 'C:\Program Files\HolyMelody'
$JobsDir   = Join-Path $Root 'jobs'
$SrcRunner = Join-Path $PSScriptRoot 'elevated-run.ps1'
$QueueDir  = Join-Path $env:LOCALAPPDATA 'HolyMelody\elevate'

function Test-Admin {
  ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

if (-not (Test-Admin)) {
  Write-Host '需要管理员权限，正在请求提权（只这一次）…' -ForegroundColor Yellow
  $exe = (Get-Process -Id $PID).Path
  $arg = '-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $PSCommandPath
  Start-Process -FilePath $exe -ArgumentList $arg -Verb RunAs
  return
}

Write-Host '=== 1/4 安装运行器 ===' -ForegroundColor Cyan
New-Item -ItemType Directory -Path $Root -Force | Out-Null
New-Item -ItemType Directory -Path $JobsDir -Force | Out-Null
Copy-Item -LiteralPath $SrcRunner -Destination (Join-Path $Root 'elevated-run.ps1') -Force
Write-Host "   $Root\elevated-run.ps1"

Write-Host '=== 2/4 自检脚本 ===' -ForegroundColor Cyan
$selfTest = @'
# 01-self-test.ps1 —— 提权通道自检：证明「不弹 UAC 也能是管理员」。
$id = [Security.Principal.WindowsIdentity]::GetCurrent()
$isAdmin = ([Security.Principal.WindowsPrincipal]$id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
[pscustomobject]@{
  isAdmin = $isAdmin
  user    = $id.Name
  elevated_at = (Get-Date).ToString('s')
} | ConvertTo-Json -Compress
'@
[System.IO.File]::WriteAllText((Join-Path $JobsDir '01-self-test.ps1'), $selfTest, (New-Object System.Text.UTF8Encoding($false)))

$svcDemo = @'
# 10-service-restart.ps1 —— 模板：重启一个服务。把 <服务名> 换成真实的再放进本目录。
# 用法：elevate.ps1 -Op run -Job 10-service-restart.ps1
$name = '<服务名>'
if ($name -eq '<服务名>') { throw '先把 <服务名> 改成真实服务名' }
Restart-Service -Name $name -Force
(Get-Service -Name $name) | Select-Object Name, Status | ConvertTo-Json -Compress
'@
[System.IO.File]::WriteAllText((Join-Path $JobsDir '10-service-restart.ps1.example'), $svcDemo, (New-Object System.Text.UTF8Encoding($false)))

Write-Host '=== 3/4 注册计划任务 ===' -ForegroundColor Cyan
# 任务主体固定用系统自带的 powershell 5.1：路径稳定，不依赖任何沙箱/用户目录里的解释器。
# 三个脚本都已存为 UTF-8 with BOM，5.1 能正确解码中文（无 BOM 时 5.1 按 GBK 读，会直接语法报错）。
$ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
Write-Host "   解释器: $ps"
$action = New-ScheduledTaskAction -Execute $ps -Argument ('-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "{0}"' -f (Join-Path $Root 'elevated-run.ps1'))
$principal = New-ScheduledTaskPrincipal -UserId ("{0}\{1}" -f $env:USERDOMAIN, $env:USERNAME) -LogonType Interactive -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 10) -MultipleInstances IgnoreNew
Register-ScheduledTask -TaskName $TaskName -Action $action -Principal $principal -Settings $settings -Force `
  -Description '免 UAC 的提权通道：只执行 C:\Program Files\HolyMelody\jobs 下已批准的脚本。' | Out-Null
Write-Host "   $TaskName 已注册（最高权限、按需触发）"

Write-Host '=== 4/4 自检 ===' -ForegroundColor Cyan
New-Item -ItemType Directory -Path $QueueDir -Force | Out-Null
$jobFile = Join-Path $QueueDir 'job.json'
$resFile = Join-Path $QueueDir 'result.json'
if (Test-Path -LiteralPath $resFile) { Remove-Item -LiteralPath $resFile -Force }
[System.IO.File]::WriteAllText($jobFile, '{"op":"run","name":"01-self-test.ps1"}', (New-Object System.Text.UTF8Encoding($false)))
schtasks /run /tn $TaskName | Out-Null

$ok = $false
for ($i = 0; $i -lt 40; $i++) {
  Start-Sleep -Milliseconds 500
  if (Test-Path -LiteralPath $resFile) { $ok = $true; break }
}
if (-not $ok) {
  Write-Host '   自检超时：任务没跑起来或结果没落盘' -ForegroundColor Red
  Write-Host "   排查：schtasks /query /tn $TaskName /v /fo LIST" -ForegroundColor Yellow
  return
}

$res = Get-Content -LiteralPath $resFile -Raw -Encoding UTF8 | ConvertFrom-Json
Write-Host ('   提权={0}  用户={1}  耗时={2} ms' -f $res.isAdmin, $res.name, $res.durationMs) -ForegroundColor Green
if (-not $res.isAdmin) { Write-Host '   结果不是管理员，任务主体可能没生效' -ForegroundColor Red; return }

Write-Host ''
Write-Host '完成。之后调用方式：' -ForegroundColor Cyan
Write-Host '  pwsh -NoProfile -File elevate.ps1 -Op run -Job 01-self-test.ps1'
Write-Host '  pwsh -NoProfile -File elevate.ps1 -Op status'
Write-Host ''
Write-Host '新增提权动作 = 把脚本放进 C:\Program Files\HolyMelody\jobs\（需要管理员，再双击本文件的重装入口）'