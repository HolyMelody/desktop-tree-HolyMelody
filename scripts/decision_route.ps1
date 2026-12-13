<# Classify a completed drive report for deterministic recovery, model review, or operator action. #>
[CmdletBinding()]
param(
  [Parameter(Mandatory)][string]$Report,
  [string]$Out,
  [switch]$NoMetrics
)
$ErrorActionPreference='Stop'
$Report=[IO.Path]::GetFullPath($Report)
if(-not(Test-Path -LiteralPath $Report -PathType Leaf)){throw "report not found: $Report"}
$state=Get-Content -LiteralPath $Report -Raw -Encoding UTF8|ConvertFrom-Json
if(@($state.steps).Count -lt 1 -or $null -eq $state.passed -or $null -eq $state.p_hat -or $null -eq $state.failures){throw 'report is missing required task evidence'}
if([int]$state.passed -lt 0 -or [int]$state.passed -gt [int]$state.steps){throw 'report passed count is outside its denominator'}
if([math]::Abs([double]$state.p_hat-([double]$state.passed/[double]$state.steps)) -gt 0.0001){throw 'report p_hat disagrees with passed/steps'}
$items=[Collections.Generic.List[object]]::new()
foreach($failure in @($state.failures)){
  $code=[string]$failure.failure.code
  $route=switch -Regex ($code){
    '^HAND_UNAVAILABLE$' {'local_reconnect';break}
    '^BUDGET_EXCEEDED$' {'operator_budget';break}
    '^LOCATE_NOT_FOUND$' {'model_review';break}
    '^LOCATE_' {'local_reobserve';break}
    '^NO_PATTERN$' {'model_review';break}
    '^VERIFY_FAIL$' {'model_review';break}
    '^EXIT_' {'local_process_recovery';break}
    '^ACTION_ERROR$' {'model_review';break}
    default {throw "unclassified failure code: $code"}
  }
  $items.Add([pscustomobject]@{stepId=$failure.id;code=$code;route=$route;modelRecommended=($route -eq 'model_review')})
}
$modelCount=@($items|Where-Object modelRecommended).Count
$result=[ordered]@{schemaVersion=1;task=$state.task;complete=($state.steps -gt 0 -and $state.passed -eq $state.steps -and $state.skippedSteps -eq 0);steps=$state.steps;passed=$state.passed;p_hat=$state.p_hat;modelEscalationRecommended=($modelCount -gt 0);modelEscalationRecommendationCount=$modelCount;failures=@($items)}
if(-not $NoMetrics){
  $path=if($env:DT_DECISION_METRICS_PATH){$env:DT_DECISION_METRICS_PATH}else{Join-Path $env:LOCALAPPDATA 'desktop-tree-HolyMelody/decision_usage.jsonl'}
  $parent=Split-Path -Parent $path
  if(-not(Test-Path -LiteralPath $parent -PathType Container)){New-Item -ItemType Directory -Path $parent -Force|Out-Null}
  $event=[ordered]@{at=[DateTimeOffset]::Now.ToString('o');schemaVersion=1;taskComplete=$result.complete;failureCount=$items.Count;modelEscalationRecommended=$result.modelEscalationRecommended;recommendationCount=$modelCount;routes=@($items|ForEach-Object route)}
  $bytes=[Text.UTF8Encoding]::new($false).GetBytes((($event|ConvertTo-Json -Compress)+[Environment]::NewLine))
  $stream=[IO.FileStream]::new($path,[IO.FileMode]::Append,[IO.FileAccess]::Write,[IO.FileShare]::ReadWrite)
  try{$stream.Write($bytes,0,$bytes.Length);$stream.Flush($true)}finally{$stream.Dispose()}
}
$json=$result|ConvertTo-Json -Depth 8
if($Out){[IO.File]::WriteAllText([IO.Path]::GetFullPath($Out),$json,[Text.UTF8Encoding]::new($true))}
$json
