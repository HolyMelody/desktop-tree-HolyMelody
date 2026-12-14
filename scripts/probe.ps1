[CmdletBinding()]
param(
    [string]$App,
    [string]$Window,
    [int]$Warm = 5
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'agent-desktop-env.ps1')
$dump = Join-Path $PSScriptRoot 'dump.ps1'

if (-not $App -and -not $Window) { Write-Output "usage: probe.ps1 -App <exe> [-Warm 5]"; exit 2 }

$json = & pwsh -NoProfile -File $dump -App $App -Window $Window -Warm $Warm -Json -Max 5000 2>&1 | Out-String
$line = ($json -split "`r?`n" | Where-Object { $_.Trim().StartsWith('{') } | Select-Object -First 1)
if (-not $line) { Write-Output "probe: 无法取得快照"; Write-Output ($json.Substring(0, [Math]::Min(300, $json.Length))); exit 1 }
$o = $line | ConvertFrom-Json

$refs = if ($null -ne $o.refTotal) { [int]$o.refTotal } else { [int]$o.total }
$trace = $o.warming
$incomplete = -not $o.complete

# 进程信息与 Electron 特征
$pidInfo = $null
$exePath = ''
$isElectron = $false
try {
    $w = (& agent-desktop list-windows 2>&1 | Out-String)
    $wl = ($w -split "`r?`n" | Where-Object { $_.Trim().StartsWith('{') } | Select-Object -First 1) | ConvertFrom-Json
    $matched = $wl.data | Where-Object { $_.id -eq $o.win_id } | Select-Object -First 1
    if ($matched) {
        $p = Get-Process -Id $matched.pid -ErrorAction SilentlyContinue
        if ($p) {
            $exePath = $p.Path
            $dir = Split-Path $p.Path -Parent
            if ($dir -and (Test-Path (Join-Path $dir 'resources\app.asar'))) { $isElectron = $true }
            if ($p.Path -match 'msedge|chrome\.exe') { $isElectron = $true }
        }
    }
} catch { }

$tier = ''
$advice = ''
if ($refs -eq 0) {
    $tier = 'T3 无树'
    $advice = '自绘/Canvas UI：UIA 无效，改走截图+坐标；仍要先试 --force-renderer-accessibility 重启一次排除 Chromium 未唤醒'
}
elseif ($isElectron) {
    $tier = 'T2 Chromium'
    $advice = 'Electron/Chromium：已唤醒。语义若差（大量无名 group），用 --force-renderer-accessibility=complete 重启；也可 --cdp 走 DevTools'
}
elseif ($incomplete) {
    $tier = 'T2 部分'
    $advice = '只读到部分节点：-Warm 5 再试；仍不全就用 -Filter 定位需要的区域'
}
else {
    $tier = 'T1 原生'
    $advice = '树完整，直接用 dump.ps1 取表即可'
}

Write-Output ("窗口: {0}  [{1}]" -f $o.window, $o.win_id)
Write-Output ("exe : {0}{1}" -f $exePath, $(if ($isElectron) { '   (Electron/Chromium 特征)' } else { '' }))
Write-Output ("判定: {0}   refs={1}  complete={2}  唤醒={3}" -f $tier, $refs, $o.complete, $trace)
Write-Output ("建议: {0}" -f $advice)
