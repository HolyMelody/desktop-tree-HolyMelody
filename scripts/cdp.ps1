# cdp.ps1 — Chromium/Electron 的 CDP 通道（语义树 + 无焦点点击）。
# 前提：目标应用带 --remote-debugging-port=PORT 启动。常用起法：
#   agent-desktop launch --cdp 9222 --app chrome.exe
#   & "C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe" --remote-debugging-port=9222 --user-data-dir=<独立目录>
#
#   pwsh -NoProfile -File cdp.ps1 -Port 9222                      列节点
#   pwsh -NoProfile -File cdp.ps1 -Port 9222 -Match 设置          过滤 + 给坐标
#   pwsh -NoProfile -File cdp.ps1 -Port 9222 -Match 设置 -Click   直接点（不经系统鼠标，不抢焦点）
[CmdletBinding()]
param(
    [int]$Port = 9222,
    [string]$Match,
    [switch]$Click,
    [int]$Max = 200,
    [switch]$Json
)

$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$node = Join-Path $here 'cdp-tree.mjs'
if (-not (Test-Path -LiteralPath $node)) { Write-Output "ERR 缺少 $node"; exit 1 }

$nodeExe = (Get-Command node -ErrorAction SilentlyContinue).Source
if (-not $nodeExe) { Write-Output 'ERR 找不到 node（需要 v22+，CDP 走内置 WebSocket）'; exit 2 }

$a = @($node, '--port', "$Port", '--max', "$Max")
if ($Match) { $a += @('--match', $Match) }
if ($Click) { $a += '--click' }

$raw = (& $nodeExe @a 2>&1 | Out-String).Trim()
$line = ($raw -split "`r?`n" | Where-Object { $_.Trim().StartsWith('{') } | Select-Object -First 1)
if (-not $line) { Write-Output ("ERR CDP 无输出：" + $raw); exit 1 }
$p = $null
try { $p = $line | ConvertFrom-Json } catch { Write-Output ("ERR CDP 输出无法解析：" + $line); exit 1 }

if (-not $p.ok) {
    Write-Output ("ERR " + $p.error.code + ' ' + $p.error.message)
    if ($p.error.code -eq 'CDP_UNREACHABLE') { Write-Output '提示：这个应用不是在 --remote-debugging-port 下启动的，CDP 用不了；退回 see.ps1（OCR）。' }
    exit 1
}

if ($Json) { $p | ConvertTo-Json -Depth 6 -Compress; exit 0 }

Write-Output ("# CDP " + $p.target.title + '  ' + $p.count + ' 节点, 命中 ' + $p.matched)
foreach ($it in @($p.items)) {
    $pos = if ($null -ne $it.x) { "{0,5},{1,-5} {2}x{3}" -f $it.x, $it.y, $it.w, $it.h } else { '     -      ' }
    $nm = if ($it.name) { '"' + $it.name + '"' } else { '' }
    Write-Output ("  {0}  {1,-18} {2} {3}" -f $pos, $it.role, $nm, $(if ($it.value) { '= "' + $it.value + '"' } else { '' }))
}
if ($p.clicked) { Write-Output ("已点击：" + $p.clicked.role + ' "' + $p.clicked.name + '" @ ' + $p.clicked.x + ',' + $p.clicked.y) }
if ($p.matched -eq 0 -and $Match) { Write-Output "! CDP 树里也没有「$Match」：该文字可能在 canvas 里，或页面还没加载完。" }