<#
.SYNOPSIS
  Generate NSIS instructions from the same staging tree consumed by File /r.
  The uninstaller never trusts a writable manifest from the install directory.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Payload,
    [Parameter(Mandatory)][string]$IncludeFile
)

$ErrorActionPreference = 'Stop'
$root = Get-Item -LiteralPath $Payload -Force
if (-not $root.PSIsContainer) { throw 'Expected a staging directory.' }
for ($ancestor = $root; $ancestor; $ancestor = $ancestor.Parent) {
    if ($ancestor.Attributes -band [IO.FileAttributes]::ReparsePoint) {
        throw "Staging path uses a reparse point: $($ancestor.Name)"
    }
}

$files = [Collections.Generic.List[string]]::new()
$dirs = [Collections.Generic.List[string]]::new()
$seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
$pending = [Collections.Generic.Queue[IO.DirectoryInfo]]::new()
$pending.Enqueue($root)
while ($pending.Count) {
    $parent = $pending.Dequeue()
    foreach ($item in Get-ChildItem -Force -LiteralPath $parent.FullName | Sort-Object Name) {
        $name = $item.Name
        $relative = [IO.Path]::GetRelativePath($root.FullName, $item.FullName)
        # Only literal, normalized Windows names can enter quoted NSIS strings.
        # Reject NSIS interpolation, globs, aliases of device paths and junctions.
        if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
            $name -match '[\x00-\x1f"<>:|?*$/\\]' -or $name -match '[ .]$' -or
            $name -match '^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(\.|$)' -or
            [IO.Path]::IsPathFullyQualified($relative) -or $relative.StartsWith('..\') -or
            $relative -eq 'uninstall.exe' -or -not $seen.Add($relative)) {
            throw "Unsafe or ambiguous payload entry: $relative"
        }
        if ($item.PSIsContainer) {
            $dirs.Add($relative)
            $pending.Enqueue($item)
        } else {
            $files.Add($relative)
        }
    }
}
if (-not $files.Count) { throw 'Empty payload.' }

$lines = [Collections.Generic.List[string]]::new()
$lines.Add('!macro VelaCheckPayload PREFIX')
# Check directories before descendants. Include the installer-created file.
foreach ($kind in 16, 0) {
    $lines.Add('  StrCpy $6 ' + $kind)
    $entries = if ($kind) { $dirs } else { $files; 'uninstall.exe' }
    foreach ($entry in $entries) {
        $lines.Add('  StrCpy $5 "$INSTDIR\' + $entry + '"')
        $lines.Add('  Call ${PREFIX}CheckPayloadEntry')
    }
}
$lines.Add('!macroend')
$lines.Add('!macro VelaDeletePayload')
foreach ($file in $files) {
    $lines.Add('  IfFileExists "$INSTDIR\' + $file + '" 0 +2')
    $lines.Add('    Delete "$INSTDIR\' + $file + '"')
}
$lines.Add('!macroend')
$lines.Add('!macro VelaRemoveEmptyDirectories')
$dirs.Reverse()
foreach ($dir in $dirs) { $lines.Add('  RMDir "$INSTDIR\' + $dir + '"') }
$lines.Add('!macroend')
[IO.File]::WriteAllLines($IncludeFile, $lines, [Text.Encoding]::UTF8)
