# Passthrough CLI: use the same state root as dump/route/see, including snapshot refs.
. (Join-Path $PSScriptRoot 'agent-desktop-env.ps1')
& agent-desktop @args
exit $LASTEXITCODE
