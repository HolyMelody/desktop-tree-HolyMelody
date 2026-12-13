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
  [ValidateSet('ping','windows','dump','find','locate','invoke','setvalue','get','shutdown')]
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
  [int]$ConnectTimeoutMs = 2000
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
'@
}
$WM_SETTEXT = 0x000C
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
      return [pscustomobject]@{ ok = $true; ref = 0; ms = [int]$sw.ElapsedMilliseconds; name = $el.Current.Name; cls = $el.Current.ClassName }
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
$body = [pscustomobject]@{ op = $Op; window = $Window; type = $Type; class = $Class; name = $Name; ref = $Ref; value = $Value; max = $Max; patterns = [bool]$Patterns }
$w.WriteLine(($body | ConvertTo-Json -Compress))
$reply = $r.ReadLine()
$w.Dispose(); $r.Dispose(); $client.Dispose()
$reply



