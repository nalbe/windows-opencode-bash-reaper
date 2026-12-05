// The process side of the bash reaper: keep one reaper process alive for this server, feed it the
// ARM/DONE lines of lib/core.ts, and keep its plugin-side log. The reaper is started at plugin load,
// before the first shell call, so nothing has to be armed mid-call.
import { spawn, type ChildProcessWithoutNullStreams } from "node:child_process"
import fs from "node:fs"
import os from "node:os"
import path from "node:path"
import { armLine, BYE_LINE, doneLine, REAPER_PS, stamp } from "./core"

// One directory for both halves: the reaper writes reaper.log here, this file writes plugin.log.
export const RUN_DIR = path.join(os.tmpdir(), "opencode", "bash-reaper")
const PLUGIN_LOG = path.join(RUN_DIR, "plugin.log")

export function log(what: string, detail: string): void {
  try {
    fs.mkdirSync(RUN_DIR, { recursive: true })
    fs.appendFileSync(PLUGIN_LOG, `${stamp()} srv=${process.pid} ${what} ${detail}\n`, "utf8")
  } catch {
    // a log that cannot be written must never fail the tool call it belongs to; the server console is
    // where it lands then
    console.warn(`bash-reaper ${what} ${detail}`)
  }
}

let reaper: ChildProcessWithoutNullStreams | null = null
const armed = new Map<string, number>()

function alive(): boolean {
  return reaper !== null && reaper.exitCode === null && !reaper.stdin.destroyed
}

// The reaper dies when its stdin closes or when the server pid disappears, so a respawn only happens
// here, when a call actually needs it.
export function ensureReaper(): ChildProcessWithoutNullStreams | null {
  if (alive()) return reaper
  if (!fs.existsSync(REAPER_PS)) {
    log("PS_MISSING", REAPER_PS)
    return null
  }
  const child = spawn(
    "powershell.exe",
    ["-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", REAPER_PS, "-ServerPid", String(process.pid)],
    { stdio: ["pipe", "ignore", "ignore"], windowsHide: true },
  )
  child.on("error", (e: any) => {
    if (reaper === child) reaper = null
    log("SPAWN_FAIL", String(e?.message ?? e))
  })
  child.on("exit", (code, signal) => {
    if (reaper === child) reaper = null
    log("REAPER_EXIT", `pid=${child.pid} code=${code} signal=${signal}`)
  })
  reaper = child
  log("SPAWN", `pid=${child.pid}`)
  return child
}

export function armCall(id: string): void {
  if (id === "") return
  const child = ensureReaper()
  if (!child) return
  try {
    child.stdin.write(armLine(id))
  } catch (e) {
    log("ARM_FAIL", `call=${id} ${String(e)}`)
    return
  }
  armed.set(id, Date.now())
}

export function doneCall(id: string): void {
  const startedAt = armed.get(id)
  armed.delete(id)
  if (startedAt === undefined) return
  if (alive()) {
    try {
      reaper!.stdin.write(doneLine(id))
    } catch (e) {
      log("DONE_FAIL", `call=${id} ${String(e)}`)
    }
  }
  log("CALL", `call=${id} ms=${Date.now() - startedAt}`)
}

export function stopReaper(): void {
  if (!alive()) return
  try {
    reaper!.stdin.write(BYE_LINE)
    reaper!.stdin.end()
  } catch {
    // the pipe is already gone; the reaper sees that and leaves on its own
  }
  log("BYE", `armed=${armed.size}`)
}
