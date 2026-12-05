# windows-opencode-bash-reaper

Ends an [opencode](https://opencode.ai) shell tool call that the tool's own timeout cut but could not
finish. Windows only.

## The failure this fixes

A shell tool call has a budget (`timeout`). opencode honors it: at the budget it kills the shell process
it started (`taskkill /pid <pid> /T /F`) and reports the cut. That is enough for a command whose whole
process tree is reachable from that shell. It is not enough when a **survivor keeps the call's output
pipe open**:

```
powershell (the tool's shell)  ->  cmd /c start /b cmd /c "for /L ... ping ..."   ->  exits
                                                        ^ survivor, still holds the write end
```

The tool killed its shell, the survivor is no longer in that shell's tree (`ParentProcessId` points at a
process that is already gone, so `/T` walks nothing), and the tool is still waiting for the end of the
output it reads. The call answers when the survivor dies, not when the budget ends: a call with
`timeout 4000` came back after **60 seconds** instead of after 4, and the session was parked for that
minute. Real commands take the same shape: `gradlew.bat` -> java daemon, installer and build launcher
scripts, `cmd /c start /b ...` - anything that starts a helper and exits.

`scripts/test-loop.ps1` builds that shape against a throwaway fake server and prints the wait it actually
measured. Without a watcher (`-NoWatcher`) the call answers after **39.4 s** - the survivor's lifetime, not
the budget. With the watcher it answers in **0.97 s**, and `reaper.log` says what it took:

```
CLAIM      job=call_6025acad12864aff880c4d02 child=16616 powershell.exe stdout_obj=...:37
CHILD_GONE job=call_6025acad12864aff880c4d02 child=16616
CUT        job=call_6025acad12864aff880c4d02 reason=pipe_holders child=16616 killed=19008(cmd) 19344(ping)
```

## How it works

The tool's timeout stays in charge. This plugin adds two things around it:

1. **A ceiling.** The requested budget is capped at `maxTimeoutMs`, and a call with no timeout gets
   `defaultTimeoutMs` instead of the tool's own default. Both are written into the call's `timeout`
   argument in `tool.execute.before`.
2. **A witness.** Each call is announced to a separate watcher process before it runs (`ARM|<callID>`)
   and closed when the tool returns (`DONE|<callID>`).

The watcher does nothing while the call's shell is alive. It acts only when the shell is **gone** and the
call still has not returned - which is exactly what a finished kill looks like from the outside. Then it
terminates every process that holds a **write handle on the kernel object behind that call's stdout and
stderr**, which closes the pipe and lets the call answer with the tool's normal timeout report.

Finding those processes does not use the process tree, because the tree is what broke:

- at claim time (while the shell is still alive) the watcher reads the shell's `STD_INPUT_HANDLE`,
  `STD_OUTPUT_HANDLE`, `STD_ERROR_HANDLE` values from its PEB;
- it resolves each handle to its kernel object through `NtQuerySystemInformation`
  (`SystemExtendedHandleInformation`);
- every process with a handle to the same object is a holder, whatever its parent is;
- a holder is a *writer* (the only kind that can keep an output stream open) when `DuplicateHandle`
  accepts `GENERIC_WRITE` for that handle.

One watcher process per opencode server, started at plugin load and killed by itself when the server
closes its stdin or disappears.

## Install

The project is the source; the config gets a copy.

```
powershell -NoProfile -ExecutionPolicy Bypass -File install.ps1 -AddEntry
```

That copies `index.ts`, `package.json`, `lib/` and `scripts/` into
`<config>/plugins/windows-opencode-bash-reaper`, removes an older scattered install, and writes
`"./plugins/windows-opencode-bash-reaper",` as the first element of the `plugin` array in `opencode.jsonc`
(without `-AddEntry` the line is printed instead of written). Then restart the opencode server: plugins
are registered once per process.

`uninstall.ps1 [-RemoveEntry]` does the reverse. `npm run deploy` / `undeploy` wrap the same two scripts.

## Configuration

`scripts/conf.json`, read by both halves, one place to change (the plugin takes no options in
`opencode.jsonc`):

| key | meaning |
| --- | --- |
| `enabled` | `false` keeps the plugin loaded but watching nothing |
| `toolNames` | which tool ids to watch; 1.18.18 runs shell tools as `bash`, 2.x as `shell` |
| `defaultTimeoutMs` | used when the model passed no timeout |
| `maxTimeoutMs` | hard ceiling over the model's own timeout |
| `peerGraceMs` | how long a survivor may close the handles itself after the shell died |
| `claimWindowMs` | how long an unclaimed call is still looked for |
| `pollMs` | watcher loop interval |
| `rescanMax` / `rescanDelayMs` | re-checks after a kill round (holders born late) |
| `shellExes` | which direct children of the server count as the call's shell |
| `maxArmedJobs` | safety valve on the armed-job list |

## Checks

```
powershell -NoProfile -ExecutionPolicy Bypass -File scripts/reaper.ps1 -SelfTest
powershell -NoProfile -ExecutionPolicy Bypass -File scripts/test-loop.ps1                 # exit 0 on PASS
powershell -NoProfile -ExecutionPolicy Bypass -File scripts/test-loop.ps1 -NoWatcher      # exit 0 on PASS_HANG
```

`-SelfTest` proves the primitives against a live process: std handle values from a foreign PEB, the pipe
object behind a handle, its peers, the write-end probe, terminating a holder, output reaching EOF.
`test-loop.ps1` runs the whole loop against a throwaway fake server: claim the call's shell, watch it die,
cut the survivors, read the output to EOF; its answer line carries `read_ms=`. `-NoWatcher` starts no watcher
at all and expects the hang, so the two runs are the before/after pair of the same measurement.


## Logs

`%TEMP%\opencode\bash-reaper\plugin.log` - the plugin half: `SPAWN`, `TIMEOUT call=... asked=999999
used=600000 (cap)`, `CALL call=... ms=` (per call duration).
`%TEMP%\opencode\bash-reaper\reaper.log` - the watcher half: `START`, `ARM`, `CLAIM ... stdout_obj=...`,
`CHILD_GONE`, `CUT ... killed=14528(cmd) 17584(PING)`, `DONE`, `DROP_CUT`. That is the trail to read when
a call behaved differently than expected. `oc-pipe-<ver>.dll` next to the logs is the compiled
`scripts/oc-pipe.cs`; bump `$DllVer` in `reaper.ps1` when that C# changes. Both halves stamp local wall-clock
`HH:mm:ss.fff` and carry `srv=<server pid>`, so a `CALL` line in one file and the `CLAIM`/`CUT` lines of that
same call in the other are read side by side.

## Limits and notes

- Windows only: the kill is `taskkill`, and PEB/handle-table/DuplicateHandle are the Windows API.
- Written for the 1.18.18 plugin hook door (`server()` returning `tool.execute.before` /
  `tool.execute.after`). The desktop runtime's hook door is not wired; an unverified hook name would be a
  guess.
- It cuts **every** writer of that call's pipes, including a helper the command deliberately left running
  with inherited pipes - that is the point, and it is what the tool cannot otherwise undo. A job started
  with its own window/console (`Start-Process -WindowStyle Hidden`) does not inherit the pipes and
  survives.
- The claim is best-effort by creation time (a shell born after the call was announced, oldest first). A
  shell that dies within one poll of being born leaves `CLAIM_MISS`/`CLAIM_NO_HANDLES` in the log instead
  of cutting.
- Nothing is killed while a call is inside its own budget.
