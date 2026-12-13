<#
  make_drill.ps1 —— 造一个 50 文件的归档靶场（含 8 类陷阱），供 archive.ps1 的验收与论文靶子 B 复现。

  陷阱是刻意放的，每一类都对应真实整理会遇到的一种情况：
    · 同名不同目录（3 份同名.txt）→ 目标区必须改名而不是互相覆盖
    · 本来就带 -2 的名字（同名-2.txt）→ 改名规则不能撞到自己
    · 同名不同扩展（随手记.txt / 随手记.md；同名.txt / 同名.pdf）
    · 内容完全重复（截图副本、资料(1).zip）→ 只留首份，其余进"重复"
    · 0 字节（3 个）→ 单独进"其他\_空文件"
    · 大小写扩展（.CSV）→ 分类不能只匹配小写
    · 无扩展名文件、名字里带空格与全角括号
    · 多层子目录 → 搬空后应清理

  用法：pwsh -NoProfile -File make_drill.ps1 -Path 'E:\target-drill\inbox'
  注意：规格表写成 "相对路径|字节|内容标记" 的三段文本再解析，不用嵌套数组——
        PowerShell 会把 @(@('a',1),@('b',2)) 展平成 6 个标量（实测踩过）。
#>
[CmdletBinding()]
param([Parameter(Mandatory = $true)][string]$Path, [switch]$Force)

$ErrorActionPreference = 'Stop'
if (Test-Path -LiteralPath $Path) {
  if (-not $Force) { throw "目录已存在：$Path（加 -Force 覆盖）" }
  Remove-Item -LiteralPath $Path -Recurse -Force
}
New-Item -ItemType Directory -Path $Path -Force | Out-Null

# 内容标记相同的文件字节完全一致 → MD5 必然相同
$raw = @'
报告\2026年度总结.pdf|120|d1
报告\会议纪要.docx|40|d2
笔记\读书笔记.md|8|d3
笔记\随手记.txt|2|d4
笔记\随手记.md|1|d5
合同\租赁合同（终版）.pdf|200|d6
合同\补充协议.docx|30|d7
讲稿\演讲稿 v3.pptx|300|d8
说明\README.txt|3|d9
说明\说明 文档.txt|1|d10
预算\2026预算.xlsx|90|s1
预算\2026预算-旧.xlsx|85|s2
数据\成绩单.csv|12|s3
数据\成绩单.tsv|12|s4
统计\人数统计.xls|20|s5
统计\明细.csv|55|s6
报表\月度.csv|44|s7
报表\季度.CSV|33|s8
截图\屏幕截图 2026-12-13 101010.png|500|i1
截图\屏幕截图 2026-12-13 101010 - 副本.png|500|i1
照片\IMG_0001.jpg|800|i2
照片\IMG_0002.jpeg|700|i3
素材\logo.svg|6|i4
素材\banner.webp|120|i5
素材\icon.bmp|15|i6
素材\logo.png|9|i7
录像\会议录像.mp4|2000|v1
录像\演示.mov|1500|v2
录像\片段.avi|900|v3
录像\片段.mkv|1100|v4
录像\片段二.mp4|950|v5
备份\资料.zip|400|z1
备份\资料(1).zip|400|z1
备份\old.7z|350|z2
备份\old.rar|300|z3
备份\ws.tar|88|z4
工具\setup.exe|500|o1
日志\app.log|25|o2
配置\config.json|2|o3
数据\raw.dat|64|o4
临时\tmp.tmp|1|o5
工具\说明无扩展|1|o6
空\空文件.txt|0|
空\另一个空.csv|0|
空\空白.dat|0|
a\同名.txt|5|r1
b\同名.txt|6|r2
c\同名.txt|7|r3
d\同名-2.txt|8|r4
e\同名.pdf|4|r5
'@

$spec = $raw -split "`r?`n" | Where-Object { $_.Trim() } | ForEach-Object {
  $p = $_.Split('|')
  [pscustomobject]@{ rel = $p[0]; bytes = [int]$p[1]; tag = $p[2] }
}

foreach ($row in $spec) {
  $full = Join-Path $Path $row.rel
  $dir = Split-Path -Parent $full
  if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
  if ($row.bytes -eq 0) {
    $fs = [System.IO.File]::Create($full); $fs.Close()
    continue
  }
  $pad = [Math]::Max(0, $row.bytes - $row.tag.Length)
  $text = $row.tag + ('x' * $pad)
  [System.IO.File]::WriteAllText($full, $text, (New-Object System.Text.UTF8Encoding($false)))
}

$files = Get-ChildItem -LiteralPath $Path -File -Recurse
[pscustomobject]@{
  ok = $true; path = (Resolve-Path -LiteralPath $Path).Path; files = $files.Count
  bytes = [int64](($files | Measure-Object Length -Sum).Sum)
  dirs = (Get-ChildItem -LiteralPath $Path -Directory -Recurse).Count
} | ConvertTo-Json -Compress