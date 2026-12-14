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
  [ValidateRange(1000,60000)][int]$UiaTimeoutMs = 8000,
  [string]$Action,
  [switch]$ProbeUia,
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
  $readTask = $hr.ReadLineAsync()
  if (-not $readTask.Wait(300)) { throw 'Hand ping read timed out.' }
  $line = $readTask.Result
  $swH.Stop(); $handMs = [int]$swH.ElapsedMilliseconds
  if ($line -and (($line | ConvertFrom-Json).ok)) { $handOk = $true }
} catch { $handOk = $false } finally {
  if ($pc) { $pc.Dispose() }
  if ($hr) { $hr.Dispose() }
  if ($hw) { $hw.Dispose() }
}

$ad = Join-Path $env:APPDATA 'npm\agent-desktop.ps1'
. (Join-Path $PSScriptRoot 'agent-desktop-env.ps1')
. (Join-Path $PSScriptRoot 'resolve-window.ps1')
. (Join-Path $PSScriptRoot 'tool-runtime.ps1')
if (-not (Test-Path $ad)) { $ad = 'agent-desktop' }

Add-Type -Namespace TR -Name Win -MemberDefinition @'
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetClassName(IntPtr h, System.Text.StringBuilder sb, int max);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
'@ -ErrorAction SilentlyContinue

function Get-Windows {
  $result = Invoke-DesktopTreeProcess -FilePath $ad -ArgumentList @('list-windows') -TimeoutMs ($UiaTimeoutMs + 2500)
  if ($result.error -and $result.error.code -ne 'PROCESS_EXIT_FAILED') { return [pscustomobject]@{ok=$false;error=$result.error} }
  $payload = ConvertFrom-DesktopTreeJson -Text $result.stdout
  if ($payload) { return $payload }
  return ConvertFrom-DesktopTreeJson -Text $result.stderr
}

function Stop-WithRouteError($errorObject) {
  if (-not $errorObject) { $errorObject = [pscustomobject]@{code='WINDOW_DISCOVERY_FAILED';message='Window discovery did not return a usable result.'} }
  if ($Json) {
    [pscustomobject]@{ok=$false;error=$errorObject;window=$null;channel='error';source='live'} | ConvertTo-Json -Depth 5
  } else {
    Write-Output ("ERR [" + $errorObject.code + '] ' + $errorObject.message)
    foreach ($candidate in @($errorObject.candidates)) { Write-Output ('  ' + $candidate.id + '  ' + $candidate.app_name + ' | ' + $candidate.title) }
  }
  exit 1
}

# Native metadata is enough for a confirmed window; avoid an extra CLI startup.
if ($Window) {
  try { $resolvedWindow = Resolve-DesktopTreeWindow -Window $Window -Windows @(Get-DesktopTreeNativeWindows) }
  catch { $resolvedWindow = [pscustomobject]@{ok=$false;error=[pscustomobject]@{code='WINDOW_DISCOVERY_FAILED';message=$_.Exception.Message}} }
} else {
  $windowList = Get-Windows
  $discoveryError = $null
  if (-not $windowList -or -not $windowList.ok) {
    $discoveryError = if ($windowList.error) { $windowList.error } else { [pscustomobject]@{code='WINDOW_DISCOVERY_FAILED';message='agent-desktop list-windows returned invalid or empty output.'} }
  }
  $knownWindows = if ($windowList -and $windowList.ok) { @($windowList.data) } else { @() }
  $resolvedWindow = Resolve-DesktopTreeWindow -App $App -Windows $knownWindows -DiscoveryError $discoveryError -NativeFallback
}
if (-not $resolvedWindow.ok) { Stop-WithRouteError $resolvedWindow.error }
$w = $resolvedWindow.data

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

if ($hot -and -not $ProbeUia) {
  $channel = [string]$hot.route.channel
  $why = [string]$hot.route.why
  if ($channel -eq 'cdp') {
    $channel = 'cdp-candidate'
    $why = '旧档案的 CDP 记录没有确认当前页面归属；先核对标题/进程身份。 ' + $why
  }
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
    uia_probe = 'profile'; uia_ms = $hot.route.uia_ms; uia_refs = $hot.route.uia_refs; uia_complete = $hot.route.uia_complete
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
if ($isChromium) {
  try {
    $v = Invoke-RestMethod -Uri "http://127.0.0.1:$CdpPort/json/list" -TimeoutSec 2 -NoProxy -ErrorAction Stop
    $real = @($v | Where-Object { $_.type -ne 'devtools' -and $_.url -notmatch '^(devtools|edge|chrome)://' })
    if ($real.Count -gt 0) { $cdpOk = $true; $cdpTargets = $real.Count }
  } catch {}
}

# --- UIA 有界诊断；已知可用的更快通道默认跳过 ---
$uiaMs = -1; $refs = -1; $complete = $null; $warming = $false; $err = ''
$skipUiaProbe = -not $ProbeUia -and (($cdpOk -and $isChromium) -or $handOk)
$uiaProbe = if ($skipUiaProbe) { 'skipped' } else { 'started' }
if (-not $skipUiaProbe) {
  $snapshot = Invoke-DesktopTreeProcess -FilePath $ad -ArgumentList @('snapshot','-i','--window-id',[string]$w.id,'--timeout-ms',[string]$UiaTimeoutMs) -TimeoutMs ($UiaTimeoutMs + 2500)
  $uiaMs = $snapshot.elapsed_ms
  if ($snapshot.error -and $snapshot.error.code -ne 'PROCESS_EXIT_FAILED') {
    $err = [string]$snapshot.error.code
  } else {
    $j = ConvertFrom-DesktopTreeJson -Text $snapshot.stdout
    if (-not $j) { $j = ConvertFrom-DesktopTreeJson -Text $snapshot.stderr }
    if (-not $j) { $err = 'PARSE_FAILED' }
    elseif ($j.error) { $err = [string]$j.error.code }
    elseif ($j.err) {
      if ($j.err -match '\[([A-Z_]+)\]') { $err = $Matches[1] } else { $err = 'UIA_ERROR' }
    } elseif ($j.ok -and $j.data) {
      $refs = [int]$j.data.ref_count
      $complete = $j.data.complete
      if ($j.data.PSObject.Properties.Name -contains 'warming') { $warming = [bool]$j.data.warming }
    } else { $err = 'PARSE_FAILED' }
  }
  $uiaProbe = if ($err -eq 'TIMEOUT') { 'timeout' } elseif ($err) { 'error' } else { 'ok' }
}

# --- 决策 ---
$channel = 'uia'; $why = ''
if ($skipUiaProbe -and $cdpOk -and $isChromium) {
  $channel = 'cdp-candidate'; $why = "UIA 探测已跳过；所选 Chromium/Electron 窗口可先按标题/进程身份核对端口 $CdpPort 的页面目标，再用 CDP 做目标定位与独立读回"
} elseif ($skipUiaProbe -and $handOk) {
  $channel = 'hand'; $why = "UIA 探测已跳过；常驻手在线（管道探测 ${handMs} ms），先用目标专属 locate/find，再读回确认结果"
} elseif ($cdpOk -and $isChromium) {
  $channel = 'cdp-candidate'; $why = "所选窗口属于 Chromium/Electron，端口 $CdpPort 有 $cdpTargets 个页面目标；尚未确认端点属于该窗口，先核对页面标题/进程身份再使用 CDP"
} elseif ($err -eq 'ACTION_FAILED' -and $isChromium) {
  $channel = 'cdp-or-ocr'; $why = "Chromium UIA 没给可用控件（${uiaMs} ms）；先核对现有 CDP 目标身份并按需定位，否则转 OCR/截图"
} elseif ($err -eq 'TIMEOUT') {
  $channel = 'uia-timeout'; $why = "UIA 遍历超时（${uiaMs} ms）；先切到现有 CDP（核对目标身份）或视觉通道；仅在 UIA 确为必需且目标已知较慢时提高 --timeout-ms"
} elseif ($err) {
  $channel = 'uia-error'; $why = "UIA 读失败：$err（${uiaMs} ms），按错误码处理，别当成空窗口"
} elseif ($refs -eq 0) {
  $channel = 'ocr'; $why = 'UIA 返回 0 个控件，可能尚未就绪或未提供语义，转视觉层验证'
} elseif ($isChromium) {
  $channel = 'uia-cdp-needed'; $why = "Chromium 系窗口，UIA 用了 ${uiaMs} ms 且 complete=$complete；优先核对现有 CDP 目标并定位所需控件，否则用局部 UIA 定位或视觉层"
} else {
  $why = "原生窗口，UIA ${uiaMs} ms / ${refs} 个控件，直接可用"
}
if ($refs -gt 0 -and $complete -eq $false) { $why += '；树被截断，先按目标局部定位，避免重读全树' }
if ($handOk -and $channel -eq 'uia') { $channel = 'hand'; $why = "常驻手在线（管道探测 ${handMs} ms）：观察走管道，单步只付树遍历；$why" }

$res = [pscustomobject]@{
  window = $w.id; app = $w.app_name; pid = $procId; class = $cls
  chromium = $isChromium; cdp_ok = $cdpOk; cdp_targets = $cdpTargets
  uia_probe = $uiaProbe; uia_ms = $uiaMs; uia_refs = $refs; uia_complete = $complete; uia_warming = $warming; uia_error = $err
  hand_ok = $handOk; hand_ms = $handMs
  channel = $channel; why = $why; source = 'live'
}

if ($Json) { $res | ConvertTo-Json -Depth 4 } else {
  "窗口   : {0}  {1}  pid={2}" -f $res.window, $res.app, $res.pid
  "类名   : {0}   Chromium={1}" -f $res.class, $res.chromium
  "CDP    : {0} (端口 {1}, {2} 目标)" -f $res.cdp_ok, $CdpPort, $res.cdp_targets
  "UIA    : probe={0}, {1} ms, {2} 控件, complete={3}, warming={4}" -f $res.uia_probe, $res.uia_ms, $res.uia_refs, $res.uia_complete, $res.uia_warming
  "常驻手 : {0} (探测 {1} ms)" -f $res.hand_ok, $res.hand_ms
  "通道   : {0}" -f $res.channel
  "理由   : {0}" -f $res.why
  "来源   : live（实测）"
}


