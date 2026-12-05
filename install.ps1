# install.ps1 - install this project into an opencode config as a plugin.
#
#   powershell -NoProfile -ExecutionPolicy Bypass -File install.ps1 [-ConfigDir <dir>] [-AddEntry]
#
# The plugin is one self-contained folder: <config>/plugins/windows-opencode-bash-reaper (index.ts + lib +
# scripts). Loading it needs one line in opencode.jsonc; with -AddEntry this script writes that line as
# the first element of the "plugin" array, without the switch it only prints the line. The project stays
# where it is - the installed folder is a copy, edit here and install again.
#
# Nothing restarts the server here: a running opencode process registers its plugins once, so the new or
# changed plugin is live only after a restart.
param(
    [string]$ConfigDir = (Join-Path $env:USERPROFILE '.config\opencode'),
    [switch]$AddEntry
)

$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot
$target = Join-Path $ConfigDir 'plugins\windows-opencode-bash-reaper'

if (-not (Test-Path -LiteralPath $ConfigDir)) { throw "no opencode config directory at $ConfigDir" }
foreach ($need in @('index.ts', 'lib\core.ts', 'lib\run.ts', 'scripts\reaper.ps1', 'scripts\oc-pipe.cs', 'scripts\conf.json')) {
    if (-not (Test-Path -LiteralPath (Join-Path $here $need))) { throw "this project is missing $need" }
}

$plugins = Join-Path $ConfigDir 'plugins'
if (-not (Test-Path -LiteralPath $plugins)) { New-Item -ItemType Directory -Path $plugins | Out-Null }

# The earlier layout put each part somewhere else in the config (a top-level plugin file plus lib files
# plus a scripts folder). Left behind it would load next to this folder and arm two reapers per call.
$scattered = @(
    (Join-Path $ConfigDir 'plugins\bash-reaper.ts'),
    (Join-Path $ConfigDir 'lib\bash-reaper-core.ts'),
    (Join-Path $ConfigDir 'lib\bash-reaper-run.ts'),
    (Join-Path $ConfigDir 'plugins\scripts\bash-reaper')
)
foreach ($p in $scattered) {
    if (Test-Path -LiteralPath $p) {
        Remove-Item -LiteralPath $p -Recurse -Force
        Write-Output "removed_old $p"
    }
}

New-Item -ItemType Directory -Force -Path $target | Out-Null
foreach ($part in @('index.ts', 'package.json', 'lib', 'scripts')) {
    $from = Join-Path $here $part
    $to = Join-Path $target $part
    if (Test-Path -LiteralPath $to) { Remove-Item -LiteralPath $to -Recurse -Force }
    Copy-Item -LiteralPath $from -Destination $to -Recurse -Force
    Write-Output "installed $to"
}

$cfg = Join-Path $ConfigDir 'opencode.jsonc'
$entry = '"./plugins/windows-opencode-bash-reaper"'
if (-not (Test-Path -LiteralPath $cfg)) {
    Write-Output "no_config_file add the plugin entry by hand, the plugin folder is $target"
    exit 0
}

$raw = [IO.File]::ReadAllText($cfg)
$lines = $raw -split "`r?`n"
$live = @($lines | Where-Object { $_ -notmatch '^\s*//' -and $_ -match 'plugins/windows-opencode-bash-reaper' })
if ($live.Count -gt 0) {
    Write-Output 'config_entry_present'
}
elseif ($AddEntry) {
    $out = New-Object Collections.Generic.List[string]
    $added = $false
    foreach ($l in $lines) {
        $out.Add($l)
        if (-not $added -and $l.Trim() -eq '"plugin": [') {
            $out.Add("    $entry,")
            $added = $true
        }
    }
    if (-not $added) { throw ('no "plugin": [ line in ' + $cfg + ' - add the entry by hand: ' + $entry) }
    # keep the file's own newline style and byte-order mark instead of rewriting them
    $newline = if ($raw.Contains("`r`n")) { "`r`n" } else { "`n" }
    $bytes = [IO.File]::ReadAllBytes($cfg)
    $bom = $bytes.Length -ge 3 -and $bytes[0] -eq 239 -and $bytes[1] -eq 187 -and $bytes[2] -eq 191
    $enc = New-Object Text.UTF8Encoding([bool]$bom)
    [IO.File]::WriteAllText($cfg, (($out -join $newline)), $enc)
    Write-Output "config_entry_added $entry"
}
else {
    Write-Output "config_entry_missing add to the plugin array of $cfg : $entry"
}

Write-Output 'restart_required an opencode server registers its plugins once per process'
