# 01-self-test.ps1 -- proves the channel is admin without any UAC prompt.
# NOTE: [WindowsPrincipal]$id cast returns $null under Windows PowerShell 5.1.
#       Always construct it with New-Object.
$id = [Security.Principal.WindowsIdentity]::GetCurrent()
$isAdmin = (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
[pscustomobject]@{
  isAdmin     = $isAdmin
  user        = $id.Name
  elevated_at = (Get-Date).ToString('s')
} | ConvertTo-Json -Compress