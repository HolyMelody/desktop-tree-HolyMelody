[CmdletBinding()]
param(
    [string]$App,
    [string]$Window,
    [string]$Root,
    [int]$Max = 100,
    [int]$Fold = 6,
    [int]$Warm = 1,
    [ValidateRange(1000,60000)][int]$TimeoutMs = 8000,
    [string]$Filter,
    [switch]$Windows,
    [switch]$Json,
    [switch]$NoActions
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'agent-desktop-env.ps1')
. (Join-Path $PSScriptRoot 'resolve-window.ps1')
. (Join-Path $PSScriptRoot 'tool-runtime.ps1')
$ad = 'agent-desktop'

function Invoke-Ad([string[]]$AdArgs) {
    $result = Invoke-DesktopTreeProcess -FilePath $ad -ArgumentList $AdArgs -TimeoutMs ($TimeoutMs + 2500)
    if ($result.error -and $result.error.code -ne 'PROCESS_EXIT_FAILED') {
        return ([pscustomobject]@{ok=$false;error=$result.error} | ConvertTo-Json -Compress -Depth 4)
    }
    if (ConvertFrom-DesktopTreeJson -Text $result.stdout) { return $result.stdout.Trim() }
    if (ConvertFrom-DesktopTreeJson -Text $result.stderr) { return $result.stderr.Trim() }
    return (($result.stdout, $result.stderr) -join "`n").Trim()
}

function Get-Payload([string]$Text) {
    return ConvertFrom-DesktopTreeJson -Text $Text
}

function Count-Refs([string]$Text) { return ([regex]::Matches($Text, '"ref_id"')).Count }

function Stop-DumpWithError($Payload) {
    if ($Json) { $Payload | ConvertTo-Json -Compress -Depth 12 }
    else { Write-Output ("ERR [" + $Payload.error.code + "] " + $Payload.error.message) }
    exit 1
}

$actionMap = @{
    'Click' = 'click'; 'SetValue' = 'set'; 'SetFocus' = ''; 'Expand' = 'exp'; 'Collapse' = 'col'
    'Scroll' = 'scr'; 'ScrollTo' = 'scrollto'; 'Toggle' = 'tog'; 'Check' = 'chk'; 'Uncheck' = 'unchk'
    'Select' = 'sel'; 'Invoke' = 'inv'; 'Press' = 'press'; 'Value' = ''
}

$stateMap = @{
    'disabled' = 'off'; 'offscreen' = 'offs'; 'haspopup' = 'pop'; 'checked' = 'on'
    'expanded' = 'exp'; 'selected' = 'sel'; 'focused' = 'foc'; 'readonly' = 'ro'
    'unavailable' = 'na'; 'busy' = 'busy'
}

# ---------- 窗口清单 ----------
if ($Windows) {
    $payload = Get-Payload (Invoke-Ad @('list-windows'))
    if (-not $payload) { Stop-DumpWithError ([pscustomobject]@{ok=$false; error=@{code='INVALID_RESPONSE'; message='Unable to parse agent-desktop window list.'}}) }
    if (-not $payload.ok) { Stop-DumpWithError $payload }
    $rows = @($payload.data | ForEach-Object {
        $b = $_.bounds
        [pscustomobject]@{
            id = $_.id; app = $_.app_name; title = $_.title
            focus = [int]$_.is_focused; min = [int]$_.minimized
            size = "$([int]$b.width)x$([int]$b.height)"
        }
    })
    if ($Json) { $rows | ConvertTo-Json -Compress; exit 0 }
    Write-Output ("# windows: " + $rows.Count)
    foreach ($r in $rows) {
        $mark = if ($r.focus) { '*' } elseif ($r.min) { '-' } else { ' ' }
        Write-Output ("{0} {1,-11} {2,-10} {3}" -f $mark, $r.id, $r.size, ($r.app + ' | ' + $r.title))
    }
    Write-Output "# * focused   - minimized"
    exit 0
}

if (-not $App -and -not $Window) {
    Write-Output "usage: dump.ps1 -App <exe> | -Window <w-id> | -Windows   [-Filter 词] [-Max N] [-Warm 3]"
    exit 2
}

# ---------- 快照（带 Chromium 唤醒重试） ----------
$adArgs = @('snapshot', '-i')
# An explicit ID is already an unambiguous target and needs no extra listing.
if ($App -and -not $Window) {
    $discovered = Get-Payload (Invoke-Ad @('list-windows'))
    $discoveryError = $null
    if (-not $discovered) {
        $discoveryError = [pscustomobject]@{code='INVALID_RESPONSE'; message='Unable to parse agent-desktop window list.'}
    } elseif (-not $discovered.ok) { $discoveryError = $discovered.error }
    $knownWindows = if ($discovered -and $discovered.ok) { @($discovered.data) } else { @() }
    $resolved = Resolve-DesktopTreeWindow -App $App -Windows $knownWindows -DiscoveryError $discoveryError -NativeFallback
    if (-not $resolved.ok) { Stop-DumpWithError $resolved }
    $Window = [string]$resolved.data.id
}
if ($Window) { $adArgs += @('--window-id', $Window) }
if ($Root) { $adArgs += @('--root', $Root) }
$adArgs += @('--timeout-ms', [string]$TimeoutMs)

$best = $null; $bestRefs = -1; $lastErr = $null; $trace = @(); $attempts = 0
$tries = [Math]::Max(1, $Warm)

for ($i = 1; $i -le $tries; $i++) {
    $attempts = $i
    $text = Invoke-Ad $adArgs
    $payload = Get-Payload $text
    if (-not $payload) { $trace += 'noout'; if ($i -lt $tries) { Start-Sleep -Milliseconds 700 }; continue }
    if (-not $payload.ok) {
        $lastErr = $payload
        $trace += $payload.error.code
        if ($payload.error.code -in @('PERM_DENIED', 'APP_NOT_FOUND', 'WINDOW_NOT_FOUND', 'INVALID_ARGUMENT', 'TIMEOUT')) { break }
        if ($i -lt $tries) { Start-Sleep -Milliseconds 800 }
        continue
    }
    $c = Count-Refs $text
    $trace += [string]$c
    if ($c -gt $bestRefs) { $bestRefs = $c; $best = $payload }
    if ($c -ge 20) { break }
    if ($c -ge 8 -and $payload.data.complete) { break }
    if ($c -eq 0 -and $i -lt $tries) { Start-Sleep -Milliseconds 900 }
}

if (-not $best) {
    if ($lastErr) {
        if ($Json) { $lastErr | ConvertTo-Json -Compress -Depth 12; exit 1 }
        Write-Output ("ERR [" + $lastErr.error.code + "] " + $lastErr.error.message)
        if ($lastErr.error.recovery.strategy) { Write-Output ("hint: " + $lastErr.error.recovery.strategy) }
    }
    else {
        if ($Json) {
            [ordered]@{ ok=$false; error=@{code='INVALID_RESPONSE'; message='Unable to parse agent-desktop snapshot output.'} } | ConvertTo-Json -Compress -Depth 4
            exit 1
        }
        Write-Output "ERR 无法解析快照输出"
    }
    exit 1
}

$payload = $best
$snap = $payload.data.snapshot_id
$win = $payload.data.window
$incomplete = -not $payload.data.complete
$rows = New-Object System.Collections.Generic.List[object]
$foldedCount = 0
$truncated = $false

$treeKids = @()
if ($null -ne $payload.data.tree.children) { $treeKids = @($payload.data.tree.children) | Where-Object { $null -ne $_ } }
$zeroTree = ($bestRefs -eq 0 -and @($treeKids).Count -eq 0)

function Short-Ref([string]$r) {
    if (-not $r) { return '' }
    $i = $r.LastIndexOf(':')
    if ($i -ge 0) { return $r.Substring($i + 1) }
    return $r
}

function Compact-Actions($acts) {
    if (-not $acts) { return '' }
    $out = @()
    foreach ($a in $acts) {
        $m = if ($actionMap.ContainsKey($a)) { $actionMap[$a] } else { $a.ToLower() }
        if ($m -and ($out -notcontains $m)) { $out += $m }
    }
    return ($out -join ',')
}

function Compact-States($sts) {
    if (-not $sts) { return '' }
    $out = @()
    foreach ($s in $sts) { $out += if ($stateMap.ContainsKey($s)) { $stateMap[$s] } else { $s } }
    return ($out -join ',')
}

function Walk($node, [int]$depth, [string[]]$path) {
    if ($rows.Count -ge $Max) { $script:truncated = $true; return }

    $ref = Short-Ref $node.ref_id
    $role = $node.role
    $name = if ($node.name) { $node.name } else { '' }
    $nameShort = if ($name.Length -gt 48) { $name.Substring(0, 45) + '...' } else { $name }
    $val = $node.value
    if ($val -and $val.Length -gt 40) { $val = $val.Substring(0, 37) + '...' }
    $auto = if ($node.native_id -and $node.native_id.value) { $node.native_id.value } else { '' }

    $kids = @()
    if ($null -ne $node.children) { $kids = @($node.children) | Where-Object { $null -ne $_ } }
    $kids = @($kids)
    $hasKids = $kids.Count -gt 0
    $kidRefs = @($kids | Where-Object { $null -ne $_.ref_id }).Count
    $foldHere = $hasKids -and $kids.Count -gt $Fold -and $kidRefs -eq 0 -and $depth -ge 1

    $match = $true
    if ($Filter) {
        $hay = $role + ' ' + $name + ' ' + $auto + ' ' + "$val"
        $match = ($hay.IndexOf($Filter, [StringComparison]::OrdinalIgnoreCase) -ge 0)
    }

    if ($match) {
        $rows.Add([pscustomobject]@{
            d = $depth; ref = $ref; role = $role; name = $nameShort; value = $val; auto = $auto
            acts = if ($NoActions) { '' } else { Compact-Actions $node.available_actions }
            sts = Compact-States $node.states; kids = $kids.Count; fold = $foldHere
            path = ($path -join ' > ')
        })
    }
    elseif ($hasKids -and $kids.Count -gt $Fold -and $kidRefs -eq 0 -and $depth -ge 1) {
        $script:foldedCount++
        return
    }

    if (-not $hasKids) { return }
    if ($foldHere) { return }

    $label = $role
    if ($name) { $label = $role + '(' + $nameShort + ')' }
    $newPath = @($path) + $label
    foreach ($k in $kids) { Walk $k ($depth + 1) $newPath }
}

Walk $payload.data.tree 0 @()

# ---------- 输出 ----------
if ($Json) {
    [pscustomobject]@{
        window = $win.title; win_id = $win.id; snapshot = $snap
        complete = -not $incomplete; warming = ($trace -join '->')
        refTotal = $bestRefs
        total = $rows.Count; truncated = $truncated; refs = $rows
    } | ConvertTo-Json -Depth 6 -Compress
    exit 0
}

$title = if ($win.title) { $win.title } else { '(untitled)' }
$hdr = "# $title  [$($win.id)]  $($rows.Count) rows  snap $snap"
if ($incomplete) { $hdr += "  !PARTIAL nodes=$($payload.data.nodes_observed)" }
Write-Output $hdr
if ($attempts -gt 1) { Write-Output ("~ 唤醒 " + $attempts + " 次: " + ($trace -join ' -> ') + " refs") }

foreach ($r in $rows) {
    if ($Filter) {
        $line = ($r.path + ' > ') + $r.ref + ' ' + $r.role
        if ($r.name) { $line += ' "' + $r.name + '"' }
        if ($r.value) { $line += ' = "' + $r.value + '"' }
        if ($r.auto) { $line += ' #' + $r.auto }
    }
    else {
        $ind = ' ' * ($r.d * 2)
        $line = $ind + $(if ($r.ref) { $r.ref } else { '·' })
        $line += '  ' + $r.role
        if ($r.name) { $line += '  "' + $r.name + '"' }
        if ($r.value) { $line += '  = "' + $r.value + '"' }
        if ($r.auto) { $line += '  #' + $r.auto }
    }
    if ($r.sts) { $line += '  [' + $r.sts + ']' }
    if ($r.acts) { $line += '  ' + $r.acts }
    if ($r.fold) { $line += '  ▸' + $r.kids }
    Write-Output $line
}

if ($truncated) { Write-Output "… 截断于 $Max 行：用 -Filter <词> 收窄，或 -Max 放宽" }
if ($foldedCount -gt 0) { Write-Output "… 另有 $foldedCount 个无 ref 的空壳容器被折叠（不影响可点击控件）" }

if ($Filter -and $rows.Count -eq 0) {
    Write-Output "! -Filter '$Filter' 没命中任何控件（$bestRefs 个 ref 里都没有）。"
    Write-Output "  可能：该文字在无名的 group 里（Chromium 语义缺失，见 references/electron.md），或不在 name/role/id/value 里。"
    Write-Output "  下一步：去掉 -Filter 用 -Max 40 看全表，或换更短的关键词。"
}
if ($zeroTree) {
    Write-Output "! 本次没有读到可用 UIA 控件：$($win.app_name)，可能未就绪或为自绘界面"
    Write-Output "  下一步：使用已确认的 CDP 端点，或截图/OCR；零控件不能证明应用永远没有无障碍支持"
}
elseif ($incomplete) {
    Write-Output "! 本次只读到 $($payload.data.nodes_observed) 个节点：优先局部定位或切换已知通道，避免反复读取全树"
}
Write-Output "act: pwsh -NoProfile -File '$PSScriptRoot\ad.ps1' click '${snap}:eN'  /  set-value / type / press"
