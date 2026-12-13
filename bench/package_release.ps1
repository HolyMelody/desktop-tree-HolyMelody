<# Build a tracked-source archive and verify extracted files by SHA-256. Runtime paths expect the documented install directory. #>
[CmdletBinding()]
param([string]$OutputDirectory)
$ErrorActionPreference = 'Stop'
$root = [IO.Path]::GetFullPath((Split-Path -Parent $PSScriptRoot))
if (-not $OutputDirectory) { $OutputDirectory = Join-Path $env:TEMP ('desktop-tree-release-' + (Get-Date -Format 'yyyyMMdd-HHmmss')) }
$OutputDirectory = [IO.Path]::GetFullPath($OutputDirectory)
if (Test-Path -LiteralPath $OutputDirectory) { throw "Output directory already exists: $OutputDirectory" }
$rootPrefix = $root.TrimEnd([IO.Path]::DirectorySeparatorChar) + [IO.Path]::DirectorySeparatorChar
if ($OutputDirectory.StartsWith($rootPrefix,[StringComparison]::OrdinalIgnoreCase)) { throw 'Output directory must be outside the repository' }
$status = & git -C $root status --porcelain --untracked-files=normal
if ($LASTEXITCODE -ne 0) { throw 'git status failed' }
if (@($status | Where-Object { $_.Trim() }).Count -gt 0) { throw 'Release packaging requires a clean working tree and index' }
$revision = (& git -C $root rev-parse HEAD).Trim()
if ($LASTEXITCODE -ne 0 -or -not $revision) { throw 'Unable to read source revision' }
$parent = Split-Path -Parent $OutputDirectory
New-Item -ItemType Directory -Path $parent -Force | Out-Null
$stage = Join-Path $parent ('.desktop-tree-stage-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $stage | Out-Null
$zipPath = Join-Path $OutputDirectory 'desktop-tree-HolyMelody.zip'
try {
  $listed = & git -C $root ls-files --cached -z
  if ($LASTEXITCODE -ne 0) { throw 'git ls-files failed' }
  $paths = @(([string]$listed) -split [char]0 | Where-Object { $_ })
  if ($paths.Count -lt 1) { throw 'No distributable files found' }
  $entries = [Collections.Generic.List[object]]::new()
  foreach ($relative in $paths) {
    $source = Join-Path $root $relative
    if (-not (Test-Path -LiteralPath $source -PathType Leaf)) { continue }
    $destination = Join-Path $stage $relative
    $destinationParent = Split-Path -Parent $destination
    New-Item -ItemType Directory -Path $destinationParent -Force | Out-Null
    Copy-Item -LiteralPath $source -Destination $destination
    $entries.Add([pscustomobject]@{path=$relative.Replace('\','/');sha256=(Get-FileHash -LiteralPath $destination -Algorithm SHA256).Hash.ToLowerInvariant();bytes=(Get-Item -LiteralPath $destination).Length})
  }
  $manifest = [ordered]@{schemaVersion=1;createdAt=(Get-Date).ToString('o');sourceRevision=$revision;source='clean Git commit tracked files';fileCount=$entries.Count;files=@($entries)}
  $manifest | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $stage 'PACKAGE-MANIFEST.json') -Encoding UTF8
  New-Item -ItemType Directory -Path $OutputDirectory | Out-Null
  Compress-Archive -Path (Join-Path $stage '*') -DestinationPath $zipPath -CompressionLevel Optimal
  $extract = Join-Path $parent ('.desktop-tree-extract-' + [guid]::NewGuid().ToString('N'))
  try {
    Expand-Archive -LiteralPath $zipPath -DestinationPath $extract
    $readback = Get-Content -LiteralPath (Join-Path $extract 'PACKAGE-MANIFEST.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($entry in $readback.files) {
      $unpacked = Join-Path $extract ($entry.path.Replace('/',[IO.Path]::DirectorySeparatorChar))
      if (-not (Test-Path -LiteralPath $unpacked -PathType Leaf)) { throw "Package file missing after extraction: $($entry.path)" }
      $actual = (Get-FileHash -LiteralPath $unpacked -Algorithm SHA256).Hash.ToLowerInvariant()
      if ($actual -ne $entry.sha256) { throw "Package hash mismatch: $($entry.path)" }
    }
    $actualFiles = @(Get-ChildItem -LiteralPath $extract -Recurse -File | Where-Object Name -ne 'PACKAGE-MANIFEST.json').Count
    if ($actualFiles -ne $readback.fileCount) { throw "Package file count mismatch: manifest=$($readback.fileCount), extracted=$actualFiles" }
    $zipHash = (Get-FileHash -LiteralPath $zipPath -Algorithm SHA256).Hash.ToLowerInvariant()
    Set-Content -LiteralPath (Join-Path $OutputDirectory 'SHA256SUMS.txt') -Value ("$zipHash  desktop-tree-HolyMelody.zip") -Encoding ascii
    $summary = [ordered]@{archive=$zipPath;sha256=$zipHash;fileCount=$readback.fileCount;extractedFilesVerified=$actualFiles;verification='all manifest SHA-256 values matched after extraction'}
    $summary | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path $OutputDirectory 'package-summary.json') -Encoding UTF8
    $check = Get-Content -LiteralPath (Join-Path $OutputDirectory 'package-summary.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($check.fileCount -ne $check.extractedFilesVerified -or $check.sha256 -ne $zipHash) { throw 'Package summary readback failed' }
    Write-Output "PACKAGE_PASS archive=$zipPath files=$actualFiles sha256=$zipHash"
  } finally { Remove-Item -LiteralPath $extract -Recurse -Force -ErrorAction SilentlyContinue }
} finally { Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue }
