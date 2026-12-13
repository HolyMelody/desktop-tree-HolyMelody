<#
  window_state.ps1 — 把窗口最小化/还原，用作"人接管"的可复现替身。
  用法：pwsh -NoProfile -File bench\window_state.ps1 -WindowId w-123456 -State minimize|restore
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)][string]$WindowId,
  [ValidateSet('minimize', 'restore', 'maximize')][string]$State = 'minimize'
)
$sig = '[DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int c);'
if (-not ('WinState.Native' -as [type])) { $null = Add-Type -Namespace WinState -Name Native -MemberDefinition $sig }
$h = [IntPtr][int64]($WindowId -replace '^w-', '')
$code = switch ($State) { 'minimize' { 6 } 'restore' { 9 } 'maximize' { 3 } }
$ok = [WinState.Native]::ShowWindow($h, $code)
[pscustomobject]@{ window = $WindowId; state = $State; ok = $ok; at = [DateTime]::Now.ToString('HH:mm:ss.fff') } | ConvertTo-Json -Compress