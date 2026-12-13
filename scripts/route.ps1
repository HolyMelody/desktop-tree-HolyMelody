<#
  route.ps1 — 判断一个窗口该走哪条观察通道，并给出实测代价。

  为什么需要它：UIA 的成本不在"返回多少字"，而在"遍历多大的树"。
  实测（2026-12-13，豆包 Electron 窗口，2262x1376）：
    skeleton  3.19 s / 2 节点 / 无 ref
    full -i   3.66 s / 82 refs / complete:false / identity_unproven
  Electron 的 UIA 树既慢又读不全，正确通道是 CDP。这个脚本把"该走哪层"
  的判断自动化，避免在 Electron 窗口上白等 5 秒再降级。

  用法：
    pwsh -NoProfile -File route.ps1 -Window w-348456106
    pwsh -NoProfile -File route.ps1 -App Doubao.exe -CdpPort 9222 -Json
#>
[CmdletBinding()]
param(
  [string]$Window,
  [string]$App,
  [int]$CdpPort = 9222,
  [int]$UiaTimeoutMs = 8000,
  [string]$Action,
  [switch]$Json
)

$ErrorActionPreference = 'Stop'
# ---------------- 0 号通道：能力表命中就直接走命令行，根本不进观测层 ----------------
# 判据是"这件事有没有确定的程序接口"，而不是"界面长什么样"。
# 表里只写本机实测确认过的解析方式；解析不到就诚实返回 available=false，不猜路径。
function Resolve-Cli([string]$name) {
  $n = $name.ToLower()
  switch ($n) {
    'word'   { $ok = Test-Path 'Registry::HKEY_CLASSES_ROOT\Word.Application'; return [pscustomobject]@{ action=$name; kind='com'; available=$ok; target=$(if($ok){'COM:Word.Application'}else{''}); hint='读/改 .docx、导出 PDF：$w=New-Object -ComObject Word.Application; $d=$w.Documents.Open($p); $d.Content.Text' } }
    'excel'  { $ok = Test-Path 'Registry::HKEY_CLASSES_ROOT\Excel.Application'; return [pscustomobject]@{ action=$name; kind='com'; available=$ok; target=$(if($ok){'COM:Excel.Application'}else{''}); hint='xlsx 读写与公式重算，优于模拟点击' } }
    'ppt'    { $ok = Test-Path 'Registry::HKEY_CLASSES_ROOT\PowerPoint.Application'; return [pscustomobject]@{ action=$name; kind='com'; available=$ok; target=$(if($ok){'COM:PowerPoint.Application'}else{''}); hint='pptx 批量改字，优于逐页点' } }
    'python' { $cmd = Get-Command python -ErrorAction SilentlyContinue; return [pscustomobject]@{ action=$name; kind='proc'; available=[bool]$cmd; target=$(if($cmd){$cmd.Source}else{''}); hint='脚本化批处理；注意 Source 为空时是 App Execution Alias，需实测能否跑' } }
    'node'   { $cmd = Get-Command node -ErrorAction SilentlyContinue; return [pscustomobject]@{ action=$name; kind='proc'; available=[bool]$cmd; target=$(if($cmd){$cmd.Source}else{''}); hint='node 脚本 / CDP 客户端' } }
    default {
      $cmd = Get-Command $name -ErrorAction SilentlyContinue
      $kind = 'proc'
      if (-not $cmd -and $n -eq '7z') { foreach ($p in @('C:\Program Files\7-Zip\7z.exe','E:\app\MinGW\bin\7z.exe')) { if (Test-Path $p) { return [pscustomobject]@{ action=$name; kind=$kind; available=$true; target=$p; hint='压缩/解包，别用界面点' } } } }
      return [pscustomobject]@{ action=$name; kind=$kind; available=[bool]$cmd; target=$(if($cmd){$cmd.Source}else{''}); hint='命令行一次到位，避免开界面' }
    }
  }
}

if ($Action) {
  $r = Resolve-Cli $Action
  $out = [pscustomobject]@{
    action = $r.action; kind = $r.kind; available = $r.available; target = $r.target
    channel = $(if ($r.available) { 'cli' } else { 'no-cli' })
    why = $(if ($r.available) { "能力表命中：$($r.target)；这条路径不读控件树、不碰指针，代价是一次进程或一次 COM 调用" } else { "本机没解析到 $($r.action)，退回观测层或换实现路径" })
    hint = $r.hint
  }
  if ($Json) { $out | ConvertTo-Json -Depth 3 } else {
    "动作   : {0} ({1})" -f $out.action, $out.kind
    "可用   : {0}  {1}" -f $out.available, $out.target
    "通道   : {0}" -f $out.channel
    "理由   : {0}" -f $out.why
    "用法   : {0}" -f $out.hint
  }
  return
}

# ---------------- 常驻手探测（管道在不在，决定要不要为每步付进程启动） ----------------
$handOk = $false; $handMs = -1
try {
  $swH = [Diagnostics.Stopwatch]::StartNew()
  $pc = New-Object System.IO.Pipes.NamedPipeClientStream('.', 'desktop-tree-hand', [System.IO.Pipes.PipeDirection]::InOut)
  $pc.Connect(300)
  $hw = New-Object System.IO.StreamWriter($pc, (New-Object System.Text.UTF8Encoding($false)))
  $hr = New-Object System.IO.StreamReader($pc, [System.Text.Encoding]::UTF8)
  $hw.AutoFlush = $true
  $hw.WriteLine('{"op":"ping"}')
  $line = $hr.ReadLine()
  $swH.Stop(); $handMs = [int]$swH.ElapsedMilliseconds
  if ($line -and (($line | ConvertFrom-Json).ok)) { $handOk = $true }
  $hw.Dispose(); $hr.Dispose(); $pc.Dispose()
} catch { $handOk = $false }

$ad = Join-Path $env:APPDATA 'npm\agent-desktop.ps1'
if (-not (Test-Path $ad)) { throw "找不到 agent-desktop: $ad" }

Add-Type -Namespace TR -Name Win -MemberDefinition @'
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetClassName(IntPtr h, System.Text.StringBuilder sb, int max);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
'@ -ErrorAction SilentlyContinue

function Get-Windows {
  $out = & $ad list-windows 2>$null
  try { return (($out -join '') | ConvertFrom-Json).data } catch { return @() }
}

$wins = Get-Windows
if ($Window) {
  $w = $wins | Where-Object { $_.id -eq $Window } | Select-Object -First 1
} elseif ($App) {
  $w = $wins | Where-Object { $_.app_name -like "*$App*" -or $_.title -like "*$App*" } | Select-Object -First 1
} else {
  $w = $wins | Where-Object { $_.is_focused } | Select-Object -First 1
}
if (-not $w) { throw "没有匹配的窗口（-Window '$Window' / -App '$App'）" }

$hwnd = [IntPtr][int64]($w.id -replace '^w-', '')
$sb = New-Object System.Text.StringBuilder 256
[void][TR.Win]::GetClassName($hwnd, $sb, 256)
$cls = $sb.ToString()
$procId = [uint32]0
[void][TR.Win]::GetWindowThreadProcessId($hwnd, [ref]$procId)

# ---------------- 档案热路径：FRESH 档案直接给通道，跳过 UIA snapshot（4 s 级）与 CDP 探测 ----------------
# 只读不写：写档权在 onboard.ps1（改动留 .bak），路由层不改自己的知识库。
# 失效触发器与 onboard 一致：exe 版本 / 窗口类名 / schema 版本；任一过期就走下面的实测路径。
$profDir = Join-Path (Split-Path -Parent $PSCommandPath | Split-Path -Parent) 'notes\profiles'
$hot = $null
try {
  $procName = (Get-Process -Id $procId -ErrorAction SilentlyContinue).ProcessName
  $profFile = Join-Path $profDir ("$procName.json")
  if ($procName -and (Test-Path -LiteralPath $profFile)) {
    $prof = Get-Content -LiteralPath $profFile -Raw -Encoding UTF8 | ConvertFrom-Json
    $exeVer = (Get-Process -Id $procId -ErrorAction SilentlyContinue).FileVersion
    $stale = @()
    if ($prof.schemaVersion -ne 1) { $stale += 'schema 版本' }
    if ($prof.exeVersion -and $exeVer -and ($prof.exeVersion -ne $exeVer)) { $stale += 'exe 版本' }
    if ($prof.windowClass -ne $cls) { $stale += '窗口类名' }
    if ($stale.Count -eq 0) { $hot = $prof }
  }
} catch { $hot = $null }

if ($hot) {
  $channel = [string]$hot.route.channel
  $why = [string]$hot.route.why
  if ($handOk -and $channel -eq 'uia') {
    $channel = 'hand'
    $why = "常驻手在线（管道探测 ${handMs} ms）：观察走管道，单步只付树遍历；$why"
  } elseif (-not $handOk -and $channel -eq 'hand') {
    $channel = 'uia'
    $why = "常驻手不在线，退回 UIA；$why"
  }
  $why = "档案热路径（建于 $($hot.profiledAt)）：$why"
  $res = [pscustomobject]@{
    window = $w.id; app = $w.app_name; pid = $procId; class = $cls
    chromium = $hot.route.chromium; cdp_ok = $hot.route.cdp_ok; cdp_targets = $hot.route.cdp_targets
    uia_ms = $hot.route.uia_ms; uia_refs = $hot.route.uia_refs; uia_complete = $hot.route.uia_complete
    uia_warming = $hot.route.uia_warming; uia_error = $hot.route.uia_error
    hand_ok = $handOk; hand_ms = $handMs
    channel = $channel; why = $why; source = 'profile'
  }
  if ($Json) { $res | ConvertTo-Json -Depth 4 } else {
    "窗口   : {0}  {1}  pid={2}" -f $res.window, $res.app, $res.pid
    "类名   : {0}   Chromium={1}" -f $res.class, $res.chromium
    "通道   : {0}" -f $res.channel
    "理由   : {0}" -f $res.why
    "来源   : profile（建于 {0}）；失效触发器未命中。要重测：onboard.ps1 -Window {1}" -f $hot.profiledAt, $w.id
  }
  return
}

# --- 进程成员：Chromium/Electron 一定带 chrome.dll 或 element/electron 模块 ---
$modules = @()
try { $modules = (Get-Process -Id $procId -ErrorAction Stop).Modules | ForEach-Object { $_.ModuleName } } catch {}
$isChromium = $false
if ($cls -match 'Chrome_WidgetWin|Chrome_RenderWidgetHost|Chrome_Legacy_Window') { $isChromium = $true }
if ($modules -match '^(chrome|chrome_elf|libcef|electron|node)\.dll$') { $isChromium = $true }

# --- CDP 可达性（只探测，不接管；本地请求必须 -NoProxy） ---
$cdpOk = $false; $cdpTargets = 0
try {
  $v = Invoke-RestMethod -Uri "http://127.0.0.1:$CdpPort/json/list" -TimeoutSec 2 -NoProxy -ErrorAction Stop
  $real = @($v | Where-Object { $_.type -ne 'devtools' -and $_.url -notmatch '^(devtools|edge|chrome)://' })
  if ($real.Count -gt 0) { $cdpOk = $true; $cdpTargets = $real.Count }
} catch {}

# --- UIA 一次全树读：拿 ref 数、complete、耗时 ---
$uiaMs = -1; $refs = -1; $complete = $null; $warming = $false; $err = ''
$sw = [Diagnostics.Stopwatch]::StartNew()
$raw = & $ad snapshot -i --window-id $w.id 2>$null
$uiaMs = [int]$sw.ElapsedMilliseconds
try {
  $j = ($raw -join '') | ConvertFrom-Json
  if ($j.ok) {
    $refs = [int]$j.data.ref_count
    $complete = $j.data.complete
    if ($j.data.PSObject.Properties.Name -contains 'warming') { $warming = [bool]$j.data.warming }
  } else {
    $err = [string]$j.error.code
  }
} catch { $err = 'PARSE_FAILED' }

# --- 决策 ---
$channel = 'uia'; $why = ''
if ($cdpOk) {
  $channel = 'cdp'; $why = "调试端口 $CdpPort 已开，$cdpTargets 个可操作目标，语义最细且零干扰"
} elseif ($err -eq 'ACTION_FAILED' -and $isChromium) {
  $channel = 'cdp-or-ocr'; $why = "Chromium 无障碍树建好后仍是稀树（${uiaMs} ms）；加 --force-renderer-accessibility 重启、或走 CDP、或走视觉层"
} elseif ($err -eq 'TIMEOUT') {
  $channel = 'uia-timeout'; $why = "UIA 遍历超时（${uiaMs} ms）；提高 --timeout-ms，或改用 CDP/视觉层"
} elseif ($err) {
  $channel = 'uia-error'; $why = "UIA 读失败：$err（${uiaMs} ms），按错误码处理，别当成空窗口"
} elseif ($refs -eq 0) {
  $channel = 'ocr'; $why = 'UIA 正常返回但 0 个控件（自绘），只能走视觉层'
} elseif ($isChromium) {
  $channel = 'uia-cdp-needed'; $why = "Chromium 系窗口，UIA 用了 ${uiaMs} ms 且 complete=$complete；建议以 --cdp 重启后走 CDP"
} else {
  $why = "原生窗口，UIA ${uiaMs} ms / ${refs} 个控件，直接可用"
}
if ($refs -gt 0 -and $complete -eq $false) { $why += '；树被截断，做动作前要重读一次' }
if ($handOk -and $channel -eq 'uia') { $channel = 'hand'; $why = "常驻手在线（管道探测 ${handMs} ms）：观察走管道，单步只付树遍历；$why" }

$res = [pscustomobject]@{
  window = $w.id; app = $w.app_name; pid = $procId; class = $cls
  chromium = $isChromium; cdp_ok = $cdpOk; cdp_targets = $cdpTargets
  uia_ms = $uiaMs; uia_refs = $refs; uia_complete = $complete; uia_warming = $warming; uia_error = $err
  hand_ok = $handOk; hand_ms = $handMs
  channel = $channel; why = $why; source = 'live'
}

if ($Json) { $res | ConvertTo-Json -Depth 4 } else {
  "窗口   : {0}  {1}  pid={2}" -f $res.window, $res.app, $res.pid
  "类名   : {0}   Chromium={1}" -f $res.class, $res.chromium
  "CDP    : {0} (端口 {1}, {2} 目标)" -f $res.cdp_ok, $CdpPort, $res.cdp_targets
  "UIA    : {0} ms, {1} 控件, complete={2}, warming={3}" -f $res.uia_ms, $res.uia_refs, $res.uia_complete, $res.uia_warming
  "常驻手 : {0} (探测 {1} ms)" -f $res.hand_ok, $res.hand_ms
  "通道   : {0}" -f $res.channel
  "理由   : {0}" -f $res.why
  "来源   : live（实测）"
}


