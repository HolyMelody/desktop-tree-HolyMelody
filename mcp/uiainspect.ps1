[CmdletBinding()]
param([Parameter(Mandatory)][string]$Window,[ValidateRange(1,300)][int]$Max=120)
$ErrorActionPreference='Stop'
[Console]::OutputEncoding=[Text.UTF8Encoding]::new($false)
if($Window -notmatch '^w-[0-9]+$'){throw 'invalid HWND identifier'}
if(-not('McpSnapshot.Native' -as [type])){
  Add-Type -Namespace McpSnapshot -Name Native -MemberDefinition '[System.Runtime.InteropServices.DllImport("user32.dll")] public static extern bool IsWindow(System.IntPtr h); [System.Runtime.InteropServices.DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(System.IntPtr h, out uint pid);'
}
$hwnd=[IntPtr][int64]($Window -replace '^w-','')
if(-not [McpSnapshot.Native]::IsWindow($hwnd)){throw 'window handle is no longer valid'}
Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
$AE=[System.Windows.Automation.AutomationElement]
$root=$AE::FromHandle($hwnd)
$all=$root.FindAll([System.Windows.Automation.TreeScope]::Descendants,[System.Windows.Automation.Condition]::TrueCondition)
$nodes=[Collections.Generic.List[object]]::new()
$truncated=$all.Count -gt $Max
for($i=0;$i -lt [Math]::Min($Max,$all.Count);$i++){
  $el=$all.Item($i)
  try{
    $type=$el.Current.ControlType.ProgrammaticName -replace '^ControlType\.',''
    $nodes.Add([pscustomobject]@{name=[string]$el.Current.Name;type=$type;automationId=[string]$el.Current.AutomationId;className=[string]$el.Current.ClassName;enabled=[bool]$el.Current.IsEnabled;offscreen=[bool]$el.Current.IsOffscreen})
  }catch{$nodes.Add([pscustomobject]@{readError=$_.Exception.Message})}
}
$pidValue=[uint32]0
[void][McpSnapshot.Native]::GetWindowThreadProcessId($hwnd,[ref]$pidValue)
$process=Get-Process -Id $pidValue -ErrorAction SilentlyContinue
[pscustomobject]@{window=$Window;pid=$pidValue;process=$process.ProcessName;count=$nodes.Count;totalCount=$all.Count;truncated=$truncated;nodes=@($nodes)}|ConvertTo-Json -Depth 8 -Compress
