<# Create a hidden WinForms edit target with a live message loop for isolated tool benchmarks. #>
[CmdletBinding()]
param(
  [Parameter(Mandatory)][string]$ReadyPath
)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
$form = [System.Windows.Forms.Form]::new()
$form.Text = 'HolyMelody hidden tool benchmark target'
$form.ShowInTaskbar = $false
$edit = [System.Windows.Forms.TextBox]::new()
$edit.Name = 'BenchmarkEdit'
$edit.Multiline = $true
$form.Controls.Add($edit)
$null = $form.Handle
$null = $edit.Handle
if ($form.Visible) { throw 'Benchmark target must remain hidden' }
$ready = [ordered]@{hwnd=$form.Handle.ToInt64();editHwnd=$edit.Handle.ToInt64();pid=$PID;visible=$form.Visible;className=$edit.GetType().FullName}
[IO.File]::WriteAllText([IO.Path]::GetFullPath($ReadyPath),($ready|ConvertTo-Json -Compress),[Text.UTF8Encoding]::new($false))
$context = [System.Windows.Forms.ApplicationContext]::new($form)
[System.Windows.Forms.Application]::Run($context)
