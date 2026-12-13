# 99-tighten-acl.ps1 —— 由 setup-elevated-task.ps1 在装完后调用（也可用提权通道单跑）。
#
# 为什么需要它：
#   C:\Program Files 根目录给「Authenticated Users」留了一条 inherit-only 的 Modify，
#   凡是已存在的子目录，普通进程都能往里写文件。结果就是：批准目录 jobs\ 名义上要管理员，
#   实际上任何用户态进程都能丢脚本进去，整个「批准」模型等于没有。
#   这里关掉继承，只留 SYSTEM + Administrators。已实测：收紧后普通进程写入返回 Access denied。
$ErrorActionPreference = 'Stop'
$root = 'C:\Program Files\HolyMelody'

$acl = Get-Acl -LiteralPath $root
$acl.SetAccessRuleProtection($true, $false)          # 断开继承，丢弃继承来的 ACE
foreach ($r in @($acl.Access)) { [void]$acl.RemoveAccessRule($r) }
$inh = [System.Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit'
$acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule('NT AUTHORITY\SYSTEM', 'FullControl', $inh, 'None', 'Allow')))
$acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule('BUILTIN\Administrators', 'FullControl', $inh, 'None', 'Allow')))
Set-Acl -LiteralPath $root -AclObject $acl

# 子项：清掉可能残留的显式 ACE，回到纯继承
Get-ChildItem -LiteralPath $root -Recurse -Force | ForEach-Object {
  $c = Get-Acl -LiteralPath $_.FullName
  $c.SetAccessRuleProtection($false, $false)
  Set-Acl -LiteralPath $_.FullName -AclObject $c
}

(Get-Acl -LiteralPath $root).Access | ForEach-Object { '{0} | {1} | inherited={2}' -f $_.IdentityReference, $_.FileSystemRights, $_.IsInherited }
'ACL_OK'