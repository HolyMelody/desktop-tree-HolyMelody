<#
  setup-elevated-task.ps1 —— 只跑一次：建立「免 UAC 的提权通道」。

  做的事：
    1. 把 elevated-run.ps1 装到 C:\Program Files\HolyMelody\（只有管理员能写）
    2. 把本技能 scripts\jobs\ 下所有脚本同步到 C:\Program Files\HolyMelody\jobs\
    3. 注册计划任务 HolyMelody-AgentElevated（最高权限、按需触发）
    4. 自检：触发一次，读回结果（要求 isAdmin=true 且 exit=0）
    5. 收紧 ACL：Program Files 默认给 Authenticated Users 的 Modify 会让普通进程
       也能往 jobs 里丢脚本，等于绕过批准；这里改成只留 SYSTEM + Administrators
    6. 收尾自检：跑 doctor.ps1 -Group elevate，复核任务、运行器、结果与 ACL

  之后：任何提权动作都用 elevate.ps1 -Op run -Job <jobs 里的脚本名>，不再弹 UAC。

  新增一个提权动作：
    把脚本放进本技能 scripts\jobs\，再双击桌面入口 desktop\设置管理员任务.cmd 重装一次。
    重装会完整覆盖运行器与 jobs 目录，已有脚本不会被删（源目录里没有的才会留着）。

  直接双击 desktop\设置管理员任务.cmd，或
    pwsh -NoProfile -File setup-elevated-task.ps1
#>
$ErrorActionPreference = 'Stop'

$TaskName  = 'HolyMelody-AgentElevated'
$Root      = 'C:\Program Files\HolyMelody'
$JobsDir   = Join-Path $Root 'jobs'
$SrcRunner = Join-Path $PSScriptRoot 'elevated-run.ps1'
$SrcJobs   = Join-Path $PSScriptRoot 'jobs'
$QueueDir  = Join-Path $env:LOCALAPPDATA 'HolyMelody\elevate'

function Test-Admin {
  # 注意：Windows PowerShell 5.1 里 [WindowsPrincipal]$id 这种变量强转会得到 $null，
  # 必须用 New-Object 构造，否则 .IsInRole() 直接报「不能对 Null 值表达式调用方法」。
  $id = [Security.Principal.WindowsIdentity]::GetCurrent()
  (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

if (-not (Test-Admin)) {
  Write-Host '需要管理员权限，正在请求提权（只这一次）…' -ForegroundColor Yellow
  $exe = (Get-Process -Id $PID).Path
  $arg = '-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $PSCommandPath
  Start-Process -FilePath $exe -ArgumentList $arg -Verb RunAs
  return
}

Write-Host '=== 1/6 安装运行器 ===' -ForegroundColor Cyan
New-Item -ItemType Directory -Path $Root -Force | Out-Null
New-Item -ItemType Directory -Path $JobsDir -Force | Out-Null
Copy-Item -LiteralPath $SrcRunner -Destination (Join-Path $Root 'elevated-run.ps1') -Force
Write-Host "   $Root\elevated-run.ps1"

Write-Host '=== 2/6 同步批准脚本 ===' -ForegroundColor Cyan
if (-not (Test-Path -LiteralPath $SrcJobs)) { throw "缺少源目录：$SrcJobs" }
$src = @(Get-ChildItem -LiteralPath $SrcJobs -File | Where-Object { $_.Extension -in '.ps1', '.example' })
if ($src.Count -eq 0) { throw "源目录里没有可安装的脚本：$SrcJobs" }
foreach ($f in $src) {
  Copy-Item -LiteralPath $f.FullName -Destination (Join-Path $JobsDir $f.Name) -Force
  Write-Host ('   ' + $f.Name)
}

Write-Host '=== 3/6 注册计划任务 ===' -ForegroundColor Cyan
# 任务主体固定用系统自带的 powershell 5.1：路径稳定，不依赖任何沙箱/用户目录里的解释器。
# jobs 里的 .ps1 必须存为 UTF-8 with BOM，否则 5.1 按 GBK 解码中文会直接语法报错。
$ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
Write-Host "   解释器: $ps"
$action = New-ScheduledTaskAction -Execute $ps -Argument ('-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "{0}"' -f (Join-Path $Root 'elevated-run.ps1'))
$principal = New-ScheduledTaskPrincipal -UserId ("{0}\{1}" -f $env:USERDOMAIN, $env:USERNAME) -LogonType Interactive -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 10) -MultipleInstances IgnoreNew
Register-ScheduledTask -TaskName $TaskName -Action $action -Principal $principal -Settings $settings -Force `
  -Description '免 UAC 的提权通道：只执行 C:\Program Files\HolyMelody\jobs 下已批准的脚本。' | Out-Null
Write-Host "   $TaskName 已注册（最高权限、按需触发）"

Write-Host '=== 4/6 通道自检 ===' -ForegroundColor Cyan
New-Item -ItemType Directory -Path $QueueDir -Force | Out-Null
$jobFile = Join-Path $QueueDir 'job.json'
$resFile = Join-Path $QueueDir 'result.json'
if (Test-Path -LiteralPath $resFile) { Remove-Item -LiteralPath $resFile -Force }
[System.IO.File]::WriteAllText($jobFile, '{"op":"run","name":"01-self-test.ps1"}', (New-Object System.Text.UTF8Encoding($false)))
schtasks /run /tn $TaskName | Out-Null

$seen = $false
for ($i = 0; $i -lt 40; $i++) {
  Start-Sleep -Milliseconds 500
  if (Test-Path -LiteralPath $resFile) { $seen = $true; break }
}
if (-not $seen) {
  Write-Host '   自检超时：任务没跑起来或结果没落盘' -ForegroundColor Red
  Write-Host "   排查：schtasks /query /tn $TaskName /v /fo LIST" -ForegroundColor Yellow
  return
}

$res = Get-Content -LiteralPath $resFile -Raw -Encoding UTF8 | ConvertFrom-Json
Write-Host ('   提权={0}  exit={1}  耗时={2} ms' -f $res.isAdmin, $res.exit, $res.durationMs) -ForegroundColor Green
if (-not $res.isAdmin) { Write-Host '   结果不是管理员，任务主体可能没生效' -ForegroundColor Red; return }
if ($res.exit -ne 0) {
  Write-Host '   任务跑起来了，但批准脚本本身报错（看下面这段输出）' -ForegroundColor Red
  Write-Host ('   ' + $res.output) -ForegroundColor DarkGray
  return
}

Write-Host '=== 5/6 收紧 ACL ===' -ForegroundColor Cyan
$tight = Join-Path $SrcJobs '99-tighten-acl.ps1'
if (Test-Path -LiteralPath $tight) {
  & $tight | ForEach-Object { Write-Host ('   ' + $_) }
} else {
  Write-Host '   跳过：没有 99-tighten-acl.ps1' -ForegroundColor Yellow
}

Write-Host '=== 6/6 装机自检 ===' -ForegroundColor Cyan
$doctor = Join-Path $PSScriptRoot 'doctor.ps1'
if (Test-Path -LiteralPath $doctor) {
  # 只查提权一组：任务、运行器、上次结果、批准目录 ACL。自检失败不回滚安装，只把问题亮出来。
  & $ps -NoProfile -NonInteractive -File $doctor -Group elevate -Quiet
  if ($LASTEXITCODE -ne 0) {
    Write-Host '   自检有 FAIL：pwsh -NoProfile -File scripts\doctor.ps1 看逐项读数' -ForegroundColor Red
  }
} else {
  Write-Host '   跳过：没有 doctor.ps1' -ForegroundColor Yellow
}

Write-Host ''
Write-Host '完成。之后调用方式：' -ForegroundColor Cyan
Write-Host '  pwsh -NoProfile -File elevate.ps1 -Op run -Job 01-self-test.ps1'
Write-Host '  pwsh -NoProfile -File elevate.ps1 -Op status'
Write-Host ''
Write-Host '新增提权动作 = 把脚本放进本技能 scripts\jobs\，再双击 desktop\设置管理员任务.cmd 重装一次。'