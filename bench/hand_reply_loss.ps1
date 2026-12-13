<# Forward an isolated hand protocol and intentionally lose successful invoke replies. #>
[CmdletBinding()]
param([Parameter(Mandatory)][string]$PipeName,[Parameter(Mandatory)][string]$RealPipeName)
$ErrorActionPreference='Stop'
function Send-Real($request) {
  $client=[IO.Pipes.NamedPipeClientStream]::new('.',$RealPipeName,[IO.Pipes.PipeDirection]::InOut)
  try {
    $client.Connect(2500)
    $writer=[IO.StreamWriter]::new($client,[Text.UTF8Encoding]::new($false));$writer.AutoFlush=$true
    $writer.WriteLine(($request|ConvertTo-Json -Depth 8 -Compress))
    $reader=[IO.StreamReader]::new($client,[Text.Encoding]::UTF8)
    $pending=$reader.ReadLineAsync();if(-not $pending.Wait(5000)){throw 'real hand reply timeout'}
    return $pending.GetAwaiter().GetResult()|ConvertFrom-Json
  } finally {$client.Dispose()}
}
while($true){
  $server=[IO.Pipes.NamedPipeServerStream]::new($PipeName,[IO.Pipes.PipeDirection]::InOut,1,[IO.Pipes.PipeTransmissionMode]::Byte,[IO.Pipes.PipeOptions]::None)
  try{
    $server.WaitForConnection()
    $reader=[IO.StreamReader]::new($server,[Text.Encoding]::UTF8)
    $writer=[IO.StreamWriter]::new($server,[Text.UTF8Encoding]::new($false));$writer.AutoFlush=$true
    $line=$reader.ReadLine()
    if(-not $line){continue}
    $request=$line|ConvertFrom-Json
    $response=Send-Real $request
    if($request.op -eq 'invoke' -and $response.ok){$response=[pscustomobject]@{ok=$false;code='REPLY_LOST'}}
    $writer.WriteLine(($response|ConvertTo-Json -Depth 8 -Compress))
  }catch{}finally{$server.Dispose()}
}
