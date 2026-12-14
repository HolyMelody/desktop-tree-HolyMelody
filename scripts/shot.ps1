# shot.ps1 — 把窗口截成一张 PNG 并返回路径。给"自己看"用：
# 截图后直接用 Read 看这张图（模型自己的眼睛），比 OCR 更适合判断图标、布局、状态。
# 默认走 capture.ps1（PrintWindow 物理像素），失败才退回 agent-desktop screenshot。
#
#   pwsh -NoProfile -File shot.ps1 -App <exe>
#   pwsh -NoProfile -File shot.ps1 -Window w-123 -Out D:\shot.png
#   pwsh -NoProfile -File shot.ps1 -Window w-123 -Capture ad     # 强制用 agent-desktop 截
[CmdletBinding()]
param(
    [string]$App,
    [string]$Window,
    [string]$Out = '',
    [ValidateSet('pw', 'ad', 'auto')][string]$Capture = 'pw',
    [int]$Retry = 3
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'agent-desktop-env.ps1')
$ad = 'agent-desktop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$capScript = Join-Path $here 'capture.ps1'

function Invoke-Ad([string[]]$a) { return (& $ad @a 2>&1 | Out-String).Trim() }
function Get-Payload([string]$t) {
    $line = ($t -split "`r?`n" | Where-Object { $_.Trim().StartsWith('{') } | Select-Object -First 1)
    if (-not $line) { return $null }
    try { return $line | ConvertFrom-Json } catch { return $null }
}

if (-not $App -and -not $Window) { Write-Output 'usage: shot.ps1 -App <exe> | -Window <w-id> [-Out path.png] [-Capture pw|ad]'; exit 2 }

$wins = Get-Payload (Invoke-Ad @('list-windows'))
if (-not $wins -or -not $wins.ok) { Write-Output ("ERR 无法列出窗口 [" + $wins.error.code + "] " + $wins.error.message); exit 1 }

$target = $null
if ($Window) { $target = @($wins.data | Where-Object { $_.id -eq $Window })[0] }
else {
    $c = @($wins.data | Where-Object { $_.app_name -ieq $App })
    if ($c.Count -eq 0) { $c = @($wins.data | Where-Object { $_.app_name -like "*$App*" }) }
    if ($c.Count -gt 1) {
        $v = @($c | Where-Object { -not $_.minimized })
        if ($v.Count -eq 1) { $c = $v } else {
            Write-Output "ERR AMBIGUOUS_TARGET："; foreach ($x in $c) { Write-Output ('  ' + $x.id + '  ' + $x.title) }; exit 1
        }
    }
    $target = $c[0]
}
if (-not $target) { Write-Output "ERR 找不到窗口 $App"; exit 1 }
if ($target.minimized) { Write-Output ("ERR 窗口已最小化：" + $target.id + '，先 restore'); exit 1 }

if (-not $Out) { $Out = Join-Path ([System.IO.Path]::GetTempPath()) ('shot_' + $target.id + '.png') }
if (Test-Path -LiteralPath $Out) { Remove-Item -LiteralPath $Out -Force }
$b = $target.bounds

# ---------- 首选：PrintWindow 物理像素 ----------
if ($Capture -ne 'ad' -and (Test-Path -LiteralPath $capScript)) {
    $raw = (& pwsh -NoProfile -File $capScript -Window $target.id -Out $Out -Json 2>&1 | Out-String).Trim()
    $p = Get-Payload $raw
    if ($p -and $p.ok) {
        $fx = if ($b.width) { [double]$b.width / [double]$p.width } else { 1 }
        Write-Output ("# " + $target.title + '  [' + $target.id + ']  抓图: printwindow（物理像素）')
        Write-Output ("path: " + $p.path)
        Write-Output ("image: " + $p.width + 'x' + $p.height + "   window: $([int]$b.x),$([int]$b.y) $([int]$b.width)x$([int]$b.height)")
        Write-Output ('换算：绝对X = ' + [int]$p.x + ' + 图上X * ' + $fx + '   绝对Y = ' + [int]$p.y + ' + 图上Y * ' + $fx)
        exit 0
    }
    if ($Capture -eq 'pw') { Write-Output '! PrintWindow 失败（受保护/文档化窗口），退回 agent-desktop screenshot' }
}

# ---------- 兜底：agent-desktop ----------
$code = 'NOOUT'
for ($i = 1; $i -le [Math]::Max(1, $Retry); $i++) {
    $p = Get-Payload (Invoke-Ad @('screenshot', '--window-id', $target.id, $Out))
    if ($p -and $p.ok) {
        $fx = if ($b.width) { [double]$p.data.width / [double]$b.width } else { 1 }
        Write-Output ("# " + $target.title + '  [' + $target.id + ']  抓图: agent-desktop')
        Write-Output ("path: " + $Out)
        Write-Output ("image: " + $p.data.width + 'x' + $p.data.height + "   window: $([int]$b.x),$([int]$b.y) $([int]$b.width)x$([int]$b.height)   dpiHints: " + $p.data.scale_factor)
        Write-Output ('换算：绝对X = ' + [int]$b.x + ' + 图上X * ' + $fx + '   绝对Y = ' + [int]$b.y + ' + 图上Y * ' + $fx)
        exit 0
    }
    if ($p) { $code = $p.error.code }
    Start-Sleep -Milliseconds 700
}
Write-Output "ERR 截图失败（$Retry 次，最后 $code）"
exit 1
