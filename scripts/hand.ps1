<#
  hand.ps1 — 常驻的"手"：一个只读 UIA、只发语义动作的本地服务，用命名管道收发 JSON。

  为什么需要：agent-desktop 每次调用都要起一个 node 进程，单步固定开销约 0.8–1.1 s；
  把 UIA 留在进程内、管道收发，单步只剩树遍历本身（实测见 docs/常驻手实测.md）。
  它不移动指针、不抢前台、不模拟键鼠：只做 UIA 读取与语义动作，动作通道分级见下方。

  用法：
    pwsh -NoProfile -File hand.ps1 -Serve                     # 前台服务（另开窗口）
    pwsh -NoProfile -File hand.ps1 -Op ping
    pwsh -NoProfile -File hand.ps1 -Op windows
    pwsh -NoProfile -File hand.ps1 -Op dump -Window w-1234
    pwsh -NoProfile -File hand.ps1 -Op dump -Window w-1234 -Patterns     # 附带逐项探测动作能力（慢）
    pwsh -NoProfile -File hand.ps1 -Op find -Class Edit
    pwsh -NoProfile -File hand.ps1 -Op setvalue -Ref 3 -Value "hello"
    pwsh -NoProfile -File hand.ps1 -Op get -Ref 3
    pwsh -NoProfile -File hand.ps1 -Op shutdown

  协议：一行一个 JSON，请求 {op,window,type,class,name,ref,value,max,patterns}，响应 {ok,...}。
  ref 是服务进程内的缓存下标，只在该次 dump 之后有效；失效返回 STALE_REF。

  动作通道分级（重要）：
    value    UIA ValuePattern.SetValue —— 首选，跨进程、无焦点。
    wm_text  SendMessage(WM_SETTEXT)  —— 传统 Win32 控件的兜底。记事本的 Edit 在 UIA 里
             只暴露成 Pane 且无 ValuePattern，但直发 WM_SETTEXT 可写、WM_GETTEXT 可读。
    legacy   部分控件只支持 MSAA；本机 .NET Framework 缺 LegacyIAccessiblePattern 类型，
             此路暂不可用，遇到即返回 NO_PATTERN，由上层退回 agent-desktop。
#>
[CmdletBinding()]
param(
  [ValidateSet('ping','windows','dump','find','locate','invoke','setvalue','get','rect','click','shutdown')]
  [string]$Op = 'ping',
  [string]$Window,
  [string]$Type,
  [string]$Class,
  [string]$Name,
  [int]$Ref = -1,
  [string]$Value,
  [int]$Max = 600,
  [switch]$Patterns,
  [switch]$Serve,
  [string]$PipeName = 'desktop-tree-hand',
  [int]$ConnectTimeoutMs = 2000,
  [int]$X = -1,
  [int]$Y = -1,
  [ValidateSet('post','cursor')][string]$ClickMode = 'post',
  [int]$HoldMs = 30
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
if (-not ('Hand.Native' -as [type])) {
  Add-Type -Namespace Hand -Name Native -MemberDefinition @'
[DllImport("user32.dll", CharSet = CharSet.Unicode)]
public static extern IntPtr SendMessage(IntPtr hWnd, uint msg, IntPtr wParam, string lParam);
[DllImport("user32.dll", CharSet = CharSet.Unicode)]
public static extern IntPtr SendMessage(IntPtr hWnd, uint msg, IntPtr wParam, System.Text.StringBuilder lParam);
[DllImport("user32.dll", CharSet = CharSet.Unicode)]
public static extern IntPtr SendMessage(IntPtr hWnd, uint msg, IntPtr wParam, IntPtr lParam);
[DllImport("user32.dll")]
public static extern bool PostMessage(IntPtr hWnd, uint msg, IntPtr wParam, IntPtr lParam);
[DllImport("user32.dll")]
public static extern bool SetCursorPos(int x, int y);
[DllImport("user32.dll")]
public static extern bool GetCursorPos(out POINT p);
[DllImport("user32.dll")]
public static extern bool ClientToScreen(IntPtr hWnd, ref POINT p);
[DllImport("user32.dll")]
public static extern IntPtr ChildWindowFromPointEx(IntPtr hWnd, POINT p, uint flags);
[DllImport("user32.dll")]
public static extern int MapWindowPoints(IntPtr from, IntPtr to, ref POINT p, uint n);
[DllImport("user32.dll")]
public static extern void mouse_event(uint flags, uint dx, uint dy, uint data, System.IntPtr extra);
[DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
[DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr ctx);
[DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT2 r);
[DllImport("user32.dll")] public static extern bool GetClientRect(IntPtr h, out RECT2 r);
[StructLayout(LayoutKind.Sequential)] public struct RECT2 { public int L; public int T; public int R; public int B; }
[StructLayout(LayoutKind.Sequential)]
public struct POINT { public int X; public int Y; }
'@
}
$WM_SETTEXT = 0x000C
# 坐标统一到物理像素。本进程不声明 DPI 感知时，Win32 会把传入坐标按 125%/150% 虚拟化，
# 症状是"同一坐标有时命中、有时落在控件旁边"，且与 UIA 返回的矩形对不上（UIA 是物理像素）。
try {
  if (-not [Hand.Native]::SetProcessDpiAwarenessContext([IntPtr](-4))) { [void][Hand.Native]::SetProcessDPIAware() }
} catch { try { [void][Hand.Native]::SetProcessDPIAware() } catch { } }
$WM_GETTEXT = 0x000D
$WM_GETTEXTLENGTH = 0x000E

$AE = [System.Windows.Automation.AutomationElement]
$TS = [System.Windows.Automation.TreeScope]
$script:Cache = New-Object System.Collections.ArrayList

function Get-ElementByWindowId([string]$wid) {
  $h = [int64]($wid -replace '^w-', '')
  $el = $AE::FromHandle([IntPtr]$h)
  if (-not $el) { throw '窗口句柄无效' }
  return $el
}

function Test-Pattern($el, $pattern) {
  $obj = $null
  try { return $el.TryGetCurrentPattern($pattern, [ref]$obj) } catch { return $false }
}

function Get-ElHwnd($el) {
  try { return [int64]$el.Current.NativeWindowHandle } catch { return 0 }
}

# 元素中心 → 窗口客户坐标（都在本进程内算，故与 UIA 的物理像素一致）。
# 外部不要自己拿屏幕矩形减窗口原点再传进来：调用方若不做 DPI 感知，屏幕矩形与窗口矩形不在同一空间，
# 实测会整体偏 1/1.5，点 B 落到 C 上。
function Get-ClientCenter($el, [IntPtr]$hwnd) {
  $r = $el.Current.BoundingRectangle
  # 屏幕点 → 客户点必须走 MapWindowPoints：直接减 GetWindowRect 的左上角会带上标题栏与边框
  # （实测 150% DPI 下差 (12,46) 像素，表现为"点 A 打开了 B"）。
  $pt = New-Object 'Hand.Native+POINT'
  $pt.X = [int]($r.X + $r.Width / 2)
  $pt.Y = [int]($r.Y + $r.Height / 2)
  [void][Hand.Native]::MapWindowPoints([IntPtr]::Zero, $hwnd, [ref]$pt, 1)
  return [pscustomobject]@{ x = $pt.X; y = $pt.Y; w = [int]$r.Width; h = [int]$r.Height }
}

function Send-WmText([int64]$hwnd, [string]$text) {
  [void][Hand.Native]::SendMessage([IntPtr]$hwnd, [uint32]$WM_SETTEXT, [IntPtr]::Zero, [string]$text)
}

function Receive-WmText([int64]$hwnd) {
  $len = [int][Hand.Native]::SendMessage([IntPtr]$hwnd, [uint32]$WM_GETTEXTLENGTH, [IntPtr]::Zero, [IntPtr]::Zero)
  $cap = [Math]::Max(8, [Math]::Min($len + 2, 65536))
  $sb = [System.Text.StringBuilder]::new($cap)
  [void][Hand.Native]::SendMessage([IntPtr]$hwnd, [uint32]$WM_GETTEXT, [IntPtr]$cap, $sb)
  return $sb.ToString()
}

function Invoke-Dump([string]$wid, [int]$max, [bool]$probe) {
  $sw = [Diagnostics.Stopwatch]::StartNew()
  $root = Get-ElementByWindowId $wid
  $cr = New-Object System.Windows.Automation.CacheRequest
  foreach ($p in @('NameProperty','ControlTypeProperty','AutomationIdProperty','IsEnabledProperty','IsOffscreenProperty','ClassNameProperty','IsKeyboardFocusableProperty')) {
    $cr.Add([System.Windows.Automation.AutomationElement]::$p)
  }
  # UIA 的“控制视图”是 TreeWalker.ControlViewWalker，不是 Condition；CacheRequest 无此过滤器，
  # 因此按原始子树抓取，再用 offscreen/无名规则去噪（去噪规则写在 docs 里，可关）。
  $cr.TreeScope = $TS::Subtree
  $items = New-Object System.Collections.ArrayList
  $cache = New-Object System.Collections.ArrayList
  $truncated = $false
  $dropped = 0
  if ($cr.PSObject.Methods['Push']) { $cr.Push() } else { $cr.Activate() }
  try {
    $all = $root.FindAll($TS::Descendants, [System.Windows.Automation.Condition]::TrueCondition)
    $n = 0
    foreach ($el in $all) {
      $ct = $el.GetCachedPropertyValue($AE::ControlTypeProperty)
      $nm = [string]$el.GetCachedPropertyValue($AE::NameProperty)
      $aid = [string]$el.GetCachedPropertyValue($AE::AutomationIdProperty)
      $cls = [string]$el.GetCachedPropertyValue($AE::ClassNameProperty)
      $en = [bool]$el.GetCachedPropertyValue($AE::IsEnabledProperty)
      $off = [bool]$el.GetCachedPropertyValue($AE::IsOffscreenProperty)
      $t = ($ct.ProgrammaticName -replace '^ControlType\.', '')
      $noisy = ($off -and -not $nm -and -not $aid) -or ($t -eq 'Image' -and -not $nm)
      if ($noisy) { $dropped++; continue }
      if ($items.Count -ge $max) { $truncated = $true; break }
      $acts = ''
      if ($probe) {
        $a = @()
        if (Test-Pattern $el ([System.Windows.Automation.InvokePattern]::Pattern)) { $a += 'invoke' }
        if (Test-Pattern $el ([System.Windows.Automation.ValuePattern]::Pattern)) { $a += 'value' }
        if (Test-Pattern $el ([System.Windows.Automation.TogglePattern]::Pattern)) { $a += 'toggle' }
        if (Test-Pattern $el ([System.Windows.Automation.SelectionItemPattern]::Pattern)) { $a += 'select' }
        $acts = $a -join ','
      }
      [void]$cache.Add($el)
      [void]$items.Add([pscustomobject]@{
        ref = $items.Count; type = $t; cls = $cls; name = $nm
        aid = $aid; enabled = $en; offscreen = $off; acts = $acts
      })
      $n++
    }
  } finally {
    try { $cr.Pop() } catch { try { $cr.Deactivate() } catch { } }
  }
  $script:Cache = $cache
  $sw.Stop()
  return [pscustomobject]@{ ok = $true; window = $wid; ms = [int]$sw.ElapsedMilliseconds; count = $items.Count; dropped = $dropped; truncated = $truncated; items = $items }
}

function Get-RefEl([int]$ref) {
  if ($ref -lt 0 -or $ref -ge $script:Cache.Count) { throw (New-Object System.InvalidOperationException('STALE_REF')) }
  $el = $script:Cache[$ref]
  try { $null = $el.Current.ControlType } catch { throw (New-Object System.InvalidOperationException('STALE_REF')) }
  return $el
}

function Invoke-Op($req) {
  switch ($req.op) {
    'ping'    { return [pscustomobject]@{ ok = $true; pid = $PID; uia = $true; cache = $script:Cache.Count } }
    'shutdown'{ return [pscustomobject]@{ ok = $true; bye = $true } }
    'windows' {
      $sw = [Diagnostics.Stopwatch]::StartNew()
      $all = $AE::RootElement.FindAll($TS::Children, [System.Windows.Automation.Condition]::TrueCondition)
      $rows = foreach ($el in $all) {
        try {
          $c = $el.Current
          if ($c.ControlType -ne [System.Windows.Automation.ControlType]::Window) { continue }
          if ($c.IsOffscreen) { continue }
          [pscustomobject]@{ id = ('w-' + [int64]$c.NativeWindowHandle); title = $c.Name; pid = $c.ProcessId; cls = $c.ClassName }
        } catch { continue }
      }
      $sw.Stop()
      return [pscustomobject]@{ ok = $true; ms = [int]$sw.ElapsedMilliseconds; windows = @($rows) }
    }
    'dump' {
      if (-not $req.window) { return [pscustomobject]@{ ok = $false; code = 'NO_WINDOW' } }
      return (Invoke-Dump $req.window ([int]($req.max)) ([bool]$req.patterns))
    }
    'locate' {
      # 让提供程序侧过滤（FindFirst + 属性条件），避免把整棵树枚举回本进程。
      $sw = [Diagnostics.Stopwatch]::StartNew()
      $root = Get-ElementByWindowId $req.window
      $conds = @()
      if ($req.name)  { $conds += (New-Object System.Windows.Automation.PropertyCondition($AE::NameProperty, [string]$req.name)) }
      if ($req.class) { $conds += (New-Object System.Windows.Automation.PropertyCondition($AE::ClassNameProperty, [string]$req.class)) }
      if ($conds.Count -eq 0) { return [pscustomobject]@{ ok = $false; code = 'NEED_CONDITION' } }
      $cond = if ($conds.Count -eq 1) { $conds[0] } else { New-Object System.Windows.Automation.AndCondition($conds) }
      $el = $root.FindFirst($TS::Descendants, $cond)
      $sw.Stop()
      if (-not $el) { return [pscustomobject]@{ ok = $false; code = 'NOT_FOUND'; ms = [int]$sw.ElapsedMilliseconds } }
      $script:Cache = New-Object System.Collections.ArrayList
      [void]$script:Cache.Add($el)
      return [pscustomobject]@{ ok = $true; ref = 0; ms = [int]$sw.ElapsedMilliseconds; name = $el.Current.Name; cls = $el.Current.ClassName; at = @((Get-ClientCenter $el ([IntPtr][int64]($req.window -replace '^w-', ''))).x, (Get-ClientCenter $el ([IntPtr][int64]($req.window -replace '^w-', ''))).y) }
    }
'find' {
      $hit = -1
      for ($i = 0; $i -lt $script:Cache.Count; $i++) {
        $el = $script:Cache[$i]
        $ct = $el.GetCachedPropertyValue($AE::ControlTypeProperty)
        $nm = [string]$el.GetCachedPropertyValue($AE::NameProperty)
        $cl = [string]$el.GetCachedPropertyValue($AE::ClassNameProperty)
        $t = ($ct.ProgrammaticName -replace '^ControlType\.', '')
        if ($req.type  -and -not ($t  -like "*$($req.type)*"))  { continue }
        if ($req.class -and -not ($cl -like "*$($req.class)*")) { continue }
        if ($req.name  -and -not ($nm -like "*$($req.name)*"))  { continue }
        $hit = $i; break
      }
      if ($hit -lt 0) { return [pscustomobject]@{ ok = $false; code = 'NOT_FOUND' } }
      return [pscustomobject]@{ ok = $true; ref = $hit; count = $script:Cache.Count }
    }
    'invoke' {
      $el = Get-RefEl $req.ref
      foreach ($pat in @([System.Windows.Automation.InvokePattern]::Pattern, [System.Windows.Automation.TogglePattern]::Pattern, [System.Windows.Automation.SelectionItemPattern]::Pattern)) {
        if (Test-Pattern $el $pat) {
          $p = $el.GetCurrentPattern($pat)
          if ($p -is [System.Windows.Automation.InvokePattern]) { $p.Invoke() }
          elseif ($p -is [System.Windows.Automation.TogglePattern]) { $p.Toggle() }
          else { $p.Select() }
          return [pscustomobject]@{ ok = $true; via = 'uia'; delivered = 'unverified' }
        }
      }
      return [pscustomobject]@{ ok = $false; code = 'NO_PATTERN' }
    }
    'rect' {
      # 给出窗口的物理像素矩形与客户区尺寸：坐标通道要用它把 UIA 的屏幕矩形换算成客户坐标。
      $h = [IntPtr][int64]($req.window -replace '^w-', '')
      if ($h -eq [IntPtr]::Zero) { return [pscustomobject]@{ ok = $false; code = 'NO_WINDOW' } }
      $wr = New-Object 'Hand.Native+RECT2'
      $cr = New-Object 'Hand.Native+RECT2'
      [void][Hand.Native]::GetWindowRect($h, [ref]$wr)
      [void][Hand.Native]::GetClientRect($h, [ref]$cr)
      return [pscustomobject]@{ ok = $true; left = $wr.L; top = $wr.T; right = $wr.R; bottom = $wr.B
        width = ($wr.R - $wr.L); height = ($wr.B - $wr.T); clientW = $cr.R; clientH = $cr.B; dpi = $true }
    }
    'click' {
      # 坐标点击，两种投递方式：
      #   post   —— PostMessage 合成 WM_LBUTTONDOWN/UP，不动物理指针、不抢前台，代价是"不一定被吃"
      #   cursor —— SetCursorPos + mouse_event，真指针，几乎一定生效，代价是抢指针与前台
      # 两种都只报"投递了"，是否生效由调用方验证（返回值永远不是证据）。
      if (-not $req.window) { return [pscustomobject]@{ ok = $false; code = 'NO_WINDOW' } }
      $sw = [Diagnostics.Stopwatch]::StartNew()
      $h = [IntPtr][int64]($req.window -replace '^w-', '')
      $x = if ($null -ne $req.x) { [int]$req.x } else { -1 }
      $y = if ($null -ne $req.y) { [int]$req.y } else { -1 }
      # 也允许按名字点：坐标由本进程从 UIA 算，避免跨进程 DPI 空间不一致。
      if (($x -lt 0 -or $y -lt 0) -and ($req.name -or $req.class)) {
        $root = Get-ElementByWindowId $req.window
        $conds = @()
        if ($req.name)  { $conds += (New-Object System.Windows.Automation.PropertyCondition($AE::NameProperty, [string]$req.name)) }
        if ($req.class) { $conds += (New-Object System.Windows.Automation.PropertyCondition($AE::ClassNameProperty, [string]$req.class)) }
        $cond = if ($conds.Count -eq 1) { $conds[0] } else { New-Object System.Windows.Automation.AndCondition($conds) }
        $el = $root.FindFirst($TS::Descendants, $cond)
        if (-not $el) { $sw.Stop(); return [pscustomobject]@{ ok = $false; code = 'NOT_FOUND'; ms = [int]$sw.ElapsedMilliseconds } }
        $c = Get-ClientCenter $el $h
        $x = $c.x; $y = $c.y
      }
      if ($x -lt 0 -or $y -lt 0) { return [pscustomobject]@{ ok = $false; code = 'NEED_POINT' } }
      $before = New-Object 'Hand.Native+POINT'
      [void][Hand.Native]::GetCursorPos([ref]$before)
      $mode = if ($req.mode) { [string]$req.mode } else { 'post' }
      $hold = if ($null -ne $req.holdMs) { [int]$req.holdMs } else { 30 }
      if ($mode -eq 'cursor') {
        $pt = New-Object 'Hand.Native+POINT'
        $pt.X = $x; $pt.Y = $y
        [void][Hand.Native]::ClientToScreen($h, [ref]$pt)
        [void][Hand.Native]::SetCursorPos($pt.X, $pt.Y)
        Start-Sleep -Milliseconds 8
        [Hand.Native]::mouse_event(0x0002, 0, 0, 0, [IntPtr]::Zero)
        Start-Sleep -Milliseconds $hold
        [Hand.Native]::mouse_event(0x0004, 0, 0, 0, [IntPtr]::Zero)
      } else {
        # 合成消息必须投给"命中点下的那个子窗口"，而不是顶层窗口：
        # 实测第一版按顶层投递，返回值 ok:true、指针不动，但 WinForms 三个控件一条日志都没写 ——
        # 顶层窗只把消息交给自己，子控件收不到。这里逐层下降到最深的子 HWND，并把坐标换算成它的客户坐标。
        $top = $h
        $pt = New-Object 'Hand.Native+POINT'
        $pt.X = $x; $pt.Y = $y
        $cur = $top
        for ($d = 0; $d -lt 8; $d++) {
          $child = [Hand.Native]::ChildWindowFromPointEx($cur, $pt, 0x0003)  # SKIPINVISIBLE|SKIPDISABLED
          if ($child -eq [IntPtr]::Zero -or $child -eq $cur) { break }
          [void][Hand.Native]::MapWindowPoints($cur, $child, [ref]$pt, 1)
          $cur = $child
        }
        $h = $cur
        $lp = [IntPtr](($pt.Y -shl 16) -bor ($pt.X -band 0xFFFF))
        [void][Hand.Native]::PostMessage($h, 0x0200, [IntPtr]0, $lp)
        Start-Sleep -Milliseconds 8
        [void][Hand.Native]::PostMessage($h, 0x0201, [IntPtr]1, $lp)
        Start-Sleep -Milliseconds $hold
        [void][Hand.Native]::PostMessage($h, 0x0202, [IntPtr]0, $lp)
        $x = $pt.X; $y = $pt.Y
      }
      Start-Sleep -Milliseconds 25
      $after = New-Object 'Hand.Native+POINT'
      [void][Hand.Native]::GetCursorPos([ref]$after)
      $sw.Stop()
      return [pscustomobject]@{
        ok = $true; via = $mode; at = @($x, $y); ms = [int]$sw.ElapsedMilliseconds; target = ('w-' + [int64]$h)
        cursorBefore = @($before.X, $before.Y); cursorAfter = @($after.X, $after.Y)
        pointerMoved = [bool]($before.X -ne $after.X -or $before.Y -ne $after.Y); delivered = 'unverified'
      }
    }
    'setvalue' {
      $el = Get-RefEl $req.ref
      if (Test-Pattern $el ([System.Windows.Automation.ValuePattern]::Pattern)) {
        $p = $el.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
        $p.SetValue([string]$req.value)
        return [pscustomobject]@{ ok = $true; via = 'value'; delivered = 'unverified' }
      }
      $h = Get-ElHwnd $el
      if ($h -ne 0) {
        Send-WmText $h ([string]$req.value)
        return [pscustomobject]@{ ok = $true; via = 'wm_text'; delivered = 'unverified' }
      }
      return [pscustomobject]@{ ok = $false; code = 'NO_PATTERN' }
    }
    'get' {
      $el = Get-RefEl $req.ref
      if (Test-Pattern $el ([System.Windows.Automation.ValuePattern]::Pattern)) {
        $p = $el.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
        return [pscustomobject]@{ ok = $true; via = 'value'; value = $p.Current.Value }
      }
      $h = Get-ElHwnd $el
      if ($h -ne 0) { return [pscustomobject]@{ ok = $true; via = 'wm_text'; value = (Receive-WmText $h) } }
      return [pscustomobject]@{ ok = $false; code = 'NO_PATTERN' }
    }
    default { return [pscustomobject]@{ ok = $false; code = 'BAD_OP' } }
  }
}

function ConvertTo-Reply($req) {
  try { return (Invoke-Op $req) }
  catch {
    $code = 'ERROR'
    if ($_.Exception.Message -match 'STALE_REF') { $code = 'STALE_REF' }
    elseif ($_.Exception -is [System.Windows.Automation.ElementNotAvailableException]) { $code = 'STALE_REF' }
    return [pscustomobject]@{ ok = $false; code = $code; message = $_.Exception.Message }
  }
}

# ---------------- 服务端 ----------------
if ($Serve) {
  # 预热：首帧 JSON 解析与序列化要加载 PowerShell 的 Utility 模块（约 1 s），
  # 不预热的话第一个真实请求会被这笔开销污染（实测探测 1.7 s，预热后约 90 ms）。
  $null = '{"op":"ping","window":null,"ref":-1,"max":10,"patterns":false}' | ConvertFrom-Json
  $null = ([pscustomobject]@{ ok = $true; pid = $PID }) | ConvertTo-Json -Compress
  $running = $true
  function New-SrvPipe {
    return (New-Object System.IO.Pipes.NamedPipeServerStream($PipeName, [System.IO.Pipes.PipeDirection]::InOut, 1, [System.IO.Pipes.PipeTransmissionMode]::Byte, [System.IO.Pipes.PipeOptions]::None))
  }
  # 一个实例只服务一个客户端：用完 Disconnect + Dispose，下一个客户端再建新的。
  # 两条反面做法都实测踩过：
  #   · 每轮 New-Object 却不 Dispose —— 漏实例，几轮后抛"所有管道实例都在使用中"，服务端退出；
  #   · 一个实例 Disconnect 后继续 WaitForConnection —— 第二次必抛"Cannot access a closed pipe"，
  #     静默 catch 掉就变成"服务进程活着、所有客户端都拿 ERROR_PIPE_BUSY"的无声挂死，
  #     外观与"没启动"完全一致（本轮排查耗了半天就是这个）。
  $srv = New-SrvPipe
  # 就绪消息放在实例建成之后：反过来写会在"管道名已被另一个服务占住"时
  # 打印一句"已就绪"然后立刻死掉，看起来像启动成功。
  Write-Host "hand 服务已就绪：pipe=$PipeName pid=$PID（Ctrl+C 退出）"
  while ($running) {
    if (-not $srv) {
      try { $srv = New-SrvPipe } catch { Start-Sleep -Milliseconds 300; continue }
    }
    try { $srv.WaitForConnection() }
    catch {
      Write-Host "接受连接失败：$($_.Exception.Message)"
      try { $srv.Dispose() } catch { }
      $srv = $null
      Start-Sleep -Milliseconds 50
      continue
    }
    $reader = New-Object System.IO.StreamReader($srv, [System.Text.Encoding]::UTF8)
    $writer = New-Object System.IO.StreamWriter($srv, (New-Object System.Text.UTF8Encoding($false)))
    $writer.AutoFlush = $true
    try {
      while ($srv.IsConnected) {
        $line = $reader.ReadLine()
        if ($null -eq $line) { break }
        if (-not $line.Trim()) { continue }
        $req = $null
        try { $req = $line | ConvertFrom-Json } catch { $writer.WriteLine('{"ok":false,"code":"BAD_JSON"}'); continue }
        $res = ConvertTo-Reply $req
        $writer.WriteLine(($res | ConvertTo-Json -Depth 5 -Compress))
        if ($res.PSObject.Properties.Name -contains 'bye' -and $res.bye) { $running = $false; break }
      }
    } catch {
      Write-Host "连接断开：$($_.Exception.Message)"
    } finally {
      try { $writer.Dispose() } catch { }
      try { $reader.Dispose() } catch { }
      try { $srv.Disconnect() } catch { }
      try { $srv.Dispose() } catch { }
      $srv = $null
    }
  }
  if ($srv) { try { $srv.Dispose() } catch { } }
  return
}

# ---------------- 一次性客户端 ----------------
$client = New-Object System.IO.Pipes.NamedPipeClientStream('.', $PipeName, [System.IO.Pipes.PipeDirection]::InOut)
try { $client.Connect($ConnectTimeoutMs) } catch {
  Write-Error "连不上 hand 服务（pipe=$PipeName）。先运行：pwsh -NoProfile -File hand.ps1 -Serve"
  exit 2
}
$w = New-Object System.IO.StreamWriter($client, (New-Object System.Text.UTF8Encoding($false)))
$r = New-Object System.IO.StreamReader($client, [System.Text.Encoding]::UTF8)
$w.AutoFlush = $true
$body = [pscustomobject]@{ op = $Op; window = $Window; type = $Type; class = $Class; name = $Name; ref = $Ref; value = $Value; max = $Max; patterns = [bool]$Patterns; x = $X; y = $Y; mode = $ClickMode; holdMs = $HoldMs }
$w.WriteLine(($body | ConvertTo-Json -Compress))
$reply = $r.ReadLine()
$w.Dispose(); $r.Dispose(); $client.Dispose()
$reply



