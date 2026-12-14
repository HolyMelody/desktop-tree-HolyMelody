# Dot-source shared process/JSON plumbing. This file never starts a process on import.
function Invoke-DesktopTreeProcess {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [string[]]$ArgumentList = @(),
        [ValidateRange(1,600000)][int]$TimeoutMs = 10000
    )
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $process = $null
    $result = [pscustomobject]@{ok=$false;stdout='';stderr='';exit_code=$null;error=$null;elapsed_ms=0}
    try {
        $command = Get-Command $FilePath -ErrorAction Stop | Select-Object -First 1
        $resolved = $command.Source
        if (-not $resolved) { throw "No executable path resolved for '$FilePath'." }
        if ([IO.Path]::GetExtension($resolved) -in @('.cmd','.bat')) {
            $scriptShim = [IO.Path]::ChangeExtension($resolved, '.ps1')
            if (Test-Path -LiteralPath $scriptShim -PathType Leaf) { $resolved = $scriptShim }
            else {
                $result.error = [pscustomobject]@{code='UNSUPPORTED_EXECUTABLE';message='Use an executable or PowerShell shim; batch shims require shell-specific quoting.'}
                return $result
            }
        }
        $start = [Diagnostics.ProcessStartInfo]::new()
        if ($resolved -like '*.ps1') {
            $start.FileName = (Get-Command pwsh -ErrorAction Stop | Select-Object -First 1).Source
            foreach ($argument in @('-NoProfile','-File',$resolved)) { [void]$start.ArgumentList.Add($argument) }
        } else { $start.FileName = $resolved }
        foreach ($argument in $ArgumentList) { [void]$start.ArgumentList.Add([string]$argument) }
        $start.UseShellExecute = $false
        $start.CreateNoWindow = $true
        $start.RedirectStandardOutput = $true
        $start.RedirectStandardError = $true
        $start.StandardOutputEncoding = [Text.UTF8Encoding]::new($false)
        $start.StandardErrorEncoding = [Text.UTF8Encoding]::new($false)
        $process = [Diagnostics.Process]::new()
        $process.StartInfo = $start
        if (-not $process.Start()) { throw "Unable to start '$FilePath'." }
        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()
        $remaining = [Math]::Max(0, $TimeoutMs - [int]$watch.ElapsedMilliseconds)
        if (-not $process.WaitForExit($remaining)) {
            $result.error = [pscustomobject]@{code='TIMEOUT';message="Process exceeded outer limit $TimeoutMs ms."}
        } else {
            $result.exit_code = $process.ExitCode
            # Exit alone does not guarantee EOF: descendants can inherit output pipes.
            $remaining = [Math]::Max(0, $TimeoutMs - [int]$watch.ElapsedMilliseconds)
            if (-not [Threading.Tasks.Task]::WaitAll([Threading.Tasks.Task[]]@($stdoutTask,$stderrTask), $remaining)) {
                $result.error = [pscustomobject]@{code='TIMEOUT';message="Output pipes did not close before outer limit $TimeoutMs ms."}
            } else {
                $result.stdout = $stdoutTask.GetAwaiter().GetResult()
                $result.stderr = $stderrTask.GetAwaiter().GetResult()
                $result.ok = ($result.exit_code -eq 0)
                if (-not $result.ok) { $result.error = [pscustomobject]@{code='PROCESS_EXIT_FAILED';message="Process exited with code $($result.exit_code)."} }
            }
        }
    } catch {
        $result.error = [pscustomobject]@{code='PROCESS_START_FAILED';message=$_.Exception.Message}
    } finally {
        if ($process) {
            try { if (-not $process.HasExited) { $process.Kill($true) } } catch { try { $process.Kill() } catch {} }
            $process.Dispose()
        }
        $result.elapsed_ms = [int]$watch.ElapsedMilliseconds
    }
    return $result
}

function ConvertFrom-DesktopTreeJson {
    [CmdletBinding()]
    param([AllowEmptyString()][string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return $null }
    try { return $Text.Trim() | ConvertFrom-Json -ErrorAction Stop } catch {}
    foreach ($line in ($Text -split "`r?`n")) {
        $candidate = $line.Trim()
        if (-not ($candidate.StartsWith('{') -or $candidate.StartsWith('['))) { continue }
        try { return $candidate | ConvertFrom-Json -ErrorAction Stop } catch {}
    }
    return $null
}
