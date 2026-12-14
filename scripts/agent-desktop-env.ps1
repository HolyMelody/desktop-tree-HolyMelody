# Shared state root for observations and subsequent actions. Explicit overrides win.
if ([string]::IsNullOrWhiteSpace($env:AGENT_DESKTOP_HOME)) {
    $desktopTreeLocal = [Environment]::GetFolderPath('LocalApplicationData')
    if (-not $desktopTreeLocal) { throw 'LocalApplicationData is unavailable; set AGENT_DESKTOP_HOME explicitly.' }
    $env:AGENT_DESKTOP_HOME = Join-Path $desktopTreeLocal 'desktop-tree\agent-desktop'
}
