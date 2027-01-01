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
$env:QA_QUALITY_ROOT=(Resolve-Path runs/quality/suite).Path
$dest='runs/q/apps/vela_desktop/test/devtools_quality_test.dart'
Copy-Item -LiteralPath ./quality_check.dart -Destination $dest
Set-Location runs/q/apps/vela_desktop
flutter test --no-pub --concurrency=1 --reporter=expanded test/devtools_quality_test.dart *> "$isolated/quality.log"
$code=$LASTEXITCODE
Write-Output "$code $isolated/quality.log"
Get-Content "$isolated/quality.log" -Tail 12
exit $code
