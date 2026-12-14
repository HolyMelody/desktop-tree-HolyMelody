<#
  onboard.ps1 — 惰性建档：首次使用一个应用时做一次 profiling，之后每次先查档案。

  为什么需要它：route.ps1 每次都要现场分型（snapshot 4 s 级），而同一台机器上同一个应用
  的型别几乎不变。把"第一次的判断"固化成本机档案，之后热路径只查不探；应用升级或窗口
  身份变了才重算（失效触发器），已有的快路零损耗。

  判据（都是台账里的教训换来的）：
    - channel/why 由 route.ps1 实测给出，本脚本只做固化与失效管理，不自己发明通道判断。
    - 能力普查在本进程内直接跑 UIA（CacheRequest + GetSupportedPatterns），
      不经过 serve 的 JSON 路径——绕开 #82（中文变 ?、引号不转义）。
    - 档案是本机状态：notes/ 已 gitignore，不入库。
    - 一切回写必须留痕：改动前先写 .bak_yyyyMMdd_HHmmss，回滚 = 把 .bak 复制回去；
      另有一行摘要进 notes\profiles\audit.log。

  用法：
    pwsh -NoProfile -File scripts\onboard.ps1 -Window w-348456106            # 建档/重建档
    pwsh -NoProfile -File scripts\onboard.ps1 -Window w-348456106 -Check     # 查新鲜度（exit 0=新 3=过期 4=无档/无窗）
    pwsh -NoProfile -File scripts\onboard.ps1 -App Doubao -MergeQuirkCode NO_PATTERN -MergeQuirkNote '开关用像素坐标 post'
    pwsh -NoProfile -File scripts\onboard.ps1 -App Doubao -MarkUse           # 记一次成功使用
    pwsh -NoProfile -File scripts\onboard.ps1 -List
#>
[CmdletBinding()]
param(
  [string]$Window,
  [string]$App,
  [switch]$Check,
  [switch]$List,
  [string]$MergeQuirkCode,
  [string]$MergeQuirkNote,
  [switch]$RecordFailure,
  [string]$FailureCode,
  [ValidateRange(1,10000)][int]$FailureCount = 1,
  [switch]$MarkUse,
  [switch]$Json
)

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSCommandPath | Split-Path -Parent
$profileDir = Join-Path $repoRoot 'notes\profiles'
$auditLog = Join-Path $profileDir 'audit.log'
$routeScript = Join-Path $repoRoot 'scripts\route.ps1'
if (-not (Test-Path -LiteralPath $profileDir)) { New-Item -ItemType Directory -Path $profileDir -Force | Out-Null }

$ad = Join-Path $env:APPDATA 'npm\agent-desktop.ps1'
. (Join-Path $PSScriptRoot 'agent-desktop-env.ps1')
if (-not (Test-Path -LiteralPath $ad) -and -not $RecordFailure) { throw "找不到 agent-desktop: $ad" }

Add-Type -Namespace OB -Name Win -MemberDefinition @'
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetClassName(IntPtr h, System.Text.StringBuilder sb, int max);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
'@ -ErrorAction SilentlyContinue

function Get-LiveWindow([string]$WindowId, [string]$AppName) {
  $out = & $ad list-windows 2>$null
  $data = $null
  try { $data = (($out -join '') | ConvertFrom-Json).data } catch { return $null }
  if (-not $data) { return $null }
  $sel = @($data | Where-Object {
    if ($WindowId) { $_.id -eq $WindowId }
    else { $_.app_name -like "*$AppName*" -or $_.title -like "*$AppName*" }
  })
  return ($sel | Select-Object -First 1)
}

function Get-WindowMeta($w) {
  $hwnd = [IntPtr][int64]($w.id -replace '^w-', '')
  $sb = New-Object System.Text.StringBuilder 256
  [void][OB.Win]::GetClassName($hwnd, $sb, 256)
  $wpid = [uint32]0
  [void][OB.Win]::GetWindowThreadProcessId($hwnd, [ref]$wpid)
  $proc = Get-Process -Id $wpid -ErrorAction SilentlyContinue
  $exePath = $null; $exeVer = $null
  if ($proc) {
    try { $exePath = $proc.MainModule.FileName } catch {}
    $exeVer = $proc.FileVersion
  }
  [pscustomobject]@{
    hwnd = $hwnd; id = $w.id; class = $sb.ToString(); pid = $wpid
    app = $proc.ProcessName; exePath = $exePath; exeVersion = $exeVer
  }
}

function Get-ProfilePath([string]$appKey) { Join-Path $profileDir ("$appKey.json") }

function Save-Profile($profile, [string]$appKey, [switch]$Backup) {
  $path = Get-ProfilePath $appKey
  if ($Backup -and (Test-Path -LiteralPath $path)) {
    $stamp = Get-Date -Format 'yyyyMMdd_HHmmss_fff'
    $bak = "$path.bak_$stamp"
    $suffix = 0
    while (Test-Path -LiteralPath $bak) { $suffix++; $bak = "$path.bak_${stamp}_$suffix" }
    Copy-Item -LiteralPath $path -Destination $bak -Force
    return @{ path = $path; bak = $bak }
  }
  return @{ path = $path; bak = $null }
}

function Write-Audit([string]$line) {
  ("{0} {1}" -f (Get-Date -Format 'yyyy-MM-ddTHH:mm:ss'), $line) | Add-Content -LiteralPath $auditLog -Encoding UTF8
}

function Enter-ProfileLock([string]$profilePath) {
  $hashProvider = [Security.Cryptography.SHA256]::Create()
  try { $suffix = [Convert]::ToHexString($hashProvider.ComputeHash([Text.Encoding]::UTF8.GetBytes($profilePath.ToLowerInvariant()))) }
  finally { $hashProvider.Dispose() }
  $mutex = [Threading.Mutex]::new($false, ('Local\HolyMelodyProfile_' + $suffix))
  try {
    try { $acquired = $mutex.WaitOne(30000) }
    catch [Threading.AbandonedMutexException] { $acquired = $true }
    if (-not $acquired) { throw "等待档案锁超时：$profilePath" }
    return $mutex
  } catch {
    $mutex.Dispose()
    throw
  }
}

function Exit-ProfileLock([Threading.Mutex]$mutex) {
  if (-not $mutex) { return }
  try { $mutex.ReleaseMutex() } finally { $mutex.Dispose() }
}

function Write-ProfileTransaction($profile, [string]$appKey, [string]$auditLine) {
  $saved = Save-Profile $profile $appKey -Backup
  $tempProfilePath = $saved.path + '.tmp_' + [guid]::NewGuid().ToString('N')
  try {
    $profile | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $tempProfilePath -Encoding UTF8
    Move-Item -LiteralPath $tempProfilePath -Destination $saved.path -Force
    Write-Audit ("{0} bak={1}" -f $auditLine, ($saved.bak ?? 'none'))
    return $saved
  } catch {
    $writeFailure = $_
    if ($saved.bak -and (Test-Path -LiteralPath $saved.bak -PathType Leaf)) {
      try { Copy-Item -LiteralPath $saved.bak -Destination $saved.path -Force }
      catch { throw "档案回写失败且备份恢复也失败。回写错误=$($writeFailure.Exception.Message)，恢复错误=$($_.Exception.Message)，备份=$($saved.bak)" }
    } else {
      Remove-Item -LiteralPath $saved.path -Force -ErrorAction SilentlyContinue
    }
    throw $writeFailure
  } finally {
    Remove-Item -LiteralPath $tempProfilePath -Force -ErrorAction SilentlyContinue
  }
}

if ($RecordFailure) {
  if (-not $App) { throw '-RecordFailure 需要 -App <进程名>' }
  if ([IO.Path]::GetFileName($App) -ne $App -or $App -notmatch '^[A-Za-z0-9._ -]{1,128}$') { throw 'App 必须是单个应用进程名' }
  if (-not $FailureCode -or $FailureCode -notmatch '^[A-Z][A-Z0-9_]{0,63}$') { throw 'FailureCode 格式无效' }
  $appKey = $App
  $profilePath = Get-ProfilePath $appKey
  $profileMutex = Enter-ProfileLock $profilePath
  $noProfile = $false
  try {
    if (-not (Test-Path -LiteralPath $profilePath -PathType Leaf)) {
      [pscustomobject]@{ok=$false;status='NO_PROFILE';app=$appKey;failureCode=$FailureCode;count=$FailureCount} | ConvertTo-Json -Compress
      $noProfile = $true
    } else {
      $profile = Get-Content -LiteralPath $profilePath -Raw -Encoding UTF8 | ConvertFrom-Json
      if (-not $profile.stats) { throw "档案缺少 stats：$profilePath" }
      $stats = $profile.stats
      $stats | Add-Member -Force -MemberType NoteProperty -Name failures -Value ([int]$stats.failures + $FailureCount)
      $saved = Write-ProfileTransaction $profile $appKey "$appKey drive-failure code=$FailureCode count=$FailureCount"
      [pscustomobject]@{ok=$true;status='RECORDED';app=$appKey;failureCode=$FailureCode;count=$FailureCount;failures=$stats.failures;backup=$saved.bak} | ConvertTo-Json -Compress
    }
  } finally {
    Exit-ProfileLock $profileMutex
  }
  if ($noProfile) { exit 4 }
  return
}

# 进程内 UIA 能力普查：不经 serve 的 JSON 路径（#82），名字不求读对，只数"能做什么"。
function Get-CapabilityCensus([IntPtr]$hwnd, [int]$probeMax) {
  Add-Type -AssemblyName UIAutomationClient
  Add-Type -AssemblyName UIAutomationTypes
  $AE = [System.Windows.Automation.AutomationElement]
  $TS = [System.Windows.Automation.TreeScope]
  $root = $AE::FromHandle($hwnd)
  $cr = New-Object System.Windows.Automation.CacheRequest
  foreach ($p in @('NameProperty', 'ControlTypeProperty', 'IsOffscreenProperty')) { $cr.Add($AE::$p) }
  $cr.TreeScope = $TS::Subtree
  $sw = [Diagnostics.Stopwatch]::StartNew()
  $cr.Push()
  try { $all = $root.FindAll($TS::Descendants, [System.Windows.Automation.Condition]::TrueCondition) }
  finally { try { $cr.Pop() } catch { try { $cr.Deactivate() } catch { } } }
  $sw.Stop()
  $total = 0; $named = 0; $offscreen = 0; $probed = 0
  $patInvoke = 0; $patToggle = 0; $patValue = 0; $patSelect = 0
  $hist = @{}
  foreach ($el in $all) {
    $total++
    try {
      $nm = [string]$el.GetCachedPropertyValue($AE::NameProperty)
      if ($nm) { $named++ }
      if ([bool]$el.GetCachedPropertyValue($AE::IsOffscreenProperty)) { $offscreen++ }
      $ct = $el.GetCachedPropertyValue($AE::ControlTypeProperty)
      if ($ct) { $t = ($ct.ProgrammaticName -replace '^ControlType\.', ''); $hist[$t] = 1 + ($hist[$t] ?? 0) }
      if ($probed -lt $probeMax) {
        $probed++
        $pats = $el.GetSupportedPatterns()
        foreach ($p in $pats) {
          if ($p -eq [System.Windows.Automation.InvokePattern]::Pattern) { $patInvoke++ }
          elseif ($p -eq [System.Windows.Automation.TogglePattern]::Pattern) { $patToggle++ }
          elseif ($p -eq [System.Windows.Automation.ValuePattern]::Pattern) { $patValue++ }
          elseif ($p -eq [System.Windows.Automation.SelectionItemPattern]::Pattern) { $patSelect++ }
        }
      }
    } catch { }
  }
  $histTop = @($hist.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 6 | ForEach-Object { "$($_.Key):$($_.Value)" })
  [pscustomobject]@{
    censusMs = [int]$sw.ElapsedMilliseconds; nodes = $total; named = $named; offscreen = $offscreen
    probed = $probed; invoke = $patInvoke; toggle = $patToggle; value = $patValue; select = $patSelect
    typeHistogram = $histTop
  }
}

# ---------------------------------------------------------------- List
if ($List) {
  [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
  $files = @(Get-ChildItem -LiteralPath $profileDir -Filter '*.json' -ErrorAction SilentlyContinue)
  "档案   : $($files.Count) 份（$profileDir）"
  foreach ($f in $files) {
    try {
      $p = Get-Content -LiteralPath $f.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
      "  {0,-16} channel={1,-14} 建于 {2}  uses={3} quirks={4} 版本={5}" -f $p.app, $p.route.channel, $p.profiledAt, $p.stats.uses, $p.quirks.Count, $p.exeVersion
    } catch { "  $($f.Name) 解析失败" }
  }
  return
}

# ---------------------------------------------------------------- 定位目标
$live = Get-LiveWindow -WindowId $Window -AppName $App
if (-not $live) { throw "没有匹配的窗口（-Window '$Window' / -App '$App'）" }
$meta = Get-WindowMeta $live
if (-not $meta.app) { throw "解析不到进程名（pid=$($meta.pid)）" }
$appKey = $meta.app
$profilePath = Get-ProfilePath $appKey
$hasProfile = Test-Path -LiteralPath $profilePath

# ---------------------------------------------------------------- MergeQuirk / MarkUse（回写路径，先于建档判断：给已有档案用）
if ($MergeQuirkCode -or $MergeQuirkNote) {
  if (-not $MergeQuirkCode -or -not $MergeQuirkNote) { throw '回写需要 -MergeQuirkCode 与 -MergeQuirkNote 成对' }
  $profileMutex = Enter-ProfileLock $profilePath
  try {
    if (-not (Test-Path -LiteralPath $profilePath -PathType Leaf)) { throw "无档案可回写：$profilePath（先建档）" }
    $profile = Get-Content -LiteralPath $profilePath -Raw -Encoding UTF8 | ConvertFrom-Json
    $q = [pscustomobject]@{ at = (Get-Date -Format 'yyyy-MM-ddTHH:mm:ss'); code = $MergeQuirkCode; note = $MergeQuirkNote }
    $quirks = @($profile.quirks) + @($q)
    $profile | Add-Member -Force -MemberType NoteProperty -Name quirks -Value $quirks
    $st = $profile.stats
    $st | Add-Member -Force -MemberType NoteProperty -Name failures -Value (([int]$st.failures) + 1)
    $s = Write-ProfileTransaction $profile $appKey "$appKey merge-quirk code=$MergeQuirkCode"
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
    "回写 OK : $appKey quirks=$($quirks.Count) failures=$($st.failures)"
    if ($s.bak) { "备份    : $($s.bak)（回滚=复制回去）" }
  } finally {
    Exit-ProfileLock $profileMutex
  }
  return
}

if ($MarkUse) {
  $profileMutex = Enter-ProfileLock $profilePath
  try {
    if (-not (Test-Path -LiteralPath $profilePath -PathType Leaf)) { throw "无档案可记：$profilePath（先建档）" }
    $profile = Get-Content -LiteralPath $profilePath -Raw -Encoding UTF8 | ConvertFrom-Json
    $st = $profile.stats
    $st | Add-Member -Force -MemberType NoteProperty -Name uses -Value (([int]$st.uses) + 1)
    $st | Add-Member -Force -MemberType NoteProperty -Name lastUsed -Value (Get-Date -Format 'yyyy-MM-ddTHH:mm:ss')
    $s = Write-ProfileTransaction $profile $appKey "$appKey mark-use uses=$($st.uses)"
    "记用 OK : $appKey uses=$($st.uses) lastUsed=$($st.lastUsed)"
    if ($s.bak) { "备份    : $($s.bak)（回滚=复制回去）" }
  } finally {
    Exit-ProfileLock $profileMutex
  }
  return
}

# ---------------------------------------------------------------- Check（失效检查：不改档案）
if ($Check) {
  [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
  if (-not $hasProfile) {
    if ($Json) { [pscustomobject]@{ verdict = 'NO_PROFILE'; app = $appKey; path = $profilePath } | ConvertTo-Json -Compress }
    else { "无档案 : $appKey（$profilePath）——首次使用，先建档" }
    exit 4
  }
  $profile = Get-Content -LiteralPath $profilePath -Raw -Encoding UTF8 | ConvertFrom-Json
  $reasons = @()
  if ($profile.schemaVersion -ne 1) { $reasons += "schema 版本变（$($profile.schemaVersion) != 1）" }
  if ($profile.exeVersion -and $meta.exeVersion -and ($profile.exeVersion -ne $meta.exeVersion)) {
    $reasons += "exe 版本变（档案 $($profile.exeVersion) → 现在 $($meta.exeVersion)）"
  }
  if ($profile.windowClass -ne $meta.class) {
    $reasons += "窗口类名变（档案 $($profile.windowClass) → 现在 $($meta.class)）"
  }
  $verdict = if ($reasons.Count -gt 0) { 'STALE' } else { 'FRESH' }
  if ($Json) {
    [pscustomobject]@{ verdict = $verdict; app = $appKey; reasons = $reasons; profiledAt = $profile.profiledAt } | ConvertTo-Json -Compress
  } else {
    "档案   : $appKey（建于 $($profile.profiledAt)，channel=$($profile.route.channel)）"
    "判定   : $verdict"
    $reasons | ForEach-Object { "  - $_" }
  }
  if ($verdict -eq 'STALE') { exit 3 }
  exit 0
}

# ---------------------------------------------------------------- 建档 / 重建档
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
"建档   : $appKey（window=$($meta.id) class=$($meta.class) pid=$($meta.pid)）"
$route = $null
try {
  $routeJson = & $routeScript -Window $meta.id -ProbeUia -Json
  $route = ($routeJson -join '') | ConvertFrom-Json
} catch { "route 失败（不阻断建档）：$($_.Exception.Message)" }

"普查   : UIA 能力（进程内，绕开 serve JSON 缺陷 #82）…"
$census = Get-CapabilityCensus -hwnd $meta.hwnd -probeMax 400

$profile = [pscustomobject]@{
  schemaVersion = 1
  app           = $appKey
  exePath       = $meta.exePath
  exeVersion    = $meta.exeVersion
  windowClass   = $meta.class
  profiledAt    = (Get-Date -Format 'yyyy-MM-ddTHH:mm:ss')
  route         = $route
  census        = $census
  quirks        = @()
  stats         = [pscustomobject]@{ uses = 0; failures = 0; aiInterventions = 0; lastUsed = $null }
}

$profileMutex = Enter-ProfileLock $profilePath
try {
  if (Test-Path -LiteralPath $profilePath -PathType Leaf) {
    $latestProfile = Get-Content -LiteralPath $profilePath -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($latestProfile.stats) { $profile.stats = $latestProfile.stats }
    if ($latestProfile.quirks) { $profile.quirks = @($latestProfile.quirks) }
  }
  $s = Write-ProfileTransaction $profile $appKey "$appKey profile channel=$($route.channel ?? 'n/a') nodes=$($census.nodes) invoke=$($census.invoke) toggle=$($census.toggle)"
} finally {
  Exit-ProfileLock $profileMutex
}

"通道   : $($route.channel)（route 实测）"
"  $($route.why)"
"普查   : $($census.nodes) 节点（named $($census.named)，offscreen $($census.offscreen)），$($census.censusMs) ms"
"能力   : invoke=$($census.invoke) toggle=$($census.toggle) value=$($census.value) select=$($census.select)（抽查 $($census.probed) 节点）"
"形态   : $($census.typeHistogram -join ' ')"
"档案   : $($s.path)"
if ($s.bak) { "备份   : $($s.bak)（旧档留痕）" }
if ($Json) { $profile | ConvertTo-Json -Depth 8 }
