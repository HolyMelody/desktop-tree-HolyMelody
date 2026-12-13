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
  [switch]$Json
)

$ErrorActionPreference = 'Stop'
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

$res = [pscustomobject]@{
  window = $w.id; app = $w.app_name; pid = $procId; class = $cls
  chromium = $isChromium; cdp_ok = $cdpOk; cdp_targets = $cdpTargets
  uia_ms = $uiaMs; uia_refs = $refs; uia_complete = $complete; uia_warming = $warming; uia_error = $err
  channel = $channel; why = $why
}

if ($Json) { $res | ConvertTo-Json -Depth 4 } else {
  "窗口   : {0}  {1}  pid={2}" -f $res.window, $res.app, $res.pid
  "类名   : {0}   Chromium={1}" -f $res.class, $res.chromium
  "CDP    : {0} (端口 {1}, {2} 目标)" -f $res.cdp_ok, $CdpPort, $res.cdp_targets
  "UIA    : {0} ms, {1} 控件, complete={2}, warming={3}" -f $res.uia_ms, $res.uia_refs, $res.uia_complete, $res.uia_warming
  "通道   : {0}" -f $res.channel
  "理由   : {0}" -f $res.why
}