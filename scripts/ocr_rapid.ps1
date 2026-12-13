# ocr_rapid.ps1 — RapidOCR 识别入口（自动拉起常驻进程，模型只加载一次）。
# 输出格式与 ocr.ps1 一致：[{"t":"文字","x":,"y":,"w":,"h":}]，两者可直接互换。
#
#   pwsh -NoProfile -File ocr_rapid.ps1 -Path shot.png
#   pwsh -NoProfile -File ocr_rapid.ps1 -Path shot.png -NoServe      # 一次性，不常驻
#   pwsh -NoProfile -File ocr_rapid.ps1 -Status                       # 看服务状态
#
# 环境变量：DT_OCR_PORT（起始端口，默认 8941）、DT_PYTHON（指定 python.exe）
[CmdletBinding()]
param(
    [string]$Path,
    [int]$Port = 0,
    [switch]$NoServe,
    [switch]$Status,
    [int]$StartTimeout = 90
)

$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$script = Join-Path $here 'ocr_rapid.py'
$notes = Join-Path (Split-Path -Parent $here) 'notes'
$portFile = Join-Path $notes 'ocr-port.txt'
$pyFile = Join-Path $notes 'py.txt'
if (-not $Port) { $Port = if ($env:DT_OCR_PORT) { [int]$env:DT_OCR_PORT } else { 8941 } }

# 本地回环一律 -NoProxy：否则系统代理会把这个请求 404 掉
function Get-Ping([int]$p) {
    try {
        $r = Invoke-RestMethod -Uri "http://127.0.0.1:$p/ping" -TimeoutSec 2 -NoProxy
        if ($r.ok -eq $true -and $r.engine -eq 'rapidocr') { return $true }
        return $false
    } catch { return $false }
}

function Get-Py {
    if ($env:DT_PYTHON -and (Test-Path -LiteralPath $env:DT_PYTHON)) { return $env:DT_PYTHON }
    if (Test-Path -LiteralPath $pyFile) {
        $c = (Get-Content -LiteralPath $pyFile -Raw).Trim()
        if ($c -and (Test-Path -LiteralPath $c)) { return $c }
    }
    $cands = @()
    foreach ($n in @('python', 'python3')) {
        $g = Get-Command $n -ErrorAction SilentlyContinue
        if ($g -and $g.Source) { $cands += $g.Source }
    }
    $cands += (Get-ChildItem (Join-Path $env:LOCALAPPDATA 'Doubao\User Data\sandbox_runtime\bases') -Directory -ErrorAction SilentlyContinue |
        ForEach-Object { Join-Path $_.FullName 'python\python.exe' })
    $cands += (Join-Path $env:LOCALAPPDATA 'Programs\Python\Python313\python.exe')
    foreach ($c in ($cands | Where-Object { $_ } | Select-Object -Unique)) {
        if (-not (Test-Path -LiteralPath $c)) { continue }
        & $c -c "import rapidocr_onnxruntime" 2>&1 | Out-Null
        if ($LASTEXITCODE -eq 0) {
            if (-not (Test-Path -LiteralPath $notes)) { New-Item -ItemType Directory -Path $notes -Force | Out-Null }
            Set-Content -LiteralPath $pyFile -Value $c -Encoding utf8
            return $c
        }
    }
    return $null
}

if ($Status) {
    $known = if (Test-Path -LiteralPath $portFile) { (Get-Content -LiteralPath $portFile -Raw).Trim() } else { '' }
    $ports = @($known, "$Port") | Where-Object { $_ -match '^\d+$' } | Select-Object -Unique
    $found = $null
    foreach ($p in $ports) { if (Get-Ping ([int]$p)) { $found = $p; break } }
    if ($found) { Write-Output "RapidOCR 服务在 http://127.0.0.1:$found （健康）" }
    else { Write-Output "RapidOCR 服务未运行（首次调用会自动拉起，冷启动约 7 秒）" }
    exit 0
}

if (-not $Path) { Write-Output 'usage: ocr_rapid.ps1 -Path <png> [-NoServe] | -Status'; exit 2 }
if (-not (Test-Path -LiteralPath $Path)) { Write-Output "ERR 图片不存在：$Path"; exit 2 }

$py = Get-Py
if (-not $py) { Write-Output 'ERR 找不到装有 rapidocr_onnxruntime 的 python（改用 -Engine win，或 pip install rapidocr_onnxruntime）'; exit 3 }

if ($NoServe) {
    $out = (& $py $script --img $Path 2>&1 | Out-String).Trim()
    if (-not $out) { Write-Output 'ERR RapidOCR 无输出'; exit 1 }
    Write-Output $out
    exit 0
}

# ---------- 找/起服务：端口逐个试，只认 engine=rapidocr 的应答 ----------
$active = $null
if (Test-Path -LiteralPath $portFile) {
    $cached = (Get-Content -LiteralPath $portFile -Raw).Trim()
    if ($cached -match '^\d+$' -and (Get-Ping ([int]$cached))) { $active = [int]$cached }
}

if (-not $active) {
    foreach ($p in ($Port..($Port + 9))) {
        $proc = Start-Process -FilePath $py -ArgumentList @($script, '--serve', '--port', "$p") -WindowStyle Hidden -PassThru
        $deadline = (Get-Date).AddSeconds($StartTimeout)
        $okp = $false
        while ((Get-Date) -lt $deadline) {
            Start-Sleep -Milliseconds 500
            if ($proc.HasExited) { break }
            if (Get-Ping $p) { $okp = $true; break }
        }
        if ($okp) { $active = $p; break }
        if (-not $proc.HasExited) { try { $proc.Kill() } catch {} }
    }
    if (-not $active) { Write-Output "ERR RapidOCR 服务起不来（试过 $Port..$($Port+9)，python $py）"; exit 1 }
    if (-not (Test-Path -LiteralPath $notes)) { New-Item -ItemType Directory -Path $notes -Force | Out-Null }
    Set-Content -LiteralPath $portFile -Value "$active" -Encoding utf8
}

$body = @{ path = (Resolve-Path -LiteralPath $Path).Path } | ConvertTo-Json -Compress
try {
    $rows = Invoke-RestMethod -Uri "http://127.0.0.1:$active/ocr" -Method Post -Body ([Text.Encoding]::UTF8.GetBytes($body)) `
        -ContentType 'application/json; charset=utf-8' -TimeoutSec 180 -NoProxy
} catch {
    Write-Output ("ERR RapidOCR 请求失败：" + $_.Exception.Message); exit 1
}
if ($rows -is [pscustomobject] -and $rows.PSObject.Properties.Name -contains 'ok' -and $rows.ok -eq $false) {
    Write-Output ("ERR " + $rows.error); exit 1
}
Write-Output (ConvertTo-Json -InputObject @($rows) -Depth 4 -Compress)