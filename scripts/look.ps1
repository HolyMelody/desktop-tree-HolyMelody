# look.ps1 — 统一观察入口，四级阶梯：UIA 语义树 → CDP 语义树 → OCR 视觉层 → 放弃并报告。
# App 只解析一次；所有降级通道绑定同一个窗口，不扫描其他应用的调试端口。
#
#   pwsh -NoProfile -File look.ps1 -App Doubao.exe
#   pwsh -NoProfile -File look.ps1 -App Doubao.exe -Match '文件'      # 有界 UIA，没有答案时走 OCR
#   pwsh -NoProfile -File look.ps1 -Window w-123 -Vision             # 强制只看视觉层
#   pwsh -NoProfile -File look.ps1 -Window w-123 -Match 设置 -CdpPort 9222 # 调用方已确认属于目标应用
[CmdletBinding()]
param(
    [string]$App,
    [string]$Window,
    [string]$Match,
    [int]$Max = 60,
    [int]$Warm = 1,
    [ValidateRange(1000,60000)][int]$TimeoutMs = 8000,
    [int]$CdpPort = 0,
    [switch]$Vision,
    [switch]$NoCdp,
    [switch]$Json,
    [switch]$Both
)

$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$dump = Join-Path $here 'dump.ps1'
$see = Join-Path $here 'see.ps1'
$cdp = Join-Path $here 'cdp.ps1'
. (Join-Path $here 'resolve-window.ps1')
. (Join-Path $here 'tool-runtime.ps1')

function Convert-ToolResult([string]$raw) {
    $payload = ConvertFrom-DesktopTreeJson -Text $raw
    if ($payload) {
        if ($payload.error) {
            $code = [string]$payload.error.code
            return [pscustomobject]@{ payload=$null; error=[pscustomobject]@{code=$(if($code){$code}else{'TOOL_ERROR'});message=[string]$payload.error.message;details=$payload.error}; raw=$raw.Trim() }
        }
        if ($payload.ok -eq $false -and $payload.data.error) {
            return [pscustomobject]@{ payload=$null; error=[pscustomobject]@{code=[string]$payload.data.error.code;message=[string]$payload.data.error.message;details=$payload.data.error}; raw=$raw.Trim() }
        }
        if ($payload.ok -eq $false) {
            return [pscustomobject]@{ payload=$null; error=[pscustomobject]@{code='TOOL_ERROR';message='Tool reported an unsuccessful observation.'}; raw=$raw.Trim() }
        }
        return [pscustomobject]@{ payload=$payload; error=$null; raw=$raw.Trim() }
    }
    $text = $raw.Trim()
    if ($text -match '(?i)(?:ERR\s*)?\[([A-Z][A-Z0-9_]+)\]\s*(.*)') {
        $code = $Matches[1]
        $message = $Matches[2]
    } elseif ($text -match '(?i)\b(TIMEOUT|PERM_DENIED|APP_NOT_FOUND|WINDOW_NOT_FOUND|AMBIGUOUS_TARGET|WINDOW_DISCOVERY_FAILED)\b') {
        $code = $Matches[1].ToUpperInvariant()
        $message = $text
    } else {
        $code = 'TOOL_OUTPUT_INVALID'
        $message = if ($text) { $text } else { 'Tool returned no output.' }
    }
    return [pscustomobject]@{ payload=$null; error=[pscustomobject]@{code=$code;message=$message}; raw=$text }
}

function Run-Dump {
    $a = @('-NoProfile', '-File', $dump, '-Json', '-Max', "$Max", '-Warm', "$Warm", '-TimeoutMs', "$TimeoutMs")
    if ($Window) { $a += @('-Window', $Window) }
    if ($Match) { $a += @('-Filter', $Match) }
    $raw = (& pwsh @a 2>&1 | Out-String)
    $result = Convert-ToolResult $raw
    if ($result.error) { return [pscustomobject]@{err=($result.error.code + ': ' + $result.error.message);error=$result.error;raw=$result.raw} }
    return $result.payload
}

function Run-See {
    $a = @('-NoProfile', '-File', $see, '-Json')
    if ($Window) { $a += @('-Window', $Window) }
    if ($Match) { $a += @('-Match', $Match) }
    $raw = (& pwsh @a 2>&1 | Out-String)
    $result = Convert-ToolResult $raw
    if ($result.error) { return [pscustomobject]@{err=($result.error.code + ': ' + $result.error.message);error=$result.error;raw=$result.raw} }
    return $result.payload
}

function Run-Cdp([int]$port) {
    if (-not $Match -or -not (Test-Path -LiteralPath $cdp)) { return $null }
    $raw = (& pwsh -NoProfile -File $cdp -Port $port -Match $Match -Json 2>&1 | Out-String)
    $result = Convert-ToolResult $raw
    if ($result.error) { return [pscustomobject]@{err=($result.error.code + ': ' + $result.error.message);error=$result.error} }
    return $result.payload
}

if (-not $App -and -not $Window) { Write-Output 'usage: look.ps1 -App <exe> | -Window <w-id> [-Match 词] [-Vision] [-Max N] [-CdpPort N]'; exit 2 }

# Resolve once without starting agent-desktop. All later reads use this exact id.
if (-not $Window) {
    try { $resolved = Resolve-DesktopTreeWindow -App $App -Windows @(Get-DesktopTreeNativeWindows) }
    catch { $resolved = [pscustomobject]@{ok=$false;error=[pscustomobject]@{code='WINDOW_DISCOVERY_FAILED';message=$_.Exception.Message}} }
    if (-not $resolved.ok) {
        if ($Json) {
            [pscustomobject]@{schema_version=1;ok=$false;channel='none';window=$null;target=[pscustomobject]@{window=$null;app=$App};items=@();status='error';matched=$null;needs_review=$true;uia=$null;uia_error=$null;cdp=$null;cdp_error=$null;vision_needed=$false;vision=$null;vision_error=$null;error=$resolved.error;uncertainty=@('Target window was not selected.');next=[pscustomobject]@{script='dump.ps1';arguments=@('-Windows','-Json');read_only=$true}} | ConvertTo-Json -Depth 8 -Compress
        } else {
            Write-Output ('ERR [' + $resolved.error.code + '] ' + $resolved.error.message)
            foreach ($candidate in @($resolved.error.candidates)) { Write-Output ('  ' + $candidate.id + '  ' + $candidate.app_name + ' | ' + $candidate.title) }
        }
        exit 1
    }
    $Window = [string]$resolved.data.id
}
if ($Window -match '^\d+$') { $Window = 'w-' + $Window }

# An explicit port means the caller has matched this endpoint to the target.
# Never discover arbitrary localhost ports while observing a specific application.
$cdpRes = $null
$cdpError = $null
$selectedCdpPort = 0
if ($CdpPort -gt 0 -and $Match -and -not ($Vision -or $NoCdp -or $Both)) {
    $selectedCdpPort = $CdpPort
    $candidate = Run-Cdp $selectedCdpPort
    if ($candidate -and $candidate.err) { $cdpError = $candidate.error }
    elseif ($candidate) { $cdpRes = $candidate }
}

# ---------- 第 1 层：UIA ----------
$d = $null
$uiaTimedOut = $false
$uiaError = $null
$fatalError = $null
if (-not $Vision -and -not ($cdpRes -and $cdpRes.matched -gt 0)) {
    $d = Run-Dump
}
if ($d -and $d.err) {
    $uiaError = if ($d.error) { $d.error } else { [pscustomobject]@{code='UIA_ERROR';message=[string]$d.err} }
    if ($uiaError.code -eq 'TIMEOUT') {
        $uiaTimedOut = $true
        if (-not $Json) { Write-Output "! UIA 在 ${TimeoutMs} ms 内超时，转视觉层读取一次" }
        # Chromium 这次连骨架都不给：不是失败，是"该换下一层"的信号
        $d = $null
    }
    elseif ($uiaError.code -match '^(APP_NOT_FOUND|WINDOW_NOT_FOUND|WINDOW_DISCOVERY_FAILED|PERM_DENIED|AMBIGUOUS_TARGET)$') {
        $fatalError = $uiaError
        $d = $null
    }
    elseif ($d.err -match '(?i)thin') { $d = $null }
    else { $fatalError = $uiaError; $d = $null }
}

$refs = 0
$rows = @()
if ($d) {
    $refs = [int]$d.refTotal
    $rows = @($d.refs)
    foreach ($row in $rows) {
        $fullRef = if ($row.ref -and $d.snapshot) { ([string]$d.snapshot).TrimEnd(':') + ':' + $row.ref } else { $null }
        $row | Add-Member -NotePropertyName full_ref -NotePropertyValue $fullRef -Force
    }
}

$needVision = $Vision -or $Both -or $uiaTimedOut
if (-not $needVision -and $refs -eq 0) { $needVision = $true }
if (-not $needVision -and $Match -and $rows.Count -eq 0) { $needVision = $true }
if ($fatalError -and -not ($Vision -or $Both)) { $needVision = $false }
if ($cdpRes -and $cdpRes.matched -gt 0 -and -not $Both) { $needVision = $false }

# Both keeps UIA plus visual observation, with optional explicit CDP readback.
if ($Both -and $CdpPort -gt 0 -and $Match -and -not ($NoCdp -or $Vision)) {
    $selectedCdpPort = $CdpPort
    $candidate = Run-Cdp $selectedCdpPort
    if ($candidate -and $candidate.err) { $cdpError = $candidate.error }
    elseif ($candidate) { $cdpRes = $candidate }
}

if ($Json) {
    $out = [pscustomobject]@{
        schema_version = 1
        ok = $true
        window = $Window
        target = [pscustomobject]@{window=$Window;app=$App;cdp_association=$(if($cdpRes){'caller-supplied'}else{$null})}
        channel = 'none'
        status = 'observed'
        matched = $null
        needs_review = $false
        items = @()
        uncertainty = @()
        next = $null
        uia = if ($d) { [pscustomobject]@{ refs = $refs; rows = $rows.Count; warming = $d.warming; complete = $d.complete; snapshot=$d.snapshot; truncated=$d.truncated; items=$rows } } else { $null }
        uia_error = $uiaError
        error = $fatalError
        cdp = if ($cdpRes) { [pscustomobject]@{ port = $selectedCdpPort; matched = $cdpRes.matched; nodes = $cdpRes.count; target=$cdpRes.target; items=@($cdpRes.items) } } else { $null }
        cdp_error = $cdpError
        vision_needed = $needVision
        vision = $null
        vision_error = $null
    }
    if ($d) { $out.channel = 'uia'; $out.items = $rows }
    if ($cdpRes -and $cdpRes.matched -gt 0) { $out.channel = 'cdp'; $out.items = @($cdpRes.items) }
    if ($needVision) {
        $v = Run-See
        if ($v.err) { $out.vision_error = if ($v.error) { $v.error } else { [pscustomobject]@{code='VISION_ERROR';message=[string]$v.err} }; $out.ok = $false }
        else {
            $out.vision = [pscustomobject]@{ count = $v.count; engine = $v.engine; bounds=$v.bounds; items = @($v.items) }
            $out.channel = 'ocr'
            $out.items = @($v.items)
        }
    }
    if ($d -and (-not $d.complete -or $d.truncated)) { $out.uncertainty += 'UIA observation is partial or output was truncated.' }
    if ($uiaError) { $out.uncertainty += ('UIA: ' + $uiaError.code) }
    if ($cdpError) { $out.uncertainty += ('CDP: ' + $cdpError.code) }
    if ($fatalError) { $out.ok = $false }
    if ($Match) { $out.matched = @($out.items).Count }
    if (-not $out.ok) { $out.status = 'error'; $out.needs_review = $true }
    elseif (@($out.items).Count -eq 0) { $out.status = 'needs_review'; $out.needs_review = $true }
    elseif ($Match) { $out.status = 'matched' }
    if ($out.uncertainty.Count -gt 0) { $out.needs_review = $true }
    if (@($out.items).Count -eq 0 -and -not $fatalError) {
        $out.uncertainty += 'No matching content was returned; this does not prove that the requested control or text is absent.'
        $out.next = [pscustomobject]@{script='shot.ps1';arguments=@('-Window',$Window);read_only=$true;reason='Inspect layout, icons, or OCR omissions before another action.'}
    }
    $out | ConvertTo-Json -Depth 12 -Compress
    if (-not $out.ok) { exit 1 }
    exit 0
}

# ---------- 文本输出 ----------
if ($d) {
    $hdr = "# " + $d.window + '  [' + $d.win_id + ']  UIA ' + $refs + ' refs, 表内 ' + $rows.Count + ' 行'
    if ($d.warming -and $d.warming -match '->') { $hdr += '   唤醒 ' + $d.warming }
    Write-Output $hdr
    foreach ($r in $rows) {
        $line = if ($Match) { ($r.path + ' > ') + $r.ref + ' ' + $r.role } else { (' ' * ($r.d * 2)) + $(if ($r.ref) { $r.ref } else { '·' }) + '  ' + $r.role }
        if ($r.name) { $line += '  "' + $r.name + '"' }
        if ($r.value) { $line += '  = "' + $r.value + '"' }
        if ($r.auto) { $line += '  #' + $r.auto }
        if ($r.sts) { $line += '  [' + $r.sts + ']' }
        if ($r.acts) { $line += '  ' + $r.acts }
        Write-Output $line
    }
}

if ($fatalError) {
    Write-Output ("ERR [" + $fatalError.code + '] ' + $fatalError.message)
    exit 1
}

if ($cdpRes) {
    Write-Output ''
    Write-Output ("# CDP 层  port " + $selectedCdpPort + '  ' + $cdpRes.count + ' 节点, 命中 ' + $cdpRes.matched)
    foreach ($it in @($cdpRes.items | Select-Object -First 12)) {
        $pos = if ($null -ne $it.x) { "{0},{1}" -f $it.x, $it.y } else { '-' }
        Write-Output ("  {0,12}  {1,-14} {2}" -f $pos, $it.role, $it.name)
    }
    if ($cdpRes.matched -gt 0) {
        Write-Output ('动作（不移动指针，焦点影响需核验）：pwsh -NoProfile -File ' + $cdp + ' -Port ' + $selectedCdpPort + ' -Match "' + $Match + '" -Click')
    }
}

if ($needVision) {
    if ($d -and $refs -gt 0) { Write-Output ''; Write-Output '— UIA 里没有这个字，转视觉层 —' }
    $v = Run-See
    if ($v.err) {
        $visionError = if ($v.error) { '[' + $v.error.code + '] ' + $v.error.message } else { $v.err }
        Write-Output ('ERR 视觉层：' + $visionError)
        exit 1
    }
    Write-Output ('# 视觉层(' + $v.engine + ')  ' + $v.count + ' 条文字  ' + $v.bounds)
    foreach ($i in @($v.items)) { Write-Output ("  {0,5},{1,-5}  ""{2}""" -f $i.cx, $i.cy, $i.text) }
    if ($v.count -eq 0 -and $Match) { Write-Output ("! 视觉层也没匹配到「$Match」：换同义词，或该控件是纯图标。") }
    Write-Output "点击（会抢焦点）：pwsh -NoProfile -File '$here\ad.ps1' mouse-click --xy <绝对X>,<绝对Y> --headed"
}

if ($refs -gt 0 -and -not $needVision -and -not $cdpRes) {
    Write-Output ''
    Write-Output "act: pwsh -NoProfile -File '$here\ad.ps1' click '<snap>:eN'  /  set-value  /  type"
}
