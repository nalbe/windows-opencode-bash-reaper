# test-loop.ps1 - end-to-end check of the reaper loop, without restarting the opencode server.
#
# It builds the shape that used to hang a call, with a throwaway fake server instead of the real one:
#
#   fake server ($dummy)  - sleeps, then starts the call's shell and blocks in ReadToEnd on its output
#   the call's shell       - starts a launcher that exits at once, then exits itself
#   the survivor           - cmd/ping that inherited the shell's stdout/stderr pipes and lives 40 s
#
# The reaper is fed one ARM line for that call. The answer line the fake server prints carries how long
# its ReadToEnd took, which is the whole point: with the reaper running that number is ~1000 (peerGraceMs
# + one poll + the kill), with -NoWatcher no reaper is started at all and the same number is ~40000, the
# survivor's lifetime - the hang everyone else lives with. The reaper's log must show the claim, the shell
# disappearing and the cut of the survivors.
#
#   powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File test-loop.ps1
#   powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File test-loop.ps1 -NoWatcher
#
# Exit code 0 when the expected shape was measured (PASS with the watcher, a real hang with -NoWatcher),
# 1 otherwise. It writes its scratch files and reads reaper.log from the same
# %TEMP%\opencode\bash-reaper directory the reaper itself uses.
param(
    [switch]$NoWatcher
)

$ErrorActionPreference = 'Continue'
$dir = Join-Path $env:TEMP 'opencode\bash-reaper'
$here = $PSScriptRoot
$logPath = Join-Path $dir 'reaper.log'
New-Item -ItemType Directory -Force -Path $dir | Out-Null

$dll = Get-ChildItem -Path $dir -Filter 'oc-pipe-*.dll' -ErrorAction SilentlyContinue | Sort-Object -Property LastWriteTime -Descending | Select-Object -First 1

$inner = Join-Path $dir 'test-loop-inner.ps1'
Set-Content -LiteralPath $inner -Encoding UTF8 -Value @'
$si = New-Object Diagnostics.ProcessStartInfo
$si.FileName = 'cmd.exe'
$si.Arguments = '/c start /b cmd /c ping -n 40 127.0.0.1 >nul'
$si.UseShellExecute = $false
$g = [Diagnostics.Process]::Start($si)
Write-Output "launcher=$($g.Id)"
'@

$dummyFile = Join-Path $dir 'test-loop-dummy.ps1'
Set-Content -LiteralPath $dummyFile -Encoding UTF8 -Value @'
param([string]$Inner)
Start-Sleep -Seconds 3
$si = New-Object Diagnostics.ProcessStartInfo
$si.FileName = 'powershell.exe'
$si.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $Inner + '"'
$si.UseShellExecute = $false
$si.RedirectStandardOutput = $true
$si.RedirectStandardError = $true
$si.CreateNoWindow = $true
$k = [Diagnostics.Process]::Start($si)
$sw = [Diagnostics.Stopwatch]::StartNew()
$txt = $k.StandardOutput.ReadToEnd()
Write-Output ("read_ms=" + $sw.ElapsedMilliseconds + " text=" + ($txt -replace '\s+', ' ').Trim())
Start-Sleep -Seconds 3
'@

$dummyOut = Join-Path $dir 'test-loop-dummy-out.txt'
if (Test-Path -LiteralPath $dummyOut) { Remove-Item -LiteralPath $dummyOut -Force }

$dummy = Start-Process powershell.exe -ArgumentList '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $dummyFile, '-Inner', $inner -PassThru -WindowStyle Hidden -RedirectStandardOutput $dummyOut

$reaper = $null
if (-not $NoWatcher) {
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = 'powershell.exe'
    $psi.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + (Join-Path $here 'reaper.ps1') + '" -ServerPid ' + $dummy.Id
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $psi.CreateNoWindow = $true
    $reaper = [Diagnostics.Process]::Start($psi)
    $reaper.StandardInput.Write("ARM|loop1`n")
    $reaper.StandardInput.Flush()
}

$answer = ''
# without a watcher the answer only arrives when the survivor dies (~40 s), so the wait has to be longer
$waitSec = if ($NoWatcher) { 90 } else { 30 }
$deadline = (Get-Date).AddSeconds($waitSec)
while ((Get-Date) -lt $deadline) {
    if (Test-Path -LiteralPath $dummyOut) {
        # the fake server still holds this file as its stdout, so read tolerant of a concurrent writer
        $fs = $null
        try {
            $fs = [IO.File]::Open($dummyOut, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
            $sr = New-Object IO.StreamReader($fs)
            $raw = $sr.ReadToEnd()
            $sr.Dispose()
        }
        catch { $raw = '' }
        finally { if ($fs) { $fs.Dispose() } }
        $answer = ($raw -replace '\s+', ' ').Trim()
        if ($answer -match 'read_ms=\d+') { break }
    }
    Start-Sleep -Milliseconds 250
}

$readMs = -1
if ($answer -match 'read_ms=(\d+)') { $readMs = [int]$matches[1] }
$fast = ($readMs -ge 0 -and $readMs -lt 8000)

# Shut the watcher down before reading its log: it writes STOP and only then exits, so once it is gone every
# line it wrote about this run is already on disk and the checks below cannot lose a race with it.
if ($reaper) {
    $reaper.StandardInput.Write("BYE`n")
    $reaper.StandardInput.Flush()
    $reaper.StandardInput.Close()
    [void]$reaper.WaitForExit(5000)
}

# The watcher of this run is the only process whose log lines carry srv=<this dummy pid>, so a loop1 line
# left in the same log by an earlier run can never stand in for a check that did not happen.
$claimed = $false
$gone = $false
$cut = $false
$mine = ''
if (-not $NoWatcher) {
    $logAll = ''
    if (Test-Path -LiteralPath $logPath) { $logAll = ([IO.File]::ReadAllText($logPath)) }
    $mine = @($logAll -split "`n" | Where-Object { ($_ -match ('srv=' + $dummy.Id + ' ')) -and ($_ -match 'job=loop1') }) -join "`n"
    $claimed = ($mine -match 'CLAIM job=loop1')
    $gone = ($mine -match 'CHILD_GONE job=loop1')
    $cut = ($mine -match 'CUT job=loop1 reason=pipe_holders child=\d+ killed=\S+')
}

Write-Output ("TEST dummy=$($dummy.Id) answer=$answer")
Write-Output ("TEST watcher=$(-not $NoWatcher) claimed=$claimed shell_gone=$gone cut=$cut read_ms=$readMs")
if ($dll -and (-not $NoWatcher)) {
    Add-Type -Path $dll.FullName
    $cm = [regex]::Matches($mine, 'CLAIM job=loop1 child=(\d+) \S+ stdout_handle=(\d+) stderr_handle=(\d+) stdout_obj=(-?\d+):(\d+) stderr_obj=(-?\d+):(\d+)')
    if ($cm.Count -gt 0) {
        $g = $cm[$cm.Count - 1].Groups
        foreach ($pair in @(@('stdout', [long[]]@([long]$g[4].Value, [long]$g[5].Value)), @('stderr', [long[]]@([long]$g[6].Value, [long]$g[7].Value)))) {
            $rows = @([OcPipe]::PeersByObject($pair[1], [int[]]@(0)))
            $writers = @($rows | Where-Object { $_.WriteEnd })
            Write-Output ('TEST holders_' + $pair[0] + '_after_cut=' + $writers.Count)
        }
    }
}
if ($NoWatcher) {
    $pass = ($readMs -ge 30000)
    $verdict = if ($pass) { 'PASS_HANG' } else { 'FAIL' }
}
else {
    $pass = ($claimed -and $gone -and $cut -and $fast)
    $verdict = if ($pass) { 'PASS' } else { 'FAIL' }
}
Write-Output ('TEST watcher=' + $(-not $NoWatcher) + ' verdict=' + $verdict)

& taskkill.exe /T /F /PID $dummy.Id 2>&1 | Out-Null
if ($pass) { exit 0 } else { exit 1 }
