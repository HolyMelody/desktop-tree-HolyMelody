# look.ps1 — 统一观察入口，四级阶梯：UIA 语义树 → CDP 语义树 → OCR 视觉层 → 放弃并报告。
# 这是 desktop-tree 的主命令：先结构，后视觉，两条腿走路。
#
#   pwsh -NoProfile -File look.ps1 -App Doubao.exe
#   pwsh -NoProfile -File look.ps1 -App Doubao.exe -Match '文件'      # UIA 没有就走 CDP，再没有走 OCR
#   pwsh -NoProfile -File look.ps1 -Window w-123 -Vision             # 强制只看视觉层
#   pwsh -NoProfile -File look.ps1 -Window w-123 -Match 设置 -CdpPort 9222
[CmdletBinding()]
param(
    [string]$App,
    [string]$Window,
    [string]$Match,
    [int]$Max = 60,
    [int]$Warm = 3,
    [int]$CdpPort = 0,
    [switch]$Vision,
    [switch]$NoCdp,
    [switch]$Json,
    [switch]$Both
)

$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$dump = Join-Path $here 'dump.ps1'
$see = Join-Path $here 'see.ps1'
$cdp = Join-Path $here 'cdp.ps1'

function Run-Dump {
    $a = @('-NoProfile', '-File', $dump, '-Json', '-Max', "$Max", '-Warm', "$Warm")
    if ($App) { $a += @('-App', $App) }
    if ($Window) { $a += @('-Window', $Window) }
    if ($Match) { $a += @('-Filter', $Match) }
    $raw = (& pwsh @a 2>&1 | Out-String)
    $line = ($raw -split "`r?`n" | Where-Object { $_.Trim().StartsWith('{') } | Select-Object -First 1)
    if (-not $line) { return @{ err = $raw.Trim() } }
    try { return ($line | ConvertFrom-Json) } catch { return @{ err = $raw.Trim() } }
}

function Run-See {
    $a = @('-NoProfile', '-File', $see, '-Json')
    if ($App) { $a += @('-App', $App) }
    if ($Window) { $a += @('-Window', $Window) }
    if ($Match) { $a += @('-Match', $Match) }
    $raw = (& pwsh @a 2>&1 | Out-String)
    $line = ($raw -split "`r?`n" | Where-Object { $_.Trim().StartsWith('{') } | Select-Object -First 1)
    if (-not $line) { return @{ err = $raw.Trim() } }
    try { return ($line | ConvertFrom-Json) } catch { return @{ err = $raw.Trim() } }
}

# CDP 只在"UIA 没给答案"时试，且必须先有调试端口
function Find-CdpPort {
    $ports = if ($CdpPort) { @($CdpPort) } else { 9222..9225 }
    foreach ($p in $ports) {
        try {
            $v = Invoke-RestMethod -Uri "http://127.0.0.1:$p/json/version" -TimeoutSec 1 -NoProxy
            if ($v.Browser) { return $p }
        } catch {}
    }
    return 0
}

function Run-Cdp([int]$port) {
    if (-not $Match -or -not (Test-Path -LiteralPath $cdp)) { return $null }
    $raw = (& pwsh -NoProfile -File $cdp -Port $port -Match $Match -Json 2>&1 | Out-String)
    $line = ($raw -split "`r?`n" | Where-Object { $_.Trim().StartsWith('{') } | Select-Object -First 1)
    if (-not $line) { return $null }
    try { $p = $line | ConvertFrom-Json } catch { return $null }
    if (-not $p.ok) { return $null }
    return $p
}

if (-not $App -and -not $Window) { Write-Output 'usage: look.ps1 -App <exe> | -Window <w-id> [-Match 词] [-Vision] [-Max N] [-CdpPort N]'; exit 2 }

# ---------- 第 1 层：UIA ----------
$d = $null
if (-not $Vision) {
    $d = Run-Dump
    if ($d -and $d.err -and $d.err -match 'TIMEOUT') { Start-Sleep -Milliseconds 900; $d = Run-Dump }   # 抓取层也会懒初始化
}
if ($d -and $d.err) {
    if ($d.err -match 'thin') {
        # Chromium 这次连骨架都不给：不是失败，是"该换下一层"的信号
        $d = $null
    }
    elseif ($d.err -match 'TIMEOUT') { Write-Output '! UIA 连续超时：这个窗口可能正忙或已挂起。先确认窗口还在动，再重跑一次；仍超时直接走 -Vision。'; exit 1 }
    else { Write-Output ("ERR 取表失败：" + $d.err); exit 1 }
}

$refs = 0
$rows = @()
if ($d) { $refs = [int]$d.refTotal; $rows = @($d.refs) }

$needVision = $Vision -or $Both
if (-not $needVision -and $refs -eq 0) { $needVision = $true }
if (-not $needVision -and $Match -and $rows.Count -eq 0) { $needVision = $true }

# ---------- 第 2 层：CDP（只服务 Chromium 系，且只在还缺答案时） ----------
$cdpRes = $null
$cdpPort = 0
if ($needVision -and $Match -and -not $NoCdp -and $Vision -ne $true) {
    $cdpPort = Find-CdpPort
    if ($cdpPort) {
        $cdpRes = Run-Cdp $cdpPort
        if ($cdpRes -and $cdpRes.matched -gt 0) { $needVision = $false }   # CDP 给了语义答案，不再烧 OCR
    }
}

if ($Json) {
    $out = [pscustomobject]@{
        uia = if ($d) { [pscustomobject]@{ refs = $refs; rows = $rows.Count; warming = $d.warming; complete = $d.complete } } else { $null }
        cdp = if ($cdpRes) { [pscustomobject]@{ port = $cdpPort; matched = $cdpRes.matched; nodes = $cdpRes.count } } else { $null }
        vision_needed = $needVision
        vision = $null
    }
    if ($needVision) { $v = Run-See; $out.vision = if ($v.err) { $v.err } else { [pscustomobject]@{ count = $v.count; engine = $v.engine; items = $v.items } } }
    $out | ConvertTo-Json -Depth 6 -Compress
    exit 0
}

# ---------- 文本输出 ----------
if ($d) {
    $hdr = "# " + $d.window + '  [' + $d.win_id + ']  UIA ' + $refs + ' refs, 表内 ' + $rows.Count + ' 行'
    if ($d.warming -and $d.warming -match '->') { $hdr += '   唤醒 ' + $d.warming }
    Write-Output $hdr
    foreach ($r in $rows) {
        $line = if ($Match) { ($r.path + ' > ') + $r.ref + ' ' + $r.role } else { (' ' * ($r.d * 2)) + $(if ($r.ref) { $r.ref } else { '·' }) + '  ' + $r.role }
        if ($r.name) { $line += '  "' + $r.name + '"' }
        if ($r.value) { $line += '  = "' + $r.value + '"' }
        if ($r.auto) { $line += '  #' + $r.auto }
        if ($r.sts) { $line += '  [' + $r.sts + ']' }
        if ($r.acts) { $line += '  ' + $r.acts }
        Write-Output $line
    }
}

if ($cdpRes) {
    Write-Output ''
    Write-Output ("# CDP 层  port " + $cdpPort + '  ' + $cdpRes.count + ' 节点, 命中 ' + $cdpRes.matched)
    foreach ($it in @($cdpRes.items | Select-Object -First 12)) {
        $pos = if ($null -ne $it.x) { "{0},{1}" -f $it.x, $it.y } else { '-' }
        Write-Output ("  {0,12}  {1,-14} {2}" -f $pos, $it.role, $it.name)
    }
    if ($cdpRes.matched -gt 0) {
        Write-Output ('动作（不抢焦点）：pwsh -NoProfile -File ' + $cdp + ' -Port ' + $cdpPort + ' -Match "' + $Match + '" -Click')
    }
}

if ($needVision) {
    if ($d -and $refs -gt 0) { Write-Output ''; Write-Output '— UIA 里没有这个字，转视觉层 —' }
    $v = Run-See
    if ($v.err) { Write-Output ('ERR 视觉层：' + $v.err); exit 1 }
    Write-Output ('# 视觉层(' + $v.engine + ')  ' + $v.count + ' 条文字  ' + $v.bounds)
    foreach ($i in @($v.items)) { Write-Output ("  {0,5},{1,-5}  ""{2}""" -f $i.cx, $i.cy, $i.text) }
    if ($v.count -eq 0 -and $Match) { Write-Output ("! 视觉层也没匹配到「$Match」：换同义词，或该控件是纯图标。") }
    Write-Output '点击（会抢焦点）：agent-desktop mouse-click --xy <绝对X>,<绝对Y> --headed'
}

if ($refs -gt 0 -and -not $needVision -and -not $cdpRes) {
    Write-Output ''
    Write-Output 'act: agent-desktop click ''<snap>:eN''  /  set-value  /  type'
}