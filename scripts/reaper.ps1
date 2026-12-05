# reaper.ps1 - keeps a foreground shell tool call from waiting for output forever.
#
# opencode already owns the timeout: it kills the shell it started at the requested budget and reports
# the cut to the model. What it cannot do is close the write end of that shell's stdout/stderr pipe,
# which a stranger that inherited the handles keeps open - then the call sits waiting for output long
# after its budget, and the session is stuck with it. The classic shape is a launcher that exits
# (gradlew.bat -> java daemon, cmd /c start /b ...): the survivor's ParentProcessId points at a dead
# process, so taskkill /T reaches nothing.
#
# So this process does only that one thing, and it never competes with the tool's timeout: the server
# writes one line per shell call into its stdin (ARM id, DONE id when the call is over). The reaper
# claims the shell child the server spawned for that call and remembers the kernel object behind its
# stdout and stderr pipes. While the shell is alive the reaper does nothing at all. The moment the shell
# is gone and the call still has not returned - which is what the tool's own kill looks like from the
# outside - it terminates every process that still holds a write handle on those two objects, which is
# what lets the call return. The pipe object is the identity, so the parent chain of the holder does not
# matter.
#
# The reaper never touches a call that finished: DONE drops the armed job before anything is killed. It
# exits when stdin closes (the server went away) or when the server pid disappears.
#
#   powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File reaper.ps1 -ServerPid <pid>
#   powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File reaper.ps1 -SelfTest
#
# -SelfTest proves the primitives (std handles of a foreign process, the pipe object behind a handle,
# its peers, the write-end probe, terminating one). test-loop.ps1 next to this file proves the whole
# loop against a throwaway fake server: claim, the shell's end, the cut, the output reaching EOF.
#
# Knobs live in conf.json next to this file: peerGraceMs is how long a survivor is given to close the
# handles itself after the shell died, claimWindowMs how long an unclaimed call is still looked for,
# pollMs the loop interval, rescanMax/rescanDelayMs the re-checks after a kill round, shellExes what
# counts as a tool shell, maxArmedJobs the safety valve. oc-pipe.cs is compiled once into a DLL cached
# under %TEMP%\opencode\bash-reaper; bump $DllVer whenever oc-pipe.cs changes. Events land in reaper.log
# next to that DLL.
param(
    [int]$ServerPid = 0,
    [string]$ConfPath = (Join-Path $PSScriptRoot 'conf.json'),
    [switch]$SelfTest
)

$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'
$DllVer = 'v7'

# ---------------------------------------------------------------- plumbing
$CacheDir = Join-Path $env:TEMP 'opencode\bash-reaper'
New-Item -ItemType Directory -Force -Path $CacheDir | Out-Null
$LogPath = Join-Path $CacheDir 'reaper.log'

if (Test-Path -LiteralPath $LogPath) {
    if ((Get-Item -LiteralPath $LogPath).Length -gt 2097152) {
        $tail = @(Get-Content -LiteralPath $LogPath -Tail 400)
        Set-Content -LiteralPath $LogPath -Value $tail -Encoding UTF8
    }
}

function Say([string]$what, [string]$detail) {
    Add-Content -LiteralPath $LogPath -Value ('{0} srv={1} {2} {3}' -f (Get-Date -Format 'HH:mm:ss.fff'), $ServerPid, $what, $detail) -Encoding UTF8
}

function ExeName([int]$procId) {
    $proc = Get-Process -Id $procId -ErrorAction SilentlyContinue
    if ($proc) { return $proc.ProcessName }
    return '?'
}

# ---------------------------------------------------------------- oc-pipe assembly
if (-not (Test-Path -LiteralPath $ConfPath)) {
    Say 'CONF_MISSING' $ConfPath
    Write-Output "bash-reaper: no conf at $ConfPath"
    exit 3
}
$Conf = Get-Content -LiteralPath $ConfPath -Raw | ConvertFrom-Json

$dll = Join-Path $CacheDir ('oc-pipe-' + $DllVer + '.dll')
$cs = Join-Path $PSScriptRoot 'oc-pipe.cs'
if (-not (Test-Path -LiteralPath $dll)) {
    $tmp = ($dll + '.tmp' + $PID)
    try {
        Add-Type -Path $cs -OutputAssembly $tmp -WarningAction SilentlyContinue
        if (Test-Path -LiteralPath $tmp) { Move-Item -LiteralPath $tmp -Destination $dll -Force }
        Say 'DLL_BUILT' $dll
    }
    catch {
        Say 'DLL_BUILD_FAIL' $_.Exception.Message
    }
}
if (Test-Path -LiteralPath $dll) {
    try { Add-Type -Path $dll } catch { Say 'DLL_LOAD_FAIL' $_.Exception.Message }
}
if (-not ('OcPipe' -as [type])) {
    Say 'TYPE_MISSING' $dll
    Write-Output "bash-reaper: the oc-pipe type is unavailable ($dll), cannot watch anything."
    exit 3
}

$selfPid = $PID
$exclude = [int[]]@($selfPid)
if ($ServerPid -gt 0) { $exclude = [int[]]@($selfPid, $ServerPid) }

# ---------------------------------------------------------------- finish one call's kill
# opencode owns the timeout and the kill of the shell it started; this only finishes what that kill cannot
# reach: it terminates every process that still holds a write handle on the call's stdout/stderr pipe
# objects, which is what lets the call return. The shell itself is skipped - it is already gone or already
# being killed by the tool.
function Cut-Call($job, [string]$reason) {
    $killed = @()
    for ($round = 1; $round -le [int]$Conf.rescanMax; $round++) {
        $targets = @{}
        foreach ($handleObject in @($job.ObjOut, $job.ObjErr)) {
            if ($null -eq $handleObject -or $handleObject[0] -eq 0) { continue }
            $rows = [OcPipe]::PeersByObject($handleObject, $exclude)
            foreach ($row in $rows) {
                if (-not $row.WriteEnd) { continue }
                $procId = [int]$row.Pid
                if ($procId -eq $job.ChildPid) { continue }
                $targets[$procId] = $true
            }
        }
        if ($targets.Count -eq 0) {
            if ($round -eq 1) { Say 'CUT_NOTHING' "job=$($job.Id) reason=$reason child=$($job.ChildPid)" }
            break
        }
        foreach ($procId in $targets.Keys) {
            $name = ExeName $procId
            if ([OcPipe]::Terminate($procId, 124)) {
                $killed += ('{0}({1})' -f $procId, $name)
            }
            elseif (-not [OcPipe]::Alive($procId)) {
                # the process was already on its way out when the handle was opened
                $killed += ('{0}({1})gone' -f $procId, $name)
            }
            else {
                Say 'TERM_FAIL' "job=$($job.Id) pid=$procId $name"
            }
        }
        Start-Sleep -Milliseconds ([int]$Conf.rescanDelayMs)
    }
    Say 'CUT' "job=$($job.Id) reason=$reason child=$($job.ChildPid) killed=$($killed -join ' ')"
    return ,$killed
}

# ---------------------------------------------------------------- claim the shell of an armed call
# The oldest shell child born after the call was armed and not already claimed belongs to it: the tool
# spawns its shell right after the hook writes ARM, so it is born before any other helper the call's own
# code may start.
function Claim-Call($job) {
    $rows = [OcPipe]::Children($ServerPid)
    $floor = $job.ArmTicks - 2000000
    $pool = @($rows | Where-Object {
            ($Conf.shellExes -contains $_.Exe) -and
            ($_.Created -ge $floor) -and
            ($_.Created -ne 0) -and
            ($_.Pid -ne $selfPid) -and
            ($script:claimedPids -notcontains $_.Pid)
        } | Sort-Object -Property Created)
    if ($pool.Count -eq 0) { return $false }

    $child = $pool[0]
    $handles = [OcPipe]::StdHandles([int]$child.Pid)
    if ($null -eq $handles) {
        Say 'CLAIM_NO_HANDLES' "job=$($job.Id) child=$($child.Pid) $($child.Exe)"
        return $false
    }
    $job.ChildPid = [int]$child.Pid
    $script:claimedPids += $child.Pid
    $job.ObjOut = [OcPipe]::PipeObject([int]$child.Pid, $handles[1])
    $job.ObjErr = [OcPipe]::PipeObject([int]$child.Pid, $handles[2])
    Say 'CLAIM' ('job={0} child={1} {2} stdout_handle={3} stderr_handle={4} stdout_obj={5}:{6} stderr_obj={7}:{8}' -f `
            $job.Id, $child.Pid, $child.Exe, $handles[1], $handles[2], $job.ObjOut[0], $job.ObjOut[1], $job.ObjErr[0], $job.ObjErr[1])
    return $true
}

# ---------------------------------------------------------------- self test
# Proves the primitives on the shape that used to hang: a shell whose output is a redirected pipe, a
# launcher that exits at once and a survivor that inherited the pipe. The reaper must find that
# survivor by pipe identity (its own parent chain is broken), cut it, and the pipe must reach EOF.
function Run-SelfTest {
    $inner = Join-Path $CacheDir 'selftest-inner.ps1'
    Set-Content -LiteralPath $inner -Encoding UTF8 -Value @'
$si = New-Object Diagnostics.ProcessStartInfo
$si.FileName = 'cmd.exe'
$si.Arguments = '/c start /b cmd /c ping -n 90 127.0.0.1 >nul'
$si.UseShellExecute = $false
$g = [Diagnostics.Process]::Start($si)
Write-Output "launcher=$($g.Id)"
Start-Sleep -Seconds 6
'@

    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = 'powershell.exe'
    $psi.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $inner + '"'
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.CreateNoWindow = $true
    $parent = [Diagnostics.Process]::Start($psi)
    $childPid = $parent.Id

    Start-Sleep -Milliseconds 1500
    $handles = [OcPipe]::StdHandles($childPid)
    if ($null -eq $handles) { Write-Output 'SELFTEST verdict=FAIL reason=no std handles on the live test shell'; return }
    $objOut = [OcPipe]::PipeObject($childPid, $handles[1])
    if ($objOut[0] -eq 0) { Write-Output ('SELFTEST verdict=FAIL reason=child stdout handle row not in the table child=' + $childPid + ' handle=' + $handles[1] + ' table=[' + [OcPipe]::SelfDescribe() + ']'); return }

    $rows = @([OcPipe]::PeersByObject($objOut, [int[]]@($selfPid)))
    $dump = (@($rows | ForEach-Object { '{0}:{1}:h={2}:acc={3:X8}:type={4}:{5}' -f $_.Pid, (ExeName ([int]$_.Pid)), $_.Handle, $_.Access, $_.TypeIndex, $(if ($_.WriteEnd) { 'W' } else { 'r' }) })) -join ' '
    $writers = @($rows | Where-Object { $_.WriteEnd -and $_.Pid -ne $childPid })
    Write-Output ('SELFTEST child={0} stdout_handle={1} obj={2} obj_type={3} peers={4} [{5}]' -f $childPid, $handles[1], $objOut[0], $objOut[1], $rows.Count, $dump)
    $probeMasks = [int[]]@(0x40000, 0x40000000, 0xC0000000, 0x100000)
    $other = @($rows | Where-Object { $_.Pid -ne $childPid } | Select-Object -First 1)
    $otherLine = '(none)'
    if ($other.Count -gt 0) { $otherLine = ('pid={0} h={1} acc={2:X8} {3}' -f $other[0].Pid, $other[0].Handle, $other[0].Access, [OcPipe]::ProbeAccess([int]$other[0].Pid, $other[0].Handle, $probeMasks)) }
    Write-Output ('SELFTEST child_probe={0} other_probe={1}' -f [OcPipe]::ProbeAccess($childPid, $handles[1], $probeMasks), $otherLine)

    foreach ($row in $writers) { [void][OcPipe]::Terminate([int]$row.Pid, 124) }
    Start-Sleep -Milliseconds 600
    $survived = @($writers | Where-Object { [OcPipe]::Alive([int]$_.Pid) })
    $survivorList = (@($survived | ForEach-Object { '{0}:{1}' -f $_.Pid, (ExeName ([int]$_.Pid)) })) -join ' '

    # what the tool itself does at timeout: kill the shell it started, then wait for the output to end.
    & taskkill.exe /T /F /PID $childPid 2>&1 | Out-Null
    $eof = $parent.StandardOutput.ReadToEndAsync()
    $gotEof = $eof.Wait(4000)
    $text = if ($gotEof) { ($eof.Result -replace '\s+', ' ').Trim() } else { '(no eof)' }
    $verdict = if ($gotEof -and $survived.Count -eq 0 -and $writers.Count -gt 0) { 'PASS' } else { 'FAIL' }
    Write-Output ('SELFTEST writers={0} survived={1} shell_killed=1 eof={2} read={3} verdict={4}' -f `
            @($writers).Count, $survivorList, $gotEof, $text, $verdict)
}

if ($SelfTest) { Run-SelfTest; return }

# ---------------------------------------------------------------- watch loop
if ($ServerPid -le 0) {
    Say 'NO_SERVER_PID' ''
    Write-Output 'bash-reaper: -ServerPid is required to watch calls.'
    exit 3
}

[OcPipe]::StartStdin()
$script:claimedPids = @()
$script:jobs = @()
Say 'START' ("conf=$ConfPath peer_grace=$($Conf.peerGraceMs) claim_window=$($Conf.claimWindowMs) poll=$($Conf.pollMs) rescan=$($Conf.rescanMax)x$($Conf.rescanDelayMs) shells=$($Conf.shellExes -join ',')")

while ($true) {
    # 1. stdin: ARM/DONE lines from the server, plus the two ways this process is supposed to die.
    $quit = $false
    while ($true) {
        $line = [OcPipe]::PollStdin()
        if ($null -eq $line) {
            if ([OcPipe]::StdinEnded()) { $quit = $true }
            break
        }
        $cells = $line.Trim() -split '\|'
        if ($cells[0] -eq 'ARM' -and $cells.Count -ge 2) {
            $job = [pscustomobject]@{
                Id       = $cells[1]
                ArmTicks = [DateTime]::UtcNow.ToFileTimeUtc()
                ChildPid = 0
                ObjOut   = $null
                ObjErr   = $null
                DeadAt   = 0
                Cut      = $false
                CutAt    = 0
            }
            $script:jobs += $job
            Say 'ARM' "job=$($job.Id) armed=$($script:jobs.Count)"
        }
        elseif ($cells[0] -eq 'DONE' -and $cells.Count -ge 2) {
            $hit = @($script:jobs | Where-Object { $_.Id -eq $cells[1] })
            if ($hit.Count -gt 0) {
                foreach ($job in $hit) {
                    Say 'DONE' "job=$($job.Id) child=$($job.ChildPid) cut=$($job.Cut)"
                    if ($job.ChildPid -gt 0) { $script:claimedPids = @($script:claimedPids | Where-Object { $_ -ne $job.ChildPid }) }
                }
                $script:jobs = @($script:jobs | Where-Object { $_.Id -ne $cells[1] })
            }
            else { Say 'DONE_STRAY' "job=$($cells[1])" }
        }
        elseif ($cells[0] -eq 'BYE') { $quit = $true }
    }
    if ($quit) { Say 'STDIN_CLOSED' ''; break }

    if ($script:jobs.Count -gt [int]$Conf.maxArmedJobs) {
        $drop = @($script:jobs | Sort-Object -Property ArmTicks | Select-Object -First ($script:jobs.Count - [int]$Conf.maxArmedJobs))
        foreach ($job in $drop) { Say 'DROP_SATURATED' "job=$($job.Id)" }
        $script:jobs = @($script:jobs | Where-Object { $drop.Id -notcontains $_.Id })
    }

    # 2. the server disappearing without closing stdin still ends this process.
    if (-not [OcPipe]::Alive($ServerPid)) { Say 'SERVER_GONE' ''; break }

    $now = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    $nowTicks = [DateTime]::UtcNow.ToFileTimeUtc()
    foreach ($job in $script:jobs) {
        if ($job.ChildPid -eq 0) {
            if (($nowTicks - $job.ArmTicks) -ge ([int]$Conf.claimWindowMs * 10000)) {
                Say 'CLAIM_MISS' "job=$($job.Id) armed_ms=$([int](($nowTicks - $job.ArmTicks) / 10000))"
                $job.Cut = $true
                $job.CutAt = $now
                continue
            }
            [void](Claim-Call $job)
            continue
        }

        if (-not [OcPipe]::Alive($job.ChildPid)) {
            if ($job.DeadAt -eq 0) {
                $job.DeadAt = $now
                Say 'CHILD_GONE' "job=$($job.Id) child=$($job.ChildPid)"
            }
        }
        # Alive: opencode owns the call and its own timeout kill, this stays out of it.
        # Gone and the call is still armed: the kill (or the command's own end) happened but the call did
        # not return, so something else is holding its pipes open. Give the survivors a moment to close
        # the handles themselves, then finish the kill by cutting those holders.
        if ($job.Cut) { continue }
        if ($job.DeadAt -eq 0) { continue }
        if (($now - $job.DeadAt) -ge [int]$Conf.peerGraceMs) {
            [void](Cut-Call $job 'pipe_holders')
            $job.Cut = $true
            $job.CutAt = $now
        }
    }

    # 3. a job that was cut leaves the list once the server said DONE; if the server never says it, it
    # still leaves a few seconds later so its claimed pid is not held forever.
    $script:jobs = @($script:jobs | Where-Object {
            if ($_.Cut -and ($now - $_.CutAt) -gt 5000) {
                if ($_.ChildPid -gt 0) { $script:claimedPids = @($script:claimedPids | Where-Object { $_ -ne $_.ChildPid }) }
                Say 'DROP_CUT' "job=$($_.Id) child=$($_.ChildPid)"
                $false
            }
            else { $true }
        })
    Start-Sleep -Milliseconds ([int]$Conf.pollMs)
}

foreach ($job in $script:jobs) {
    if ($job.ChildPid -gt 0) { $script:claimedPids = @($script:claimedPids | Where-Object { $_ -ne $job.ChildPid }) }
}
Say 'STOP' "armed=$($script:jobs.Count)"
