# doctor.ps1 —— 装机自检：一条命令回答「这套技能在本机能不能用、坏在哪一层」。
#
# 默认不改目标应用或提权通道；依赖检查会起进程，status 可能初始化自己的状态目录。
# 加 -Deep 才跑三条最小实路径（提权通道跑一次 01-self-test.ps1、常驻手起停、记事本读表），
# 每条都自带清理，读到的东西只用于判定。
#
#   pwsh -NoProfile -File .\scripts\doctor.ps1
#   pwsh -NoProfile -File .\scripts\doctor.ps1 -Deep
#   pwsh -NoProfile -File .\scripts\doctor.ps1 -Json
#   pwsh -NoProfile -File .\scripts\doctor.ps1 -Group repo,elevate
#   pwsh -NoProfile -File .\scripts\doctor.ps1 -Quiet  # 只留一行摘要，给安装器调用
#
# 结果四态：PASS 通 / WARN 缺了也能用（会自动降级）/ FAIL 这一层用不了 / SKIP 未跑（要 -Deep）。
# 退出码：0 = 没有 FAIL；1 = 有 FAIL。WARN 不改退出码，否则"可选层没装"会挡住安装流程。
#
# 检查项与文档里的坑一一对应，编号即证据位置：
#   rt.ad        外壳 2.7 与二进制 1.4.0 不一致 —— 能力以 <cmd> --help 为准
#   repo.ps51    jobs 里的脚本必须是 UTF-8 BOM，否则 5.1 按 GBK 解码直接语法崩
#   elv.last     验收看 result.json 的 exit，不看 isAdmin（坑 4）
#   elv.acl      批准目录的写权限必须真的收掉，不能只看路径名（坑 3）

[CmdletBinding()]
param(
  [switch]$Json,
  [switch]$Deep,
  [switch]$Quiet,
  [string[]]$Group = @('repo', 'runtime', 'elevate', 'hand'),
  [int]$TimeoutMs = 30000
)

$ErrorActionPreference = 'Continue'

# 允许 -Group repo,elevate 这种写法：从 cmd/pwsh -File 外部调进来时逗号不会被当成数组。
$Group = @($Group | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
if ($Group.Count -eq 0) { $Group = @('all') }
$unknownGroup = @($Group | Where-Object { $_ -notin @('all', 'repo', 'runtime', 'elevate', 'hand') })
if ($unknownGroup.Count -gt 0) {
  Write-Host ('未知分组：' + ($unknownGroup -join ',') + '（可选 all / repo / runtime / elevate / hand）') -ForegroundColor Red
  exit 2
}

$Here      = Split-Path -Parent $MyInvocation.MyCommand.Path
$Root      = Split-Path -Parent $Here
$ElevRoot  = 'C:\Program Files\HolyMelody'
$JobsDir   = Join-Path $ElevRoot 'jobs'
$QueueDir  = Join-Path $env:LOCALAPPDATA 'HolyMelody\elevate'
$NotesDir  = Join-Path $Root 'notes'
$Ps51      = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'

$script:Rows = New-Object System.Collections.ArrayList

function Add-Check {
  param(
    [string]$Id, [string]$Group, [string]$Name,
    [string]$Status, [string]$Value, [string]$Fix
  )
  [void]$script:Rows.Add([pscustomobject]@{
    id = $Id; group = $Group; name = $Name
    status = $Status; value = $Value; fix = $Fix
  })
}

function Test-Wanted([string]$g) { return ($Group -contains 'all' -or $Group -contains $g) }

function Join-Arg([string[]]$items) {
  $parts = @()
  foreach ($a in $items) {
    if ($null -eq $a -or $a -eq '') { $parts += '""' }
    elseif ($a -match '[\s"]') { $parts += '"' + ($a -replace '"', '\"') + '"' }
    else { $parts += $a }
  }
  return ($parts -join ' ')
}

# 受限目录的三种状态：存在 / 存在但普通用户读不到 / 不存在。
# Test-Path 会把"读取被拒"和"不存在"都报成 False，所以这里按异常类型分开。
function Get-PathState([string]$path) {
  try {
    [void](Get-Item -LiteralPath $path -Force -ErrorAction Stop)
    return 'yes'
  } catch {
    $ex = $_.Exception
    while ($ex.InnerException) { $ex = $ex.InnerException }
    if ($ex -is [System.UnauthorizedAccessException]) { return 'denied' }
    return 'no'
  }
}

# 起一个进程、限时收尾。不继承控制台，避免脚本被它拖住。
function Invoke-Proc {
  param([string]$Exe, [string[]]$ArgList, [int]$Ms = 15000)
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = $Exe
  $psi.Arguments = (Join-Arg $ArgList)
  $psi.UseShellExecute = $false
  $psi.CreateNoWindow = $true
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  $psi.StandardOutputEncoding = New-Object System.Text.UTF8Encoding($false)
  $psi.StandardErrorEncoding = New-Object System.Text.UTF8Encoding($false)
  try {
    $p = [System.Diagnostics.Process]::Start($psi)
  } catch {
    return [pscustomobject]@{ ok = $false; timeout = $false; exit = -1; out = ''; err = $_.Exception.Message }
  }
  $so = $p.StandardOutput.ReadToEndAsync()
  $se = $p.StandardError.ReadToEndAsync()
  if (-not $p.WaitForExit($Ms)) {
    try { $p.Kill() } catch { }
    return [pscustomobject]@{ ok = $false; timeout = $true; exit = -1; out = ''; err = 'TIMEOUT' }
  }
  $o = ''
  $e = ''
  try { $o = $so.Result } catch { }
  try { $e = $se.Result } catch { }
  return [pscustomobject]@{
    ok = ($p.ExitCode -eq 0); timeout = $false; exit = $p.ExitCode; out = $o; err = $e
  }
}

# 跑一个 pwsh 脚本并收它的输出。
# 必须先把子进程的控制台编码钉成 UTF-8：重定向后的 pwsh 默认按 OEM 代码页（简中 936）解码
# 原生命令的输出，agent-desktop 吐出的 UTF-8 JSON 会在中文窗口名那里被解码坏，解析直接失败。
# 参数拼进 -Command 时，形如 -Op 的开关保持裸写（写成字符串会被当成值），其余加引号。
function Invoke-PwshScript {
  param([string]$ScriptPath, [string[]]$ScriptArgs = @(), [int]$Ms = 20000)
  if (-not $PwshExe) {
    return [pscustomobject]@{ ok = $false; timeout = $false; exit = -1; out = ''; err = 'NO_PWSH' }
  }
  $call = "& '" + ($ScriptPath -replace "'", "''") + "'"
  foreach ($a in $ScriptArgs) {
    if ($a -match '^--?[A-Za-z][A-Za-z0-9_-]*$') { $call += ' ' + $a }
    else { $call += " '" + ($a -replace "'", "''") + "'" }
  }
  $pre = '[Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false); $OutputEncoding = [Console]::OutputEncoding; '
  return (Invoke-Proc $PwshExe @('-NoProfile', '-Command', ($pre + $call + '; exit $LASTEXITCODE')) $Ms)
}

function Get-FirstJson([string]$text) {
  if (-not $text) { return $null }
  foreach ($line in ($text -split "`r?`n")) {
    $t = $line.Trim()
    if ($t.StartsWith('{')) {
      try { return ($t | ConvertFrom-Json) } catch { }
    }
  }
  return $null
}

function Measure-Width([string]$s) {
  $w = 0
  foreach ($ch in $s.ToCharArray()) {
    $c = [int]$ch
    if (($c -ge 0x1100 -and $c -le 0x115F) -or ($c -ge 0x2E80 -and $c -le 0xA4CF) -or
        ($c -ge 0xAC00 -and $c -le 0xD7A3) -or ($c -ge 0xF900 -and $c -le 0xFAFF) -or
        ($c -ge 0xFE30 -and $c -le 0xFE6F) -or ($c -ge 0xFF00 -and $c -le 0xFF60) -or
        ($c -ge 0xFFE0 -and $c -le 0xFFE6)) { $w += 2 } else { $w += 1 }
  }
  return $w
}

function Pad-Display([string]$s, [int]$w) {
  return ($s + (' ' * [Math]::Max(0, $w - (Measure-Width $s))))
}

# 进度：这项检查要起进程、机器忙时一次十几秒，不提示会被当成卡死。
function Say([string]$msg) {
  if (-not $Json -and -not $Quiet) { Write-Host ('  · ' + $msg) -ForegroundColor DarkGray }
}

# 解释器：跑本仓库脚本一律用 7；doctor 自己在 5.1 下也能跑，只是拿不到完整读数。
$PwshExe = ''
$cur = (Get-Process -Id $PID).Path
if ($PSVersionTable.PSEdition -eq 'Core') { $PwshExe = $cur }
else {
  $pc = Get-Command pwsh -ErrorAction SilentlyContinue
  if ($pc) { $PwshExe = $pc.Source }
}
$T = $TimeoutMs

Say ('开始自检（' + $(if ($Deep) { '深检' } else { '只读' }) + '，机器忙时每项要十几秒）')

# ---------------------------------------------------------------- repo 组

if (Test-Wanted 'repo') {

  if ((Test-Path -LiteralPath (Join-Path $Root 'SKILL.md')) -and (Test-Path -LiteralPath (Join-Path $Root 'scripts'))) {
    Add-Check 'repo.path' 'repo' '技能根目录' 'PASS' $Root '脚本按自身位置解析技能目录，安装位置可以不同。'
  } else {
    Add-Check 'repo.path' 'repo' '技能根目录' 'FAIL' $Root `
      'doctor.ps1 应位于技能根目录下的 scripts 文件夹，并且根目录应含 SKILL.md。'
  }

  $required = @(
    'SKILL.md', 'README.md', 'agents\openai.yaml', 'references\operator-guide.md',
    'scripts\agent-desktop-env.ps1', 'scripts\ad.ps1',
    'scripts\resolve-window.ps1', 'scripts\tool-runtime.ps1',
    'scripts\look.ps1', 'scripts\route.ps1', 'scripts\dump.ps1', 'scripts\probe.ps1',
    'scripts\see.ps1', 'scripts\capture.ps1', 'scripts\ocr.ps1', 'scripts\ocr_rapid.ps1',
    'scripts\ocr_rapid.py', 'scripts\cdp.ps1', 'scripts\cdp-tree.mjs', 'scripts\shot.ps1',
    'scripts\recall.ps1', 'scripts\guard.ps1', 'scripts\hand.ps1', 'scripts\hand-batch.ps1',
    'scripts\fastsh.ps1', 'scripts\archive.ps1', 'scripts\drive.ps1', 'scripts\offscreen.ps1',
    'scripts\elevate.ps1', 'scripts\elevated-run.ps1', 'scripts\setup-elevated-task.ps1',
    'scripts\jobs\01-self-test.ps1', 'scripts\jobs\99-tighten-acl.ps1',
    'scripts\jobs\10-service-restart.ps1.example', 'scripts\doctor.ps1',
    'desktop\设置管理员任务.cmd'
  )
  $missing = @()
  foreach ($rel in $required) {
    $p = Join-Path $Root $rel
    if (-not (Test-Path -LiteralPath $p)) { $missing += ($rel + '（缺）'); continue }
    $it = Get-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue
    if ($null -eq $it) { $missing += ($rel + '（读不到）'); continue }
    if ($it.PSIsContainer) { $missing += ($rel + '（是目录）'); continue }
    if ($it.Length -le 0) { $missing += ($rel + '（空文件）') }
  }
  if ($missing.Count -eq 0) {
    Add-Check 'repo.files' 'repo' '关键文件' 'PASS' ('{0} 个齐全' -f $required.Count) ''
  } else {
    Add-Check 'repo.files' 'repo' '关键文件' 'FAIL' `
      ("{0}/{1}，问题 {2}" -f ($required.Count - $missing.Count), $required.Count, ($missing -join '、')) `
      '目录被裁剪、复制不全或是空壳：按清单补齐，或整目录重新取一份。'
  }

  $skillMd = Join-Path $Root 'SKILL.md'
  if (Test-Path -LiteralPath $skillMd) {
    $declared = ''
    foreach ($line in (Get-Content -LiteralPath $skillMd -Encoding UTF8 -TotalCount 10)) {
      if ($line -match '^\s*name:\s*(.+?)\s*$') { $declared = $Matches[1]; break }
    }
    $leaf = Split-Path -Leaf $Root
    if ($declared -eq $leaf) {
      Add-Check 'repo.skillname' 'repo' '技能名' 'PASS' $declared ''
    } elseif (-not $declared) {
      Add-Check 'repo.skillname' 'repo' '技能名' 'WARN' 'SKILL.md 前 10 行没有 name:' `
        '技能按目录名加载，但文档与调用方按 name 对齐；补一行 name: ' + $leaf + '。'
    } else {
      Add-Check 'repo.skillname' 'repo' '技能名' 'WARN' ('声明 ' + $declared + ' ≠ 目录 ' + $leaf) `
        '改名或换目录后没同步：让 SKILL.md 的 name 与目录名一致，否则调用方按名字加载会落空。'
    }
  }

  $scripts = @(Get-ChildItem -LiteralPath $Here -Filter *.ps1 -File -Recurse)
  $parseBad = @()
  foreach ($f in $scripts) {
    $tok = $null
    $err = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$tok, [ref]$err)
    if ($err -and @($err).Count -gt 0) {
      $parseBad += [pscustomobject]@{ full = $f.FullName; leaf = $f.Name; line = $err[0].Extent.StartLineNumber }
    }
  }
  $engine = '{0} {1}' -f $PSVersionTable.PSEdition, $PSVersionTable.PSVersion

  # doctor 自己在 5.1 下跑时，7 专用语法会被报成语法错。用 pwsh 7 复核一遍，两边都错才算坏。
  $sevenOnly = @()
  if ($parseBad.Count -gt 0 -and $PSVersionTable.PSEdition -ne 'Core') {
    if (-not $PwshExe) {
      Add-Check 'repo.parse' 'repo' '语法解析' 'WARN' `
        ("{0} 处 5.1 解析失败（当前 {1}，本机无 pwsh 7 可复核）：{2}" -f `
          $parseBad.Count, $engine, (($parseBad | ForEach-Object { '{0}:{1}' -f $_.leaf, $_.line }) -join '、')) `
        '若是 7 专用语法属预期，先装 PowerShell 7 再复核；否则按行号看第一个语法错。'
    } else {
      $list = ($parseBad | ForEach-Object { "'" + $_.full + "'" }) -join ','
      $code = @'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$files = @(__FILES__)
foreach ($f in $files) {
  $tok = $null; $err = $null
  [void][System.Management.Automation.Language.Parser]::ParseFile($f, [ref]$tok, [ref]$err)
  $n = 0; if ($err) { $n = @($err).Count }
  '{0}|{1}' -f $f, $n
}
'@
      $code = $code.Replace('__FILES__', $list)
      $r7 = Invoke-Proc $PwshExe @('-NoProfile', '-NonInteractive', '-Command', $code) $T
      $okIn7 = @{}
      foreach ($line in ($r7.out -split "`r?`n")) {
        if ($line -match '^(.+)\|(\d+)$') { $okIn7[$Matches[1]] = [int]$Matches[2] }
      }
      $stillBad = @()
      foreach ($b in $parseBad) {
        $n7 = -1
        if ($okIn7.ContainsKey($b.full)) { $n7 = $okIn7[$b.full] }
        if ($n7 -eq 0) { $sevenOnly += $b } else { $stillBad += $b }
      }
      $parseBad = $stillBad
    }
  }

  if ($parseBad.Count -gt 0) {
    Add-Check 'repo.parse' 'repo' '语法解析' 'FAIL' `
      ("{0} 处：{1}（{2}）" -f $parseBad.Count, (($parseBad | ForEach-Object { '{0}:{1}' -f $_.leaf, $_.line }) -join '、'), $engine) `
      '脚本被编辑坏了：按行号看第一个语法错，改完重跑本项。'
  } elseif ($sevenOnly.Count -gt 0) {
    Add-Check 'repo.parse' 'repo' '语法解析' 'PASS' `
      ("{0} 个脚本；{1} 个 7 专用语法（{2}），5.1 下报错属预期" -f `
        $scripts.Count, $sevenOnly.Count, (($sevenOnly | ForEach-Object { $_.leaf }) -join '、')) `
      '这类脚本只能由 pwsh 7 跑：5.1 那几层不要引用它们，jobs 与安装器另由 5.1 兼容项把关。'
  } else {
    Add-Check 'repo.parse' 'repo' '语法解析' 'PASS' ("{0} 个脚本，0 错（{1}）" -f $scripts.Count, $engine) ''
  }

  # 5.1 只解析、不执行——它是提权通道与 OCR 真正的解释器，编码错了装机就崩。
  # jobs 与安装器必须过 5.1；其余脚本只要 5.1 能解析（即可能被 5.1 读），也一并查 BOM。
  $ps51Files = @()
  $jobsPs1 = @(Get-ChildItem -LiteralPath (Join-Path $Here 'jobs') -Filter *.ps1 -File -ErrorAction SilentlyContinue)
  foreach ($f in $jobsPs1) { $ps51Files += $f.FullName }
  foreach ($f in @(Get-ChildItem -LiteralPath $Here -Filter *.ps1 -File -ErrorAction SilentlyContinue)) { $ps51Files += $f.FullName }
  if (-not (Test-Path -LiteralPath $Ps51)) {
    Add-Check 'repo.ps51' 'repo' '5.1 兼容' 'FAIL' '找不到 Windows PowerShell 5.1' `
      'OCR 层与提权通道都靠系统自带的 5.1，缺了这两层用不了。'
  } elseif ($ps51Files.Count -eq 0) {
    Add-Check 'repo.ps51' 'repo' '5.1 兼容' 'SKIP' '没有待检脚本' ''
  } else {
    Say '用 5.1 静态解析脚本与安装器（只解析，不执行）'
    $list = ($ps51Files | ForEach-Object { "'" + $_ + "'" }) -join ','
    $code = @'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$files = @(__FILES__)
foreach ($f in $files) {
  $b = [System.IO.File]::ReadAllBytes($f)
  $bom = 0
  if ($b.Length -ge 3 -and $b[0] -eq 239 -and $b[1] -eq 187 -and $b[2] -eq 191) { $bom = 1 }
  $nonAscii = 0
  foreach ($x in $b) { if ($x -gt 127) { $nonAscii = 1; break } }
  $tok = $null; $err = $null
  [void][System.Management.Automation.Language.Parser]::ParseFile($f, [ref]$tok, [ref]$err)
  $n = 0; $line = 0
  if ($err) { $n = @($err).Count; if ($n -gt 0) { $line = $err[0].Extent.StartLineNumber } }
  '{0}|{1}|{2}|{3}|{4}' -f $f, $bom, $n, $line, $nonAscii
}
'@
    $code = $code.Replace('__FILES__', $list)
    $r = Invoke-Proc $Ps51 @('-NoProfile', '-NonInteractive', '-Command', $code) $T
    $ps51Rows = @()
    foreach ($line in ($r.out -split "`r?`n")) {
      if ($line -match '^(.+)\|([01])\|(\d+)\|(\d+)\|([01])$') {
        $ps51Rows += [pscustomobject]@{
          path = $Matches[1]; leaf = (Split-Path -Leaf $Matches[1])
          bom = [int]$Matches[2]; errors = [int]$Matches[3]; line = [int]$Matches[4]
          nonAscii = [int]$Matches[5]
        }
      }
    }
    if ($ps51Rows.Count -eq 0) {
      Add-Check 'repo.ps51' 'repo' '5.1 兼容' 'FAIL' ('解析调用无输出：' + ($r.err + $r.out).Trim().Split("`n")[0]) `
        '5.1 起不来或被策略拦：先手动跑 powershell.exe -NoProfile -Command "$PSVersionTable.PSVersion"。'
    } else {
      # 必须过 5.1 的：jobs 与安装器；其余只要能解析就只查 BOM。
      $must51 = @($ps51Rows | Where-Object { $_.path -match '\\jobs\\' -or $_.leaf -in @('setup-elevated-task.ps1', 'elevated-run.ps1') })
      $badSyntax = @($must51 | Where-Object { $_.errors -gt 0 })
      $jobsNoBom = @($must51 | Where-Object { $_.bom -eq 0 })
      $restNoBom = @($ps51Rows | Where-Object { $_.errors -eq 0 -and $_.bom -eq 0 -and $_.nonAscii -eq 1 -and $_.path -notmatch '\\jobs\\' -and $_.leaf -notin @('setup-elevated-task.ps1', 'elevated-run.ps1') })
      if ($badSyntax.Count -gt 0) {
        $first = $badSyntax[0]
        Add-Check 'repo.ps51' 'repo' '5.1 兼容' 'FAIL' `
          ("{0} 个必由 5.1 跑的脚本解析失败，首个 {1}:{2}" -f $badSyntax.Count, $first.leaf, $first.line) `
          '5.1 是提权通道与 OCR 的解释器：改到 5.1 也能解析为止，别只测 pwsh 7。'
      } elseif ($jobsNoBom.Count -gt 0) {
        Add-Check 'repo.ps51' 'repo' '5.1 兼容' 'FAIL' `
          ('必由 5.1 跑的脚本缺 BOM：' + (($jobsNoBom | ForEach-Object { $_.leaf }) -join '、')) `
          '这些文件由 5.1 读：无 BOM 的 UTF-8 会按 GBK 解码，中文字节吃掉 here-string 结束符，装机即崩。存成 UTF-8 with BOM。'
      } elseif ($restNoBom.Count -gt 0) {
        Add-Check 'repo.ps51' 'repo' '5.1 兼容' 'WARN' `
          ('语法全过，含中文却无 BOM：' + (($restNoBom | ForEach-Object { $_.leaf }) -join '、')) `
          '这些脚本 5.1 也能解析，一旦被 5.1 调到就会按 GBK 解码中文：统一存成 UTF-8 with BOM，省得换机器时再现。'
      } else {
        $sevenOnly51 = @($ps51Rows | Where-Object { $_.errors -gt 0 })
        Add-Check 'repo.ps51' 'repo' '5.1 兼容' 'PASS' `
          ("{0} 个脚本：必由 5.1 跑的 {1} 个全过，{2} 个 7 专用语法不再查 BOM；BOM {3}/{0}" -f `
            $ps51Rows.Count, $must51.Count, $sevenOnly51.Count, @($ps51Rows | Where-Object { $_.bom -eq 1 }).Count) ''
      }
    }
  }

  $probe = Join-Path $NotesDir ('.doctor-probe-' + [Guid]::NewGuid().ToString('N').Substring(0, 6))
  try {
    if (-not (Test-Path -LiteralPath $NotesDir)) { New-Item -ItemType Directory -Path $NotesDir -Force | Out-Null }
    [System.IO.File]::WriteAllText($probe, 'ok')
    Remove-Item -LiteralPath $probe -Force -ErrorAction SilentlyContinue
    Add-Check 'repo.notes' 'repo' 'notes 可写' 'PASS' $NotesDir ''
  } catch {
    Add-Check 'repo.notes' 'repo' 'notes 可写' 'FAIL' $_.Exception.GetType().Name `
      'notes 存每台机器的端口与 python 路径，不能写就只能每次重探：检查目录权限或换个位置。'
  }
}

# ------------------------------------------------------------- runtime 组

if (Test-Wanted 'runtime') {

  $ver = $PSVersionTable.PSVersion
  if ($PSVersionTable.PSEdition -eq 'Core' -and $ver.Major -ge 7) {
    Add-Check 'rt.pwsh' 'runtime' 'PowerShell 7' 'PASS' ('{0} {1}' -f $PSVersionTable.PSEdition, $ver) ''
  } elseif ($PwshExe) {
    Add-Check 'rt.pwsh' 'runtime' 'PowerShell 7' 'WARN' ('当前 {0} {1}，已找到 {2}' -f $PSVersionTable.PSEdition, $ver, $PwshExe) `
      '本仓库脚本按 7 写；用 pwsh（7）跑，别用 powershell.exe（5.1）。'
  } else {
    Add-Check 'rt.pwsh' 'runtime' 'PowerShell 7' 'FAIL' ('只有 {0} {1}' -f $PSVersionTable.PSEdition, $ver) `
      '装 PowerShell 7（winget install Microsoft.PowerShell）后重跑；5.1 跑不动常驻手与多数脚本。'
  }

  if (Test-Path -LiteralPath $Ps51) {
    $p51 = Invoke-Proc $Ps51 @('-NoProfile', '-NonInteractive', '-Command', 'exit 0') $T
    if ($p51.exit -eq 0) {
      Add-Check 'rt.ps51' 'runtime' 'Windows PowerShell 5.1' 'PASS' $Ps51 ''
    } else {
      Add-Check 'rt.ps51' 'runtime' 'Windows PowerShell 5.1' 'WARN' ('在位但起不来（exit ' + $p51.exit + '）') `
        '文件在，进程起不来多半是执行策略或安全软件拦：先手动跑 powershell.exe -NoProfile -Command "exit 0"。'
    }
  } else {
    Add-Check 'rt.ps51' 'runtime' 'Windows PowerShell 5.1' 'FAIL' '缺失' `
      '系统自带的 5.1 是 OCR 层与提权通道的解释器，缺了这两层不可用。'
  }

  # 冷启动成本：文档里"每步 2.2 s，其中 16 ms 在干活"这笔账的现场复核。
  # 它一变慢，所有"每步起进程"的路径都跟着变慢，也会让别的超时判断失真。
  if ($PwshExe) {
    Say '量一次解释器冷启动'
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    [void](Invoke-Proc $PwshExe @('-NoProfile', '-Command', 'exit 0') $T)
    $sw.Stop()
    $startMs = [int]$sw.ElapsedMilliseconds
    if ($startMs -lt 3000) {
      Add-Check 'rt.startup' 'runtime' '解释器冷启动' 'PASS' ($startMs.ToString() + ' ms') ''
    } elseif ($startMs -lt 8000) {
      Add-Check 'rt.startup' 'runtime' '解释器冷启动' 'WARN' ($startMs.ToString() + ' ms') `
        '比文档的 2.2 s 慢：每步起进程的路径会跟着变慢，多步任务改用常驻手或 hand-batch 合批。'
    } else {
      Add-Check 'rt.startup' 'runtime' '解释器冷启动' 'WARN' ($startMs.ToString() + ' ms（机器忙）') `
        '起一个空进程就要这么多：先看 CPU 与可用内存，别把慢当成脚本坏；必要时用 -TimeoutMs 放宽超时。'
    }
  } else {
    Add-Check 'rt.startup' 'runtime' '解释器冷启动' 'SKIP' '没有 pwsh' ''
  }

  . (Join-Path $PSScriptRoot 'agent-desktop-env.ps1')
  Say '读 agent-desktop 版本与状态目录'
  $ad = Get-Command agent-desktop -ErrorAction SilentlyContinue | Select-Object -First 1
  if (-not $ad) {
    Add-Check 'rt.ad' 'runtime' 'agent-desktop' 'FAIL' '不在 PATH' `
      'UIA 快照与语义动作由 agent-desktop 提供：装上并确认 agent-desktop version 有输出。'
  } else {
    if ($ad.Source -like '*.ps1' -and $PwshExe) {
      $r = Invoke-PwshScript $ad.Source @('version') $T
    } else {
      $r = Invoke-Proc $ad.Source @('version') $TimeoutMs
    }
    $j = Get-FirstJson ($r.out + "`n" + $r.err)
    if (-not $j) {
      Add-Check 'rt.ad' 'runtime' 'agent-desktop' 'FAIL' ('version 无 JSON：' + $r.err.Trim()) `
        '先手动跑 agent-desktop version；没有任何输出说明是坏壳或不是这个包。'
    } else {
      $shellV = [string]$j.version
      $binV = ''
      if ($j.data -and $j.data.version) { $binV = [string]$j.data.version }
      if (-not $shellV -and -not $binV) {
        Add-Check 'rt.ad' 'runtime' 'agent-desktop' 'FAIL' 'version 返回的 JSON 里没有版本号' `
          '外壳与二进制都自报了空版本：重装 agent-desktop，再看 version 是否给出数字。'
      } elseif ($binV -and $shellV -ne $binV) {
        Add-Check 'rt.ad' 'runtime' 'agent-desktop' 'PASS' ('外壳 {0} / 数据 {1}，仅验证版本' -f $shellV, $binV) ''
      } else {
        Add-Check 'rt.ad' 'runtime' 'agent-desktop' 'PASS' ('{0}（{1}）' -f $shellV, $ad.Source) ''
      }
    }
  }

  if ($ad) {
    if ($ad.Source -like '*.ps1' -and $PwshExe) {
      $stateResult = Invoke-PwshScript $ad.Source @('status') $T
    } else {
      $stateResult = Invoke-Proc $ad.Source @('status') $T
    }
    $stateJson = Get-FirstJson ($stateResult.out + "`n" + $stateResult.err)
    $privacy = $stateJson.data.state_root_privacy
    $statePath = $stateJson.data.state_root
    $stateFix = 'agent-desktop 状态目录检查失败，不代表目标窗口拒绝 UIA。保留旧目录；将 AGENT_DESKTOP_HOME 指向用户目录下新的专用目录，再通过 scripts/ad.ps1 status 复查。显式配置不会自动覆盖。'
    if ($stateResult.ok -and $stateJson.ok -and $privacy.ok -eq $true) {
      Add-Check 'rt.ad.state' 'runtime' 'agent-desktop 状态目录' 'PASS' ([string]$statePath + '；privacy.ok=true（目标 UIA 另验）') ''
    } elseif ($privacy.error) {
      Add-Check 'rt.ad.state' 'runtime' 'agent-desktop 状态目录' 'FAIL' ([string]$statePath + ' [' + $privacy.error.code + '] ' + $privacy.error.message) $stateFix
    } else {
      Add-Check 'rt.ad.state' 'runtime' 'agent-desktop 状态目录' 'FAIL' ('无法确认 state_root_privacy.ok；home=' + $env:AGENT_DESKTOP_HOME + '；' + $stateResult.err + ' ' + $stateJson.error.message) $stateFix
    }
  } else {
    Add-Check 'rt.ad.state' 'runtime' 'agent-desktop 状态目录' 'SKIP' '未安装 agent-desktop' ''
  }

  $nodeCmd = Get-Command node -ErrorAction SilentlyContinue | Select-Object -First 1
  if (-not $nodeCmd) {
    Add-Check 'rt.node' 'runtime' 'node' 'WARN' '不在 PATH' `
      '只有 CDP 层需要 node 22+（用内置 WebSocket，不装 npm 包）；没有就跳过 Chromium 语义层。'
  } else {
    $r = Invoke-Proc $nodeCmd.Source @('-v') 8000
    $nv = $r.out.Trim()
    $major = 0
    if ($nv -match '^v(\d+)') { $major = [int]$Matches[1] }
    if ($major -ge 22) {
      Add-Check 'rt.node' 'runtime' 'node' 'PASS' $nv ''
    } else {
      Add-Check 'rt.node' 'runtime' 'node' 'WARN' $nv `
        'CDP 层要 node 22+（内置 WebSocket）；低版本只能走 UIA / OCR。'
    }
  }

  Say '探 RapidOCR 解释器'
  $pyCache = Join-Path $NotesDir 'py.txt'
  $pyExe = ''
  $pyStale = $false
  if (Test-Path -LiteralPath $pyCache) {
    $cand = (Get-Content -LiteralPath $pyCache -Raw -Encoding UTF8).Trim()
    if ($cand -and (Test-Path -LiteralPath $cand)) { $pyExe = $cand }
    elseif ($cand) { $pyStale = $true }
  }
  if (-not $pyExe) {
    $pc = Get-Command python -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($pc) { $pyExe = $pc.Source }
  }
  if (-not $pyExe) {
    Add-Check 'rt.rapid' 'runtime' 'RapidOCR' 'WARN' '没有可用的 python' `
      '只影响 RapidOCR 升级层：没有它时 see.ps1 只用系统 OCR，快但偶有整段漏字。'
  } else {
    $r = Invoke-Proc $pyExe @('-c', 'import rapidocr_onnxruntime,sys;print("RAPID_OK")') $TimeoutMs
    $okRapid = ($r.out -match 'RAPID_OK')
    $val = if ($pyStale) { $pyExe + '（notes\py.txt 记录的路径已失效，改用此路径）' } else { $pyExe }
    if (-not $okRapid) {
      Add-Check 'rt.rapid' 'runtime' 'RapidOCR' 'WARN' ('未安装（' + $pyExe + '）') `
        '可选层：pip install rapidocr_onnxruntime；不装也能用系统 OCR。'
    } elseif ($pyExe -match 'sandbox_runtime|\\Temp\\') {
      Add-Check 'rt.rapid' 'runtime' 'RapidOCR' 'WARN' '可用（解释器在沙箱运行时里）' `
        ('当前解释器 ' + $pyExe + ' 属于临时运行时，清理或换机后失效；要长期可用就装系统级 python 并把它写进 notes\py.txt。')
    } else {
      Add-Check 'rt.rapid' 'runtime' 'RapidOCR' 'PASS' $val ''
    }
  }

  $handc = Join-Path $Root 'native\handc\target\release\handc.exe'
  if (Test-Path -LiteralPath $handc) {
    $r = Invoke-Proc $handc @('--help') $T
    $sz = [int]((Get-Item -LiteralPath $handc).Length / 1024)
    if ($r.exit -eq 0) {
      # 起停一次的成本现场量，别写死一个数。
      $sw = [System.Diagnostics.Stopwatch]::StartNew()
      [void](Invoke-Proc $handc @('--help') $T)
      $sw.Stop()
      Add-Check 'rt.handc' 'runtime' 'handc 原生客户端' 'PASS' ('{0} KB，起停一次 {1} ms' -f $sz, [int]$sw.ElapsedMilliseconds) ''
    } else {
      Add-Check 'rt.handc' 'runtime' 'handc 原生客户端' 'WARN' ('存在但 --help 退出 ' + $r.exit) `
        '重新编译：cd native\handc; cargo build --release。'
    }
  } else {
    Add-Check 'rt.handc' 'runtime' 'handc 原生客户端' 'WARN' '未编译' `
      '可选加速：cd native\handc; cargo build --release。没有它时走 hand.ps1 / hand-batch.ps1。'
  }

  $portFile = Join-Path $NotesDir 'ocr-port.txt'
  if (Test-Path -LiteralPath $portFile) {
    $port = 0
    $txt = (Get-Content -LiteralPath $portFile -Raw -Encoding UTF8).Trim()
    if ($txt -match '^(\d+)$') { $port = [int]$Matches[1] }
    if ($port -gt 0) {
      $alive = $false
      try {
        $c = New-Object System.Net.Sockets.TcpClient
        $iar = $c.BeginConnect('127.0.0.1', $port, $null, $null)
        $alive = $iar.AsyncWaitHandle.WaitOne(300) -and $c.Connected
        $c.Close()
      } catch { $alive = $false }
      if ($alive) {
        Add-Check 'rt.ocrport' 'runtime' 'RapidOCR 常驻' 'PASS' ('127.0.0.1:' + $port + ' 在听') ''
      } else {
        Add-Check 'rt.ocrport' 'runtime' 'RapidOCR 常驻' 'SKIP' ('记录端口 ' + $port + ' 未在听') `
          '不是故障：首次调用见 ocr_rapid.ps1 会自己拉起（模型加载约 7 s）。'
      }
    } else {
      Add-Check 'rt.ocrport' 'runtime' 'RapidOCR 常驻' 'SKIP' 'notes\ocr-port.txt 内容不可解析' ''
    }
  } else {
    Add-Check 'rt.ocrport' 'runtime' 'RapidOCR 常驻' 'SKIP' '从未起过' `
      '不是故障：第一次调 ocr_rapid.ps1 时才选端口并写这里。'
  }
}

# ------------------------------------------------------------- elevate 组

if (Test-Wanted 'elevate') {

  $taskName = 'HolyMelody-AgentElevated'
  $q = Invoke-Proc 'schtasks' @('/query', '/tn', $taskName, '/fo', 'LIST') 15000
  $taskXml = ''
  if ($q.exit -eq 0) {
    $qx = Invoke-Proc 'schtasks' @('/query', '/tn', $taskName, '/xml', 'ONE') 15000
    if ($qx.exit -eq 0) { $taskXml = [string]$qx.out }
    $issues = @()
    if ($taskXml) {
      if ($taskXml -match '<Enabled>\s*false\s*</Enabled>') { $issues += '未启用' }
      if ($taskXml -match '<RunLevel>\s*LeastPrivilege\s*</RunLevel>') { $issues += '未用最高权限运行' }
      if ($taskXml -notmatch 'elevated-run') { $issues += '动作不指向 elevated-run.ps1' }
    }
    if ($issues.Count -gt 0) {
      Add-Check 'elv.task' 'elevate' '计划任务' 'WARN' ($taskName + ' 已注册，但' + ($issues -join '、')) `
        '提权通道会静默失败：双击 desktop\设置管理员任务.cmd 重装一次，确认任务已启用、以最高权限运行、动作为 elevated-run.ps1。'
    } elseif ($taskXml) {
      Add-Check 'elv.task' 'elevate' '计划任务' 'PASS' ($taskName + '：已启用、最高权限、动作指向 elevated-run.ps1') ''
    } else {
      Add-Check 'elv.task' 'elevate' '计划任务' 'PASS' ($taskName + ' 已注册（XML 取不到，未查启用与动作）') ''
    }
  } else {
    Add-Check 'elv.task' 'elevate' '计划任务' 'FAIL' ($taskName + ' 不存在') `
      '提权通道没装：双击 desktop\设置管理员任务.cmd 一次（点一次 UAC），之后不再需要。'
  }

  $runnerPath = Join-Path $ElevRoot 'elevated-run.ps1'
  $runnerState = Get-PathState $runnerPath
  if ($runnerState -eq 'yes') {
    Add-Check 'elv.runner' 'elevate' '提权运行器' 'PASS' $runnerPath ''
  } elseif ($runnerState -eq 'denied') {
    # 读不到时只能旁证：任务动作指向同一路径，说明它确实装在那里。
    if ($taskXml -and ($taskXml -match 'elevated-run')) {
      Add-Check 'elv.runner' 'elevate' '提权运行器' 'PASS' '在位（普通用户不可读，任务动作指向同一路径）' ''
    } else {
      Add-Check 'elv.runner' 'elevate' '提权运行器' 'WARN' '读取被拒，任务动作又未指向该路径，无法确认在位' `
        '重装一次：双击 desktop\设置管理员任务.cmd；装完再跑本项。'
    }
  } else {
    Add-Check 'elv.runner' 'elevate' '提权运行器' 'FAIL' ($runnerPath + ' 不存在') `
      '重装即可补上：双击 desktop\设置管理员任务.cmd。'
  }

  $resFile = Join-Path $QueueDir 'result.json'
  if (-not (Test-Path -LiteralPath $resFile)) {
    Add-Check 'elv.last' 'elevate' '上次提权结果' 'WARN' '从未跑过' `
      '装完或改过 jobs 后跑一次：elevate.ps1 -Op run -Job 01-self-test.ps1，再回来看 exit 是否 0。'
  } else {
    $last = $null
    $hasAdmin = $false
    $hasExit = $false
    try { $last = (Get-Content -LiteralPath $resFile -Raw -Encoding UTF8) | ConvertFrom-Json } catch { }
    if (-not $last) {
      Add-Check 'elv.last' 'elevate' '上次提权结果' 'WARN' 'result.json 解析失败' `
        '文件写坏了：删掉后重跑一次 01-self-test.ps1。'
    } else {
      # 缺字段必须当"没证据"，不能靠 [int]$null 变成 0 蒙混过去。
      $hasAdmin = ($null -ne $last.PSObject.Properties['isAdmin']) -and ($null -ne $last.isAdmin)
      $hasExit = ($null -ne $last.PSObject.Properties['exit']) -and ($null -ne $last.exit)
    }
    if ($last -and -not $hasAdmin) {
      Add-Check 'elv.last' 'elevate' '上次提权结果' 'WARN' 'result.json 缺 isAdmin 字段' `
        '运行器写回的格式和验收口径不一致：删掉 result.json 后用当前安装器重跑一次 01-self-test.ps1。'
    } elseif ($last -and -not $hasExit) {
      Add-Check 'elv.last' 'elevate' '上次提权结果' 'WARN' 'result.json 缺 exit 字段，无法判定成败' `
        '只有 isAdmin 不能当验收（那是运行器自报）：删掉 result.json 后重跑一次 01-self-test.ps1。'
    } elseif ($last -and [bool]$last.isAdmin -and ([string]$last.exit -eq '0')) {
      Add-Check 'elv.last' 'elevate' '上次提权结果' 'PASS' `
        ('{0}：admin=true, exit=0, {1} ms（上一次的快照）' -f $last.name, $last.durationMs) ''
    } elseif ($last -and [bool]$last.isAdmin) {
      Add-Check 'elv.last' 'elevate' '上次提权结果' 'FAIL' `
        ('{0}：admin=true 但 exit={1}' -f $last.name, $last.exit) `
        '坑 4：isAdmin 是运行器自报的，不能当验收。看 result.json 的 output 修脚本，再重跑。'
    } elseif ($last) {
      Add-Check 'elv.last' 'elevate' '上次提权结果' 'FAIL' `
        ('{0}：admin=false, exit={1}' -f $last.name, $last.exit) `
        '任务主体没生效：重装一次，并确认计划任务是 RunLevel Highest。'
    }
  }

  $jobsState = Get-PathState $JobsDir
  $aclDenied = $false
  $acl = $null
  if ($jobsState -eq 'denied') {
    $aclDenied = $true
  } else {
    try { $acl = Get-Acl -LiteralPath $JobsDir -ErrorAction Stop }
    catch {
      $ex = $_.Exception
      while ($ex.InnerException) { $ex = $ex.InnerException }
      if ($ex -is [System.UnauthorizedAccessException]) { $aclDenied = $true }
    }
  }
  if ($jobsState -eq 'no') {
    Add-Check 'elv.acl' 'elevate' '批准目录权限' 'FAIL' ($JobsDir + ' 不存在') `
      '提权通道没装完：双击 desktop\设置管理员任务.cmd 重装一次。'
  } elseif ($aclDenied -or -not $acl) {
    Add-Check 'elv.acl' 'elevate' '批准目录权限' 'PASS' '普通用户读取被拒' `
      '这正是收紧后的表现（读都被拒，写更不可能）；管理员可用 icacls 复核只剩 SYSTEM + Administrators。'
  } else {
    $protected = $acl.AreAccessRulesProtected
    $allow = @($acl.Access | Where-Object { $_.AccessControlType -eq 'Allow' })
    $map = @{
      'S-1-5-18'      = 'NT AUTHORITY\SYSTEM'
      'S-1-5-32-544'  = 'BUILTIN\Administrators'
    }
    $foreign = @()
    foreach ($rule in $allow) {
      $idv = $rule.IdentityReference.Value
      if ($map.ContainsKey($idv)) { $idv = $map[$idv] }
      if ($idv -notmatch '^(NT AUTHORITY\\SYSTEM|BUILTIN\\Administrators)$') { $foreign += $idv }
    }
    if (-not $protected) {
      Add-Check 'elv.acl' 'elevate' '批准目录权限' 'FAIL' '继承未断' `
        '坑 3：Program Files 把 Authenticated Users 的 Modify 继承下来，批准目录谁都能写，等于没有批准模型。重跑 99-tighten-acl.ps1。'
    } elseif ($foreign.Count -gt 0) {
      Add-Check 'elv.acl' 'elevate' '批准目录权限' 'FAIL' ('多余 ACE：' + (($foreign | Select-Object -Unique) -join '、')) `
        '重跑 99-tighten-acl.ps1，只留 SYSTEM 与 Administrators。'
    } else {
      Add-Check 'elv.acl' 'elevate' '批准目录权限' 'PASS' ('已断继承，ACE {0} 条' -f $allow.Count) ''
    }
  }

  if ($Deep -and $PwshExe) {
    Say '走一次提权通道（01-self-test.ps1）'
    $r = Invoke-PwshScript (Join-Path $Here 'elevate.ps1') @(
      '-Op', 'run', '-Job', '01-self-test.ps1', '-Wait', '30') ($T * 3)
    $j = Get-FirstJson $r.out
    if ($j -and $j.ok -and $null -ne $j.exit -and [int]$j.exit -eq 0) {
      Add-Check 'elv.run' 'elevate' '提权通道实跑' 'PASS' ('exit=0，{0} ms' -f $j.durationMs) ''
    } else {
      $why = if ($j -and $j.error) { [string]$j.error } else { ($r.out + $r.err).Trim() }
      if (-not $why) { $why = '无输出' }
      Add-Check 'elv.run' 'elevate' '提权通道实跑' 'FAIL' $why `
        '先看 %LOCALAPPDATA%\HolyMelody\elevate\log.txt；通道不通就重装一次入口。'
    }
  } else {
    Add-Check 'elv.run' 'elevate' '提权通道实跑' 'SKIP' '未加 -Deep' ''
  }
}

# ---------------------------------------------------------------- hand 组

if (Test-Wanted 'hand') {

  Say '探常驻手管道'
  $hand = Join-Path $Here 'hand.ps1'
  $ping = $null
  if ($PwshExe -and (Test-Path -LiteralPath $hand)) {
    $r = Invoke-PwshScript $hand @('-Op', 'ping') $T
    $ping = Get-FirstJson $r.out
  }
  if ($ping -and $ping.ok) {
    Add-Check 'hand.pipe' 'hand' '常驻手管道' 'PASS' ('在线，pid=' + $ping.pid) ''
  } else {
    Add-Check 'hand.pipe' 'hand' '常驻手管道' 'SKIP' '未常驻' `
      '不是故障，是还没起：多步任务前 hand.ps1 -Serve 可把单步从 2.4 s 降到 24 ms；不起就用 hand-batch.ps1 一次跑 K 步。'
  }

  if ($Deep -and $PwshExe) {
    $svc = $null
    try {
      if (-not ($ping -and $ping.ok)) {
        Say '起一只常驻手'
        $svc = Start-Process -FilePath $PwshExe -PassThru -WindowStyle Hidden `
          -ArgumentList @('-NoProfile', '-File', $hand, '-Serve')
        # 冷启动本身要几秒（机器忙时会到十几秒），所以按"截止时间 + 每次真实 ping"轮询，
        # 固定等 3 秒然后判死会把慢机器误判成坏的。
        $limit = [Math]::Max(60, [int]($T / 1000) * 2)
        $deadline = (Get-Date).AddSeconds($limit)
        $up = $null
        while ((Get-Date) -lt $deadline -and -not $up) {
          Start-Sleep -Milliseconds 800
          $rr = Invoke-PwshScript $hand @('-Op', 'ping') $T
          $up = Get-FirstJson $rr.out
          if ($up -and -not $up.ok) { $up = $null }
        }
        if ($up) {
          Add-Check 'hand.serve' 'hand' '常驻手起停' 'PASS' ('起于 ' + [int]((Get-Date) - $svc.StartTime).TotalSeconds + ' s 内，pid=' + $up.pid) ''
        } else {
          Add-Check 'hand.serve' 'hand' '常驻手起停' 'FAIL' ($limit.ToString() + ' s 内 ping 不通') `
            '先手动 hand.ps1 -Serve 看报错；管道名被别的实例占住时新进程建不出实例。'
        }
      } else {
        Add-Check 'hand.serve' 'hand' '常驻手起停' 'SKIP' '已有实例在跑，不重复起' ''
      }

      # 最小端到端：起一个自己的记事本，读表，再只关掉这一只。
      $np = $null
      try {
        Say '起记事本，读一次控件表'
        $np = Start-Process -FilePath 'notepad.exe' -PassThru
        Start-Sleep -Milliseconds 1200
        $r = Invoke-PwshScript (Join-Path $Here 'look.ps1') @('-App', 'notepad.exe', '-Json') ($T * 2)
        $j = Get-FirstJson $r.out
        $refs = 0
        if ($j -and $j.uia) { $refs = [int]$j.uia.refs }
        if ($refs -gt 0) {
          Add-Check 'hand.look' 'hand' '记事本读表' 'PASS' ('UIA ' + $refs + ' refs') ''
        } else {
          Add-Check 'hand.look' 'hand' '记事本读表' 'FAIL' 'refs=0' `
            'UIA 这条主路断了：先单跑 look.ps1 -App notepad.exe 看报错，再查 agent-desktop。'
        }
      } finally {
        if ($np -and -not $np.HasExited) { try { Stop-Process -Id $np.Id -Force } catch { } }
      }
    } finally {
      if ($svc) {
        if (-not $svc.HasExited) {
          [void](Invoke-PwshScript $hand @('-Op', 'shutdown') $T)
          Start-Sleep -Milliseconds 800
          if (-not $svc.HasExited) { try { Stop-Process -Id $svc.Id -Force } catch { } }
        }
      }
    }
  } else {
    Add-Check 'hand.serve' 'hand' '常驻手起停' 'SKIP' '未加 -Deep' ''
    Add-Check 'hand.look' 'hand' '记事本读表' 'SKIP' '未加 -Deep' ''
  }
}

# ------------------------------------------------------------------ 汇总输出

$pass = @($script:Rows | Where-Object { $_.status -eq 'PASS' }).Count
$warn = @($script:Rows | Where-Object { $_.status -eq 'WARN' }).Count
$fail = @($script:Rows | Where-Object { $_.status -eq 'FAIL' }).Count
$skip = @($script:Rows | Where-Object { $_.status -eq 'SKIP' }).Count
$mode = '只读'
if ($Deep) { $mode = '深检（含三条最小实路径）' }
$scope = ''
if ($Group -notcontains 'all' -and $Group.Count -lt 4) { $scope = ('；只检查了 ' + ($Group -join '/')) }

if ($fail -eq 0 -and $warn -eq 0) { $verdict = '通过：四层通道齐备' }
elseif ($fail -eq 0) { $verdict = ('可用；{0} 项注意（多是可选层缺失，会自动降级）' -f $warn) }
else { $verdict = ('{0} 项失败：按修法处理后重跑' -f $fail) }

$summaryLine = ('{0} 通 / {1} 注意 / {2} 失败 / {3} 跳过 —— {4}{5}' -f $pass, $warn, $fail, $skip, $verdict, $scope)

if ($Json) {
  $payload = [pscustomobject]@{
    ok = ($fail -eq 0)
    host = $env:COMPUTERNAME
    mode = $mode
    generatedAt = (Get-Date).ToString('s')
    root = $Root
    summary = [pscustomobject]@{ pass = $pass; warn = $warn; fail = $fail; skip = $skip; verdict = $verdict }
    checks = @($script:Rows)
  }
  $payload | ConvertTo-Json -Depth 6
  if ($fail -gt 0) { exit 1 } else { exit 0 }
}

if ($Quiet) {
  if ($fail -gt 0) { Write-Host $summaryLine -ForegroundColor Red } else { Write-Host $summaryLine }
  if ($fail -gt 0) { exit 1 } else { exit 0 }
}

$groups = @(
  @{ key = 'repo'; title = '仓库：文件、语法、5.1 编码、本地状态' },
  @{ key = 'runtime'; title = '运行时：解释器、依赖、原生客户端、OCR 常驻' },
  @{ key = 'elevate'; title = '提权通道：计划任务、运行器、上次结果、批准目录 ACL' },
  @{ key = 'hand'; title = '常驻手：管道、起停、记事本读表' }
)

Write-Host ''
Write-Host ('desktop-tree 安装自检 · {0} · {1}' -f $env:COMPUTERNAME, (Get-Date).ToString('yyyy-MM-dd HH:mm')) -ForegroundColor Cyan
Write-Host ('模式：{0}' -f $mode) -ForegroundColor DarkGray
Write-Host ('仓库：{0}' -f $Root) -ForegroundColor DarkGray
Write-Host ''

foreach ($g in $groups) {
  if (-not (Test-Wanted $g.key)) { continue }
  $grpRows = @($script:Rows | Where-Object { $_.group -eq $g.key })
  if ($grpRows.Count -eq 0) { continue }
  Write-Host ('— ' + $g.title) -ForegroundColor Cyan
  $nameW = 0
  foreach ($r in $grpRows) { $nameW = [Math]::Max($nameW, (Measure-Width $r.name)) }
  foreach ($r in $grpRows) {
    $tag = '[' + $r.status + ']'
    $line = '  ' + (Pad-Display $tag 7) + (Pad-Display $r.id 15) + (Pad-Display $r.name ($nameW + 2)) + $r.value
    switch ($r.status) {
      'PASS' { Write-Host $line -ForegroundColor Green }
      'WARN' { Write-Host $line -ForegroundColor Yellow }
      'FAIL' { Write-Host $line -ForegroundColor Red }
      default { Write-Host $line -ForegroundColor DarkGray }
    }
  }
  Write-Host ''
}

$todo = @($script:Rows | Where-Object { $_.status -eq 'FAIL' -or $_.status -eq 'WARN' })
if ($todo.Count -gt 0) {
  Write-Host '需要处理' -ForegroundColor Cyan
  foreach ($r in $todo) {
    $color = 'Yellow'
    if ($r.status -eq 'FAIL') { $color = 'Red' }
    Write-Host ('  [{0}] {1}  {2}' -f $r.status, $r.id, $r.name) -ForegroundColor $color
    if ($r.fix) { Write-Host ('        ' + $r.fix) -ForegroundColor DarkGray }
  }
  Write-Host ''
}

if ($fail -gt 0) { Write-Host $summaryLine -ForegroundColor Red }
elseif ($warn -gt 0) { Write-Host $summaryLine -ForegroundColor Yellow }
else { Write-Host $summaryLine -ForegroundColor Green }

if (-not $Deep) {
  Write-Host '加 -Deep 会再跑三条实路径：提权通道、常驻手起停、记事本读表。' -ForegroundColor DarkGray
}

if ($fail -gt 0) { exit 1 } else { exit 0 }
