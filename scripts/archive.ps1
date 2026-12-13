<#
  archive.ps1 —— 按规则归档一个目录：分类、去重、解决重名、写报告。

  为什么要有它：这是"桌面控制"里唯一不能靠看一棵树解决的任务——它要遍历文件系统、
  按规则决策、处理冲突，并把每一步做成可核对、可重跑的东西。它也是本文"任务级靶子"
  之一（见 docs\方法谱系与代价测量.md 的靶子 B）。

  规则（固定，不靠模型判断）：
    1. 按扩展名分到 文档 / 表格 / 图片 / 视频 / 压缩包 / 其他；未知扩展进"其他"。
    2. 0 字节单独进 其他\_空文件\。
    3. 内容重复（MD5 相同）只保留**第一份**，其余进 重复\，并在报告里写清它是谁的副本。
    4. 目标重名不覆盖，依次加 -2、-3……（先到先得，按路径排序决定先后）。
    5. 已经落在目标区（归档\）里的文件不再处理 —— 因此**重跑是幂等的**，第二次应当 0 变化。

  用法：
    pwsh -NoProfile -File archive.ps1 -Root 'E:\target-drill\inbox' -Out 'E:\target-drill\归档' -DryRun
    pwsh -NoProfile -File archive.ps1 -Root 'E:\target-drill\inbox' -Out 'E:\target-drill\归档'

  输出：一行 JSON {ok, root, out, dryRun, total, moved, dup, empty, renamed, failed, ms, files[]}
  同时在 -Out 下写 manifest.json / manifest.csv / 归档报告.md
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)][string]$Root,
  [Parameter(Mandatory = $true)][string]$Out,
  [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
$sw = [Diagnostics.Stopwatch]::StartNew()

if (-not (Test-Path -LiteralPath $Root)) { throw "根目录不存在：$Root" }
$Root = (Resolve-Path -LiteralPath $Root).Path
$Out = [System.IO.Path]::GetFullPath($Out)
if (-not (Test-Path -LiteralPath $Out)) { if (-not $DryRun) { New-Item -ItemType Directory -Path $Out -Force | Out-Null } }

$map = [ordered]@{
  '文档'  = @('.pdf', '.docx', '.doc', '.txt', '.md', '.rtf', '.pptx', '.ppt')
  '表格'  = @('.xlsx', '.xls', '.csv', '.tsv')
  '图片'  = @('.jpg', '.jpeg', '.png', '.gif', '.webp', '.bmp', '.svg')
  '视频'  = @('.mp4', '.mov', '.avi', '.mkv', '.wmv')
  '压缩包' = @('.zip', '.7z', '.rar', '.tar', '.gz')
}

function Get-Category([string]$ext) {
  foreach ($k in $map.Keys) { if ($map[$k] -contains $ext) { return $k } }
  return '其他'
}

# 收集：排除目标区自身，避免把归档结果再归档一遍
$all = Get-ChildItem -LiteralPath $Root -File -Recurse -ErrorAction SilentlyContinue |
  Where-Object { -not $_.FullName.StartsWith($Out + '\', 'OrdinalIgnoreCase') } |
  Sort-Object FullName

$seen = @{}          # md5 -> 首份路径
$used = @{}          # 目标相对路径 -> 次数（防重名）
$files = New-Object System.Collections.ArrayList
$moved = 0; $dup = 0; $empty = 0; $renamed = 0; $failed = 0

foreach ($f in $all) {
  $rel = $f.FullName.Substring($Root.Length).TrimStart('\')
  $ext = $f.Extension.ToLowerInvariant()
  $cat = Get-Category $ext
  $isDup = $false
  $md5 = $null

  if ($f.Length -eq 0) {
    $empty++
    $cat = '其他\_空文件'
  } else {
    try { $md5 = (Get-FileHash -LiteralPath $f.FullName -Algorithm MD5).Hash }
    catch { $failed++; [void]$files.Add([pscustomobject]@{ from = $rel; to = $null; action = 'failed'; why = "$($_.Exception.Message)" }); continue }
    if ($seen.ContainsKey($md5)) {
      $dup++; $isDup = $true; $cat = '重复'
    } else { $seen[$md5] = $rel }
  }

  $base = [System.IO.Path]::GetFileNameWithoutExtension($f.Name)
  $targetDir = Join-Path $Out $cat
  $name = $f.Name
  $key = (Join-Path $cat $name)
  if ($used.ContainsKey($key) -or (Test-Path -LiteralPath (Join-Path $targetDir $name))) {
    $i = 2
    do { $name = "$base-$i$ext"; $key = (Join-Path $cat $name); $i++ } while ($used.ContainsKey($key) -or (Test-Path -LiteralPath (Join-Path $targetDir $name)))
    $renamed++
  }
  $used[$key] = 1

  $dest = Join-Path $targetDir $name
  $action = if ($isDup) { 'moved-as-dup' } elseif ($name -ne $f.Name) { 'moved-renamed' } else { 'moved' }
  if (-not $DryRun) {
    try {
      if (-not (Test-Path -LiteralPath $targetDir)) { New-Item -ItemType Directory -Path $targetDir -Force | Out-Null }
      Move-Item -LiteralPath $f.FullName -Destination $dest -Force
      $moved++
    } catch {
      $failed++
      [void]$files.Add([pscustomobject]@{ from = $rel; to = $null; action = 'failed'; why = "$($_.Exception.Message)"; bytes = $f.Length })
      continue
    }
  } else { $moved++ }

  [void]$files.Add([pscustomobject]@{
      from = $rel; to = (Join-Path $cat $name); action = $action
      bytes = $f.Length; md5 = $md5; dupOf = if ($isDup) { $seen[$md5] } else { $null }
    })
}

# 清掉搬空的目录（自底向上，只删空目录）
$dirsGone = 0
if (-not $DryRun) {
  $dirs = Get-ChildItem -LiteralPath $Root -Directory -Recurse -ErrorAction SilentlyContinue |
    Where-Object { -not $_.FullName.StartsWith($Out, 'OrdinalIgnoreCase') } |
    Sort-Object { $_.FullName.Length } -Descending
  foreach ($d in $dirs) {
    try {
      if (-not (Get-ChildItem -LiteralPath $d.FullName -Force)) { Remove-Item -LiteralPath $d.FullName -Force; $dirsGone++ }
    } catch { }
  }
}

$sw.Stop()
$ms = [int]$sw.ElapsedMilliseconds
$perFile = if ($all.Count) { [Math]::Round($ms / $all.Count, 1) } else { 0 }

$result = [pscustomobject]@{
  ok = ($failed -eq 0); root = $Root; out = $Out; dryRun = [bool]$DryRun
  total = $all.Count; moved = $moved; dup = $dup; empty = $empty; renamed = $renamed
  failed = $failed; dirsRemoved = $dirsGone; ms = $ms; msPerFile = $perFile
  files = $files
}

if (-not $DryRun) {
  $result | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $Out 'manifest.json') -Encoding utf8
  $files | Export-Csv -LiteralPath (Join-Path $Out 'manifest.csv') -NoTypeInformation -Encoding utf8
  $lines = @(
    "# 归档报告", "",
    "- 根目录：``$Root``", "- 目标：``$Out``",
    "- 文件总数：**$($all.Count)**；成功：**$moved**；失败：**$failed**",
    "- 内容重复：**$dup**（只保留首份，其余进 ``重复\``）",
    "- 0 字节：**$empty**（进 ``其他\_空文件\``）",
    "- 重名改写：**$renamed**",
    "- 清理空目录：**$dirsGone**",
    "- 总耗时：**$ms ms**（$perFile ms/文件）", "",
    "| 源 | 去向 | 动作 | 字节 |", "|---|---|---|---|"
  )
  foreach ($r in $files) { $lines += "| $($r.from) | $($r.to) | $($r.action) | $($r.bytes) |" }
  $lines | Set-Content -LiteralPath (Join-Path $Out '归档报告.md') -Encoding utf8
}

$result | ConvertTo-Json -Depth 5 -Compress