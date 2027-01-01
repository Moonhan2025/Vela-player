#Requires -Version 7
$ErrorActionPreference='Stop'
Set-Location -LiteralPath $PSScriptRoot
$dir=(Resolve-Path runs/eval).Path
$isolated=Join-Path $dir ('flutter-'+[guid]::NewGuid().ToString('N').Substring(0,6))
New-Item -ItemType Directory -Path $isolated | Out-Null
$env:TEMP=$isolated
$env:TMP=$isolated
$env:LOCALAPPDATA=$isolated
$env:APPDATA=$isolated
$env:USERPROFILE=$isolated
$env:HOME=$isolated
$env:FLUTTER_SUPPRESS_ANALYTICS='true'
$env:CI='true'
$env:VELA_DANMU_API_ENDPOINT=''
$env:VELA_DANMU_API_LAUNCHER=''
$env:VELA_AJI_ROOT=''
$env:VELA_NODE_BIN=(Get-Command node).Source
$dest='runs/q/apps/vela_desktop/test/devtools_sidecar_test.dart'
Copy-Item -LiteralPath ./sidecar_probe.dart -Destination $dest
Set-Location runs/q/apps/vela_desktop
flutter test --no-pub --concurrency=1 --reporter=expanded test/devtools_sidecar_test.dart test/m4_w2b_sidecar_dualstack_test.dart *> "$isolated/sidecar.log"
$code=$LASTEXITCODE
Write-Output "$code $isolated/sidecar.log"
Get-Content "$isolated/sidecar.log" -Tail 5
if ($code) {exit $code}
$dirs=@(Get-ChildItem -LiteralPath $isolated -Directory -Filter 'vela-qa-node-*')
if ($dirs.Count -ne 1) {throw 'unexpected test root'}
$test=$dirs[0]
if ($test.Parent.FullName -ne $isolated -or $test.LinkType) {throw 'not owned'}
$childLog=Join-Path $test.FullName 'node.log'
if (!(Select-String -LiteralPath $childLog -SimpleMatch 'sidecar exited code=0' -Quiet)) {throw 'no exit record'}
$files=@(Get-ChildItem -LiteralPath $test.FullName -Force)
if ($files.Count -ne 3) {throw 'unexpected artifacts'}
foreach($file in $files) {
  if ($file.LinkType -or $file.Name -notin 'server.js','node.log','launcher') {throw 'unknown file'}
  $stream=[IO.File]::Open($file.FullName,'Open','Read','None')
  $stream.Dispose()
}
Copy-Item -LiteralPath $childLog -Destination (Join-Path $isolated 'exit.log')
foreach($file in $files) {Remove-Item -LiteralPath $file.FullName}
Remove-Item -LiteralPath $test.FullName
if (Test-Path -LiteralPath $test.FullName) {throw 'cleanup failed'}
Set-Content -LiteralPath (Join-Path $isolated 'cleanup.txt') -Value 'PASS'
Write-Output 'Exit 0, exclusive file access and cleanup PASS'
