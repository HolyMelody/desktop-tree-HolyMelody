# toggle_target.ps1 —— 靶子：一个"诚实"的开关源（原生 WinForms CheckBox，暴露真 TogglePattern）。
# 用途：给 hand 的 Toggle 通路做阳性对照。控件自己的 Checked 变化会写进 -Log，
# 这是与像素、与"返回值"都无关的地面真值。
#
# 用法：pwsh -NoProfile -File bench\toggle_target.ps1 -Log E:\target-drill\toggle.log
[CmdletBinding()]
param([Parameter(Mandatory = $true)][string]$Log)

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$dir = Split-Path -Parent $Log
if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
Set-Content -LiteralPath $Log -Value '' -Encoding UTF8

$form = New-Object System.Windows.Forms.Form
$form.Text = 'ToggleProbe'
$form.Size = New-Object System.Drawing.Size(360, 300)
$form.StartPosition = 'CenterScreen'

$boxes = @()
for ($i = 1; $i -le 3; $i++) {
  $cb = New-Object System.Windows.Forms.CheckBox
  $cb.Text = "选项$([char](64 + $i))"
  $cb.Location = New-Object System.Drawing.Point(24, (20 + 40 * ($i - 1)))
  $cb.Size = New-Object System.Drawing.Size(200, 28)
  $cb.Tag = $cb.Text
  $cb.add_CheckedChanged({
      param($s, $e)
      $line = '{0}={1} @{2}' -f $s.Tag, $s.Checked, ([DateTime]::Now.ToString('HH:mm:ss.fff'))
      Add-Content -LiteralPath $Log -Value $line -Encoding UTF8
    })
  $form.Controls.Add($cb)
  $boxes += $cb
}

$btn = New-Object System.Windows.Forms.Button
$btn.Text = '自检'
$btn.Location = New-Object System.Drawing.Point(24, 200)
$btn.Size = New-Object System.Drawing.Size(90, 30)
$btn.add_Click({
    $snap = ($boxes | ForEach-Object { '{0}={1}' -f $_.Tag, $_.Checked }) -join '; '
    Add-Content -LiteralPath $Log -Value ("SNAP " + $snap) -Encoding UTF8
  })
$form.Controls.Add($btn)

[void]$form.ShowDialog()