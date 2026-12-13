<# Verify failure-code routing and recommendation counters without invoking a model. #>
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Base)
$ErrorActionPreference='Stop'
$root=Split-Path -Parent (Split-Path -Parent $PSCommandPath)
$Base=[IO.Path]::GetFullPath($Base)
New-Item -ItemType Directory -Path $Base -Force|Out-Null
$metrics=Join-Path $Base 'decision-usage.jsonl'
$env:DT_DECISION_METRICS_PATH=$metrics
$fixtures=@(
  @{name='locate-not-found';code='LOCATE_NOT_FOUND';expected='model_review'},
  @{name='budget';code='BUDGET_EXCEEDED';expected='operator_budget'},
  @{name='hand-unavailable';code='HAND_UNAVAILABLE';expected='local_reconnect'},
  @{name='no-pattern';code='NO_PATTERN';expected='model_review'}
)
try{
  foreach($fixture in $fixtures){
    $inputPath=Join-Path $Base ($fixture.name+'.json');$outputPath=Join-Path $Base ($fixture.name+'-decision.json')
    $report=@{task=$fixture.name;steps=1;passed=0;skippedSteps=0;p_hat=0.0;failures=@(@{id='s1';failure=@{code=$fixture.code}})}
    $report|ConvertTo-Json -Depth 8|Set-Content -LiteralPath $inputPath -Encoding UTF8
    $null=& (Join-Path $root 'scripts/decision_route.ps1') -Report $inputPath -Out $outputPath
    $actual=Get-Content -LiteralPath $outputPath -Raw -Encoding UTF8|ConvertFrom-Json
    if($actual.failures[0].route -ne $fixture.expected){throw "route mismatch for $($fixture.name)"}
  }
  $unknownPath=Join-Path $Base 'unknown.json';$unknownOutput=Join-Path $Base 'unknown-decision.json'
  @{task='unknown';steps=1;passed=0;skippedSteps=0;p_hat=0.0;failures=@(@{id='s1';failure=@{code='UNCLASSIFIED'}})}|ConvertTo-Json -Depth 8|Set-Content -LiteralPath $unknownPath -Encoding UTF8
  $unknownRejected=$false
  try{$null=& (Join-Path $root 'scripts/decision_route.ps1') -Report $unknownPath -Out $unknownOutput}catch{$unknownRejected=$_.Exception.Message -match 'unclassified failure code'}
  if(-not $unknownRejected -or (Test-Path -LiteralPath $unknownOutput)){throw 'unknown failure code was silently classified'}
  $events=@(Get-Content -LiteralPath $metrics -Encoding UTF8|ForEach-Object {$_|ConvertFrom-Json})
  if($events.Count -ne 4 -or @($events|Where-Object modelEscalationRecommended).Count -ne 2){throw 'decision recommendation counter mismatch'}
  $summary=[ordered]@{fixtures=4;unknownCodeRejected=$true;routes='LOCATE_NOT_FOUND and NO_PATTERN→model_review, BUDGET_EXCEEDED→operator_budget, HAND_UNAVAILABLE→local_reconnect, unknown→rejected';modelEscalationRecommendations=2;modelWasCalled=$false;metrics=$metrics}
  $summaryPath=Join-Path $Base 'decision-smoke.json'
  $summary|ConvertTo-Json -Depth 5|Set-Content -LiteralPath $summaryPath -Encoding UTF8
  $readback=Get-Content -LiteralPath $summaryPath -Raw -Encoding UTF8|ConvertFrom-Json
  if($readback.fixtures -ne 4 -or -not $readback.unknownCodeRejected -or $readback.modelEscalationRecommendations -ne 2 -or $readback.modelWasCalled -ne $false){throw 'decision summary readback failed'}
  Write-Output "DECISION_SMOKE_PASS report=$summaryPath"
}finally{
  Remove-Item Env:DT_DECISION_METRICS_PATH -ErrorAction SilentlyContinue
}
