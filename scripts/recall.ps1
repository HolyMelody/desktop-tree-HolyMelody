[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$App,
    [string]$Add,
    [switch]$Show,
    [switch]$Clear
)

$ErrorActionPreference = 'Stop'
$root = Join-Path $PSScriptRoot '..\notes'
if (-not (Test-Path $root)) { New-Item -ItemType Directory -Path $root -Force | Out-Null }

$safe = ($App -replace '[\\/:*?"<>|]', '_')
$file = Join-Path $root ($safe + '.md')

if ($Clear) {
    if (Test-Path $file) { Remove-Item $file -Force }
    Write-Output "cleared: $file"
    exit 0
}

if ($Add) {
    $existing = if (Test-Path $file) { Get-Content $file -Raw } else { '' }
    if ($existing -and $existing.Contains($Add.Trim())) {
        Write-Output "dup: 该条已存在，未重复写入"
        exit 0
    }
    $stamp = Get-Date -Format 'yyyy-MM-dd'
    if (-not (Test-Path $file)) {
        Set-Content -LiteralPath $file -Value ("# " + $App + " 控件备忘`n") -Encoding utf8
    }
    Add-Content -LiteralPath $file -Value ("- [" + $stamp + "] " + $Add.Trim()) -Encoding utf8
    Write-Output "added: $Add"
    exit 0
}

# 默认展示
if (-not (Test-Path $file)) {
    Write-Output "notes: $App 暂无记录（首次操作后可用 -Add 记一条）"
    exit 0
}
Get-Content -LiteralPath $file -Encoding utf8 | ForEach-Object { Write-Output $_ }