#Requires -Version 7
# Private, disposable QA build. Run in a new pwsh process from this directory.
param([Parameter(Mandatory)][string]$RuntimeRoot)
Set-Location -LiteralPath $PSScriptRoot
$ErrorActionPreference='Stop'
if ((Test-Path runs/q) -or (Test-Path runs/eval/build.json)) { throw 'QA build already exists. Use a fresh isolated checkout.' }
$runtime=(Resolve-Path -LiteralPath $RuntimeRoot).Path
if (!(Test-Path -LiteralPath (Join-Path $runtime 'libmpv-2.dll') -PathType Leaf)) { throw 'Missing QA runtime DLL' }
$log=(New-Item -ItemType Directory -Path runs/eval -Force).FullName
if (Get-Process -Name vela_desktop -ErrorAction SilentlyContinue) {throw 'player busy'}
node -e '
const fs=require("node:fs"),path=require("node:path");
const files=require("node:child_process").execFileSync("git",["-C","../..","ls-files","-z","apps/vela_desktop","packages/vela_core"]).toString().split("\0").filter(Boolean);
if(files.length<100)throw Error("missing");
for(const f of files){const dest=path.join("runs/q",f);fs.mkdirSync(path.dirname(dest),{recursive:true});fs.copyFileSync(path.join("../..",f),dest,fs.constants.COPYFILE_EXCL)}
console.log(files.length)
'
if ($LASTEXITCODE) {throw 'copy'}
Set-Location runs/q/apps/vela_desktop
$env:FLUTTER_SUPPRESS_ANALYTICS='true'
$env:CI='true'
flutter pub get --offline --enforce-lockfile *> "$log/pub.log"
if ($LASTEXITCODE) {
  $pub=Get-Content "$log/pub.log" -Raw
  if (!$pub.Contains('Got dependencies!') -or !$pub.Contains('Building with plugins requires symlink support.')) {throw 'See pub.log'}
  Write-Warning 'Using project junction fallback after pub symlink error.'
}
if (!(Test-Path .flutter-plugins-dependencies)) {Get-Content "$log/pub.log" -Tail 12;exit 1}
pwsh -NoProfile -File scripts/link_plugins.ps1 *> "$log/link.log"
if ($LASTEXITCODE) {Get-Content "$log/link.log" -Tail 8;exit 1}
flutter build windows --release --no-pub --dart-define=VELA_TEST_BRIDGE=true *> "$log/build.log"
if ($LASTEXITCODE) {Get-Content "$log/build.log" -Tail 10;exit 1}
pwsh -NoProfile -File scripts/inject_runtime.ps1 -Config Release -RuntimeRoot $runtime -SkipRuntimeConfig *> "$log/inject.log"
Get-Content "$log/inject.log" -Tail 4
if ($LASTEXITCODE) {throw 'See inject.log'}
$release='build/windows/x64/runner/Release'
$env:QA_PRODUCT_VERSION=(Get-Item "$release/vela_desktop.exe").VersionInfo.ProductVersion
Set-Content -LiteralPath "$release/vela_runtime.json" -Value '{"mpvLogLevel":"info"}' -Encoding utf8NoBOM
Set-Location -LiteralPath $PSScriptRoot
node --input-type=module -e '
import {environment,save} from "./evidence.mjs";
const env=environment();
if(!env.target || !env.head || !process.env.QA_PRODUCT_VERSION) throw Error("incomplete_build");
save("runs/eval/build.json",{...env,version:process.env.QA_PRODUCT_VERSION,define:"VELA_TEST_BRIDGE=true"});
'
if ($LASTEXITCODE) {throw 'Missing build receipt'}
Write-Output 'QA build ready. Confirm Bridge at runtime with dev.mjs accept.'
