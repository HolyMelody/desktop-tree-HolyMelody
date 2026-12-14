# see.ps1 — 视觉层：后台抓图 + 离线 OCR，输出带坐标的文字表。
# 用途：UIA 读不出结构的窗口（egui / Canvas / 自绘），改看"画面上有什么字、在哪"。
# 全程本地、免费、不联网；只读，不动窗口，不抢焦点。
#
#   pwsh -NoProfile -File see.ps1 -App Doubao.exe
#   pwsh -NoProfile -File see.ps1 -Window w-123 -Match '代理'
#   pwsh -NoProfile -File see.ps1 -Window w-123 -Engine rapid -Json
#
# -Engine  auto（默认）系统 OCR 先跑，漏了才升级到 RapidOCR
#          win       只用 Windows.Media.Ocr（快，约 2.5 s）
#          rapid     只用 RapidOCR（召回高，约 7–9 s，常驻进程）
# -Capture pw（默认）PrintWindow 物理像素抓图 | ad 用 agent-desktop screenshot | auto 先 pw 失败再 ad
[CmdletBinding()]
param(
    [string]$App,
    [string]$Window,
    [string]$Match,
    [int]$Top = 0,
    [ValidateSet('auto', 'win', 'rapid')][string]$Engine = 'auto',
    [ValidateSet('pw', 'ad', 'auto')][string]$Capture = 'pw',
    [int]$ShotRetry = 3,
    [switch]$Json,
    [string]$Lang = '',
    [int]$MaxSide = 1800,
    [switch]$KeepPng
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'agent-desktop-env.ps1')
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$ocrWin = Join-Path $here 'ocr.ps1'
$ocrRapid = Join-Path $here 'ocr_rapid.ps1'
$capScript = Join-Path $here 'capture.ps1'
$ad = 'agent-desktop'

function Invoke-Ad([string[]]$a) { return (& $ad @a 2>&1 | Out-String).Trim() }
function Get-Payload([string]$t) {
    $line = ($t -split "`r?`n" | Where-Object { $_.Trim().StartsWith('{') } | Select-Object -First 1)
    if (-not $line) { return $null }
    try { return $line | ConvertFrom-Json } catch { return $null }
}
function Normalize([string]$s) {
    if (-not $s) { return '' }
    return [regex]::Replace($s, '(?<=[\u4e00-\u9fa5])\s+(?=[\u4e00-\u9fa5])', '')
}
function Hit([object[]]$rows, [string]$needle) {
    if (-not $needle) { return $false }
    $m = Normalize $needle
    foreach ($r in $rows) { if ((Normalize $r.t) -like "*$m*" -or $r.t -like "*$m*") { return $true } }
    return $false
}

if (-not $App -and -not $Window) {
    Write-Output 'usage: see.ps1 -App <exe> | -Window <w-id>  [-Match 词] [-Engine auto|win|rapid] [-Capture pw|ad] [-Top N] [-Json]'
    exit 2
}

# ---------- 找窗口 ----------
$wins = Get-Payload (Invoke-Ad @('list-windows'))
if (-not $wins -or -not $wins.ok) { Write-Output ("ERR 无法列出窗口 [" + $wins.error.code + "] " + $wins.error.message); exit 1 }
$target = $null
if ($Window) { $target = @($wins.data | Where-Object { $_.id -eq $Window })[0] }
else {
    $cands = @($wins.data | Where-Object { $_.app_name -ieq $App })
    if ($cands.Count -eq 0) { $cands = @($wins.data | Where-Object { $_.app_name -like "*$App*" -or $_.title -like "*$App*" }) }
    if ($cands.Count -gt 1) {
        $vis = @($cands | Where-Object { -not $_.minimized -and $_.visible })
        if ($vis.Count -eq 1) { $cands = $vis }
        else {
            Write-Output "ERR AMBIGUOUS_TARGET 有 $($cands.Count) 个候选窗口，用 -Window 指定："
            foreach ($c in $cands) { Write-Output ("  " + $c.id + '  ' + $c.title) }
            exit 1
        }
    }
    $target = $cands[0]
}
if (-not $target) { Write-Output "ERR 找不到窗口 $App / $Window"; exit 1 }
if ($target.minimized) { Write-Output ("ERR 窗口已最小化：" + $target.id + '，先 restore 再截图'); exit 1 }

$b = $target.bounds
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("see_" + $target.id + '_' + [guid]::NewGuid().ToString('N').Substring(0, 6) + '.png')

# ---------- 抓图：PrintWindow 物理像素优先，失败退回 agent-desktop ----------
$imgW = 0; $imgH = 0; $fx = $null; $fy = $null; $capMode = ''; $tried = 0
function Try-Pw {
    if (-not (Test-Path -LiteralPath $capScript)) { return $null }
    $raw = (& pwsh -NoProfile -File $capScript -Window $target.id -Out $tmp -Json 2>&1 | Out-String).Trim()
    $p = Get-Payload $raw
    if ($p -and $p.ok -and (Test-Path -LiteralPath $tmp)) { return $p }
    return $null
}
function Try-Ad {
    for ($i = 1; $i -le [Math]::Max(1, $ShotRetry); $i++) {
        $script:tried = $i
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force }
        $p = Get-Payload (Invoke-Ad @('screenshot', '--window-id', $target.id, $tmp))
        if ($p -and $p.ok) { return $p.data }
        if ($p) { $script:lastCode = $p.error.code }
        Start-Sleep -Milliseconds 600
    }
    return $null
}

$pw = $null
if ($Capture -ne 'ad') { $pw = Try-Pw }
if ($pw) {
    $imgW = [int]$pw.width; $imgH = [int]$pw.height; $fx = [int]$pw.x; $fy = [int]$pw.y; $capMode = 'printwindow'
}
else {
    if ($Capture -eq 'pw') { Write-Output '! PrintWindow 抓图失败（可能文档化/受保护窗口），退回 agent-desktop screenshot' }
    $adShot = Try-Ad
    if (-not $adShot) { Write-Output "ERR 截图失败（试了 $tried 次，最后一次 $lastCode）"; exit 1 }
    $imgW = [int]$adShot.width; $imgH = [int]$adShot.height; $capMode = 'agent-desktop'
}

# 图片像素 -> 屏幕坐标（PrintWindow 已是物理像素，正常为 1.0）
$sx = 1.0; $sy = 1.0
if ($imgW -and $b.width) { $sx = [double]$b.width / [double]$imgW }
if ($imgH -and $b.height) { $sy = [double]$b.height / [double]$imgH }
$originX = if ($null -ne $fx) { [int]$fx } else { [int]$b.x }
$originY = if ($null -ne $fy) { [int]$fy } else { [int]$b.y }

# ---------- OCR：系统引擎先跑，-Engine auto 时不够再升级 ----------
function Invoke-WinOcr {
    $a = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $ocrWin, '-Path', $tmp)
    if ($Lang) { $a += @('-Lang', $Lang) }
    $raw = (& powershell.exe @a 2>&1 | Out-String).Trim()
    if (-not $raw) { return $null }
    try { return @($raw | ConvertFrom-Json) } catch { return $null }
}
function Invoke-RapidOcr {
    if (-not (Test-Path -LiteralPath $ocrRapid)) { return $null }
    $raw = (& pwsh -NoProfile -File $ocrRapid -Path $tmp 2>&1 | Out-String).Trim()
    if (-not $raw -or $raw.StartsWith('ERR')) { return $null }
    try { return @($raw | ConvertFrom-Json) } catch { return $null }
}

$rows = $null; $used = ''
$sw = [Diagnostics.Stopwatch]::StartNew()
if ($Engine -eq 'rapid') {
    $rows = Invoke-RapidOcr; $used = 'rapidocr'
}
else {
    $rows = Invoke-WinOcr; $used = 'windows-ocr'
    if ($Engine -eq 'auto') {
        $needUpgrade = $false
        if ($Match) { $needUpgrade = -not (Hit $rows $Match) }
        elseif (-not $rows -or $rows.Count -lt 8) { $needUpgrade = $true }
        if ($needUpgrade) {
            $r2 = Invoke-RapidOcr
            if ($r2 -and $r2.Count -gt 0) {
                if ($Match -and (Hit $r2 $Match)) { $rows = $r2; $used = 'rapidocr(升级)' }
                elseif (-not $Match -and (-not $rows -or $r2.Count -gt $rows.Count * 1.3)) { $rows = $r2; $used = 'rapidocr(升级)' }
            }
        }
    }
}
$sw.Stop()

if ($null -eq $rows) { Write-Output "ERR OCR 失败（引擎 $used）。系统 OCR 不可用时改用 -Engine rapid"; exit 1 }
if ($rows -is [pscustomobject] -and $rows.PSObject.Properties.Name -contains 'ok' -and $rows.ok -eq $false) {
    Write-Output ("ERR OCR：" + $rows.error); exit 1
}
$rows = @($rows)

$items = foreach ($r in $rows) {
    $cx = [int](($r.x + $r.w / 2) * $sx)
    $cy = [int](($r.y + $r.h / 2) * $sy)
    [pscustomobject]@{
        text = (Normalize $r.t)
        raw = $r.t
        cx = $cx; cy = $cy
        ax = [int]($originX + $cx); ay = [int]($originY + $cy)
        w = [int]($r.w * $sx); h = [int]($r.h * $sy)
    }
}
$items = @($items)

$all = @($items)
if ($Match) {
    $m = Normalize $Match
    $items = @($items | Where-Object { $_.text -like "*$m*" -or $_.raw -like "*$m*" })
}

$sorted = @($items | Sort-Object cy, cx)
if ($Top -gt 0) { $sorted = @($sorted | Select-Object -First $Top) }

if ($Json) {
    [pscustomobject]@{
        window = $target.title; win_id = $target.id
        capture = $capMode; engine = $used
        image = "${imgW}x${imgH}"; origin = "$originX,$originY"
        bounds = "$([int]$b.x),$([int]$b.y) $([int]$b.width)x$([int]$b.height)"
        scale = "$sx/$sy"; elapsed_ms = [int]$sw.ElapsedMilliseconds
        count = $sorted.Count; total = $all.Count; items = $sorted
    } | ConvertTo-Json -Depth 5 -Compress
}
else {
    Write-Output ("# " + $target.title + '  [' + $target.id + ']  ' + $sorted.Count + '/' + $all.Count + ' 条  视觉层(' + $used + ', ' + $capMode + ', ' + [int]$sw.ElapsedMilliseconds + ' ms)')
    foreach ($r in $sorted) {
        Write-Output ("  {0,5},{1,-5} {2}x{3}  ""{4}""" -f $r.cx, $r.cy, $r.w, $r.h, $r.text)
    }
    if ($sorted.Count -eq 0 -and $Match) {
        Write-Output "! 没匹配到「$Match」。换同义词再试；仍是 0 就 -Engine rapid 看是不是系统 OCR 漏字"
    }
    Write-Output ("坐标是窗口内相对值；绝对屏幕点 = " + $originX + '+cx, ' + $originY + '+cy')
    Write-Output ("点击（需 --headed，会抢焦点）：pwsh -NoProfile -File '$here\ad.ps1' mouse-click --xy <绝对X>,<绝对Y> --headed")
}

if (-not $KeepPng -and (Test-Path -LiteralPath $tmp)) { Remove-Item -LiteralPath $tmp -Force }
