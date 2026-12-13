<#
  fastsh.ps1 —— fastsh 的薄包装：找可执行文件、跑命令、剥掉末尾计时行。

  fastsh 本体是一个把 rg / fd / awk / jq / sed / diff 等三十余个工具编进同一个进程的常驻执行器，
  价值在"不派生新 shell"，适合批量文件、文本处理、十几条独立命令。
  它里面没有 UIA / COM，做不了窗口控件级操作；它也不能提权（见 references\fastsh.md）。

  用法：
    pwsh -NoProfile -File fastsh.ps1 -Command "fd -e md 桌面控制"
    pwsh -NoProfile -File fastsh.ps1 -Command "rg -n 常驻手 docs" -Raw

  不传 -Raw 时，末尾那行 "[3ms · built-in]" 会被剥掉，输出可直接当数据处理。
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)][string]$Command,
  [switch]$Raw
)

$ErrorActionPreference = 'Stop'
$candidates = @(
  (Join-Path $env:LOCALAPPDATA 'fastsh\fastsh.exe'),
  'C:\Users\xyh\AppData\Local\fastsh\fastsh.exe'
)
$exe = $candidates | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
if (-not $exe) {
  [pscustomobject]@{ ok = $false; error = 'FASTSH_NOT_FOUND'; tried = $candidates } | ConvertTo-Json -Depth 3
  exit 1
}

$sw = [System.Diagnostics.Stopwatch]::StartNew()
$out = & $exe run $Command 2>&1 | Out-String
$sw.Stop()

$lines = $out -split "`r?`n"
$timing = ''
if (-not $Raw) {
  $trimmed = New-Object System.Collections.Generic.List[string]
  for ($i = 0; $i -lt $lines.Count; $i++) {
    if ($i -eq $lines.Count - 1 -or ($i -eq $lines.Count - 2 -and $lines[$i] -eq '')) {
      if ($lines[$i] -match '^\[[^\]]+\]$') { $timing = $lines[$i]; continue }
    }
    $trimmed.Add($lines[$i])
  }
  $body = ($trimmed -join "`n").TrimEnd()
} else {
  $body = $out.TrimEnd()
}

[pscustomobject]@{
  ok      = ($LASTEXITCODE -eq 0)
  exit    = $LASTEXITCODE
  wall_ms = [int]$sw.ElapsedMilliseconds
  timing  = $timing
  output  = $body
} | ConvertTo-Json -Depth 3