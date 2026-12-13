# shot.ps1 — 把窗口截成一张 PNG 并返回路径。给"自己看"用：
# 截图后直接用 Read 看这张图（模型自己的眼睛），比 OCR 更适合判断图标、布局、状态。
#
#   pwsh -NoProfile -File shot.ps1 -App <exe>
#   pwsh -NoProfile -File shot.ps1 -Window w-123 -Out D:\shot.png
[CmdletBinding()]
param(
    [string]$App,
    [string]$Window,
    [string]$Out = '',
    [int]$Retry = 3
)

$ErrorActionPreference = 'Stop'
$ad = 'agent-desktop'

function Invoke-Ad([string[]]$a) { return (& $ad @a 2>&1 | Out-String).Trim() }
function Get-Payload([string]$t) {
    $line = ($t -split "`r?`n" | Where-Object { $_.Trim().StartsWith('{') } | Select-Object -First 1)
    if (-not $line) { return $null }
    try { return $line | ConvertFrom-Json } catch { return $null }
}

if (-not $App -and -not $Window) { Write-Output 'usage: shot.ps1 -App <exe> | -Window <w-id> [-Out path.png]'; exit 2 }

$wins = Get-Payload (Invoke-Ad @('list-windows'))
if (-not $wins -or -not $wins.ok) { Write-Output 'ERR 无法列出窗口'; exit 1 }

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

if (-not $Out) { $Out = Join-Path ([System.IO.Path]::GetTempPath()) ('shot_' + $target.id + '.png') }
if (Test-Path -LiteralPath $Out) { Remove-Item -LiteralPath $Out -Force }

for ($i = 1; $i -le [Math]::Max(1, $Retry); $i++) {
    $p = Get-Payload (Invoke-Ad @('screenshot', '--window-id', $target.id, $Out))
    if ($p -and $p.ok) {
        $b = $target.bounds
        $fx = if ($b.width) { [double]$p.data.width / [double]$b.width } else { 1 }
        Write-Output ("# " + $target.title + '  [' + $target.id + ']')
        Write-Output ("path: " + $Out)
        Write-Output ("image: " + $p.data.width + 'x' + $p.data.height + "   window: $([int]$b.x),$([int]$b.y) $([int]$b.width)x$([int]$b.height)   dpiHints: " + $p.data.scale_factor)
        Write-Output ('换算：绝对X = ' + [int]$b.x + ' + 图上X * ' + $fx + '   绝对Y = ' + [int]$b.y + ' + 图上Y * ' + $fx)
        exit 0
    }
    $code = if ($p) { $p.error.code } else { 'NOOUT' }
    Start-Sleep -Milliseconds 700
}
Write-Output "ERR 截图失败（$Retry 次，最后 $code）"
exit 1