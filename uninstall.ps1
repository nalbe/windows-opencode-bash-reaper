# uninstall.ps1 - take the installed plugin out of an opencode config.
#
#   powershell -NoProfile -ExecutionPolicy Bypass -File uninstall.ps1 [-ConfigDir <dir>] [-RemoveEntry]
#
# Only the installed folder is touched. With -RemoveEntry the plugin line is also dropped from
# opencode.jsonc, comments and the rest of the file left as they were. A running watcher process is not
# killed here: it leaves by itself when the server closes its stdin, which a restart does.
param(
    [string]$ConfigDir = (Join-Path $env:USERPROFILE '.config\opencode'),
    [switch]$RemoveEntry
)

$ErrorActionPreference = 'Stop'
$target = Join-Path $ConfigDir 'plugins\windows-opencode-bash-reaper'

if (Test-Path -LiteralPath $target) {
    Remove-Item -LiteralPath $target -Recurse -Force
    Write-Output "removed $target"
}
else {
    Write-Output "not_installed $target"
}

$cfg = Join-Path $ConfigDir 'opencode.jsonc'
if (-not (Test-Path -LiteralPath $cfg)) { exit 0 }

$raw = [IO.File]::ReadAllText($cfg)
$lines = $raw -split "`r?`n"
$live = @($lines | Where-Object { $_ -notmatch '^\s*//' -and $_ -match 'plugins/windows-opencode-bash-reaper' })
if ($live.Count -eq 0) {
    Write-Output 'config_entry_absent'
    exit 0
}
if (-not $RemoveEntry) {
    Write-Output 'config_entry_present drop the line yourself or rerun with -RemoveEntry'
    exit 0
}

$out = New-Object Collections.Generic.List[string]
foreach ($l in $lines) {
    if ($l -notmatch '^\s*//' -and $l -match 'plugins/windows-opencode-bash-reaper') { continue }
    $out.Add($l)
}
$newline = if ($raw.Contains("`r`n")) { "`r`n" } else { "`n" }
$bytes = [IO.File]::ReadAllBytes($cfg)
$bom = $bytes.Length -ge 3 -and $bytes[0] -eq 239 -and $bytes[1] -eq 187 -and $bytes[2] -eq 191
$enc = New-Object Text.UTF8Encoding([bool]$bom)
[IO.File]::WriteAllText($cfg, ($out -join $newline), $enc)
Write-Output 'config_entry_removed'
