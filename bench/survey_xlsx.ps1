# survey_xlsx.ps1 —— 只读普查：一个 Excel 进程里遍历目录下所有表格，记录结构，不改任何文件。
# 目的：在"把 N 个文件合成一张表"之前，先回答"这些文件长什么样"——
# 表有几个 sheet、有效区域多大、表头在第几行、UsedRange 有没有被脏格式撑爆。
#
# 用法：pwsh -NoProfile -File survey_xlsx.ps1 -Root 'E:\考公' -Out 'C:\path\out.json'

[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)][string]$Root,
  [Parameter(Mandatory = $true)][string]$Out,
  [string[]]$Ext = @('.xlsx', '.xlsm', '.xls')
)

$ErrorActionPreference = 'Stop'
$files = @(Get-ChildItem -LiteralPath $Root -Recurse -File | Where-Object { $Ext -contains $_.Extension.ToLower() } | Sort-Object FullName)
if ($files.Count -eq 0) { throw "目录下没有表格文件：$Root" }

$xl = $null
$rows = New-Object System.Collections.Generic.List[object]
$startAll = Get-Date
try {
  $t0 = Get-Date
  $xl = New-Object -ComObject Excel.Application
  $xl.Visible = $false
  $xl.DisplayAlerts = $false
  $xl.ScreenUpdating = $false
  $bootMs = [int]((Get-Date) - $t0).TotalMilliseconds

  foreach ($f in $files) {
    $rec = [ordered]@{
      rel = $f.FullName.Substring($Root.Length).TrimStart('\'); ext = $f.Extension.ToLower()
      kb = [int]($f.Length / 1kb); ok = $false; error = $null
      openMs = $null; readMs = $null; sheets = $null; sheetNames = $null
      rows = $null; cols = $null; header = $null; headerRow = $null
    }
    try {
      $t1 = Get-Date
      $wb = $xl.Workbooks.Open($f.FullName, 0, $true, [Type]::Missing, [Type]::Missing, [Type]::Missing, $true)
      $rec.openMs = [int]((Get-Date) - $t1).TotalMilliseconds

      $t2 = Get-Date
      $rec.sheets = $wb.Worksheets.Count
      $names = @(); foreach ($ws in $wb.Worksheets) { $names += $ws.Name }
      $rec.sheetNames = ($names -join ' | ')

      $ws1 = $wb.Worksheets.Item(1)
      $ur = $ws1.UsedRange
      $rec.rows = $ur.Rows.Count
      $rec.cols = $ur.Columns.Count

      # 表头探测：在前 5 行里找第一行"非空单元格最多"的那一行
      $bestRow = 1; $bestCount = -1; $bestText = @()
      $maxProbeCol = [Math]::Min([int]$rec.cols, 12)
      for ($r = 1; $r -le [Math]::Min(5, [int]$rec.rows); $r++) {
        $cells = @(); $nonEmpty = 0
        for ($c = 1; $c -le $maxProbeCol; $c++) {
          $v = [string]$ws1.Cells.Item($r, $c).Text
          $cells += $v
          if ($v.Trim()) { $nonEmpty++ }
        }
        if ($nonEmpty -gt $bestCount) { $bestCount = $nonEmpty; $bestRow = $r; $bestText = $cells }
      }
      $rec.headerRow = $bestRow
      $rec.header = (($bestText | ForEach-Object { $_.Trim() }) -join ' | ')
      $rec.readMs = [int]((Get-Date) - $t2).TotalMilliseconds
      $rec.ok = $true
      $wb.Close($false)
    } catch {
      $rec.error = $_.Exception.Message
      try { if ($wb) { $wb.Close($false) } } catch { }
    }
    $rows.Add([pscustomobject]$rec)
    Write-Host ('[{0}/{1}] {2} open={3}ms read={4}ms {5}x{6} {7}' -f $rows.Count, $files.Count, $rec.rel, $rec.openMs, $rec.readMs, $rec.rows, $rec.cols, $(if ($rec.ok) { 'OK' } else { 'ERR ' + $rec.error }))
  }
  $xl.Quit()
} catch {
  Write-Host ('FATAL: ' + $_.Exception.Message)
} finally {
  if ($xl) { try { [void][Runtime.InteropServices.Marshal]::ReleaseComObject($xl) } catch { } }
  [GC]::Collect()
}

$result = [pscustomobject]@{
  root = $Root
  totalMs = [int]((Get-Date) - $startAll).TotalMilliseconds
  bootMs = $bootMs
  count = $rows.Count
  okCount = @($rows | Where-Object { $_.ok }).Count
  items = $rows
}
$json = $result | ConvertTo-Json -Depth 5
[System.IO.File]::WriteAllText($Out, $json, (New-Object System.Text.UTF8Encoding($false)))
Write-Host ('DONE ' + $rows.Count + ' files, ' + $result.totalMs + ' ms -> ' + $Out)