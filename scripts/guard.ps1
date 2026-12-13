# guard.ps1 — 动手前的风险闸门。把"要做什么"传进来，它给 ALLOW / WARN / BLOCK 和该走的流程。
# 目的：删除、支付、发送、覆盖这类动作，先留下快照再动手，且必须由用户点头。
#
#   pwsh -NoProfile -File guard.ps1 -Text "删除 D:\Wu\old 目录"
#   pwsh -NoProfile -File guard.ps1 -Text "把结果发到飞书群" -Json
#   pwsh -NoProfile -File guard.ps1 -Text "覆盖 config.json" -BackupPath D:\Wu\config.json
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Text,
    [string]$BackupPath,
    [switch]$Json
)

$ErrorActionPreference = 'Stop'

$block = @(
    '删除', '删掉', '清空', '格式化', '卸载', '移除', '回收站清空', 'rm ', 'del ', 'rmdir', 'format ',
    '支付', '付款', '转账', '汇款', '退款', '下单', '购买', '充值',
    '发送', '群发', '发布', '提交订单', '提交表单', '上传到', '邮件给', '发消息',
    '覆盖', '替换文件', '重置', '恢复出厂', '注销账号', '退出登录', '解绑', '授权给'
)
$warn = @(
    '关闭', '结束进程', '停止服务', '重启', '关机', '修改注册表', '改环境变量',
    '移动', '重命名', '改名', '粘贴', '保存', '安装', '启动服务', '设置开机自启'
)

$low = $Text.ToLower()
$hitB = @($block | Where-Object { $low.Contains($_.ToLower()) })
$hitW = @($warn | Where-Object { $low.Contains($_.ToLower()) })

$verdict = if ($hitB.Count) { 'BLOCK' } elseif ($hitW.Count) { 'WARN' } else { 'ALLOW' }
$hits = if ($hitB.Count) { $hitB } else { $hitW }

$steps = @()
switch ($verdict) {
    'BLOCK' {
        $steps += '1. 先不动手：把「要删/要发/要付什么」原样写给用户，等明确同意'
        $steps += '2. 涉及文件的，先复制一份到 <同目录>\<原名>.bak_yyyyMMdd_HHmmss，并把备份路径报给用户'
        $steps += '3. 动作只做一次，做完回读校验（文件在不在 / 列表少没少 / 页面有没有成功提示）'
        $steps += '4. 失败不重试第二次写操作，先看现状再决定'
    }
    'WARN' {
        $steps += '1. 可以继续，但要在结果里说明改了什么、怎么回退'
        $steps += '2. 涉及文件改动的，先备份到 .bak_yyyyMMdd_HHmmss'
        $steps += '3. 动作后回读一次确认'
    }
    default { $steps += '无风险词命中，正常执行；仍然做完回读校验。' }
}

$backup = $null
if ($BackupPath) {
    if (-not (Test-Path -LiteralPath $BackupPath)) { $backup = "备份跳过：$BackupPath 不存在" }
    else {
        $stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
        $dest = "$BackupPath.bak_$stamp"
        Copy-Item -LiteralPath $BackupPath -Destination $dest -Force
        $backup = "已备份：$dest"
    }
}

$res = [pscustomobject]@{
    verdict = $verdict
    matched = $hits
    text = $Text
    backup = $backup
    steps = $steps
}

if ($Json) { $res | ConvertTo-Json -Depth 4 -Compress; exit 0 }

Write-Output ("# " + $verdict + "  " + $Text)
if ($hits.Count) { Write-Output ("命中风险词：" + ($hits -join '、')) } else { Write-Output '未命中风险词' }
if ($backup) { Write-Output $backup }
foreach ($s in $steps) { Write-Output ('  ' + $s) }
if ($verdict -ne 'ALLOW') { exit 1 }