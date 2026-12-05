// The decisions of the bash reaper: what timeout a call ends up with, the lines the reaper process
// understands, and the log stamp both halves write. No SDK, no process, no file access here beyond
// locating our own directory, so the rules can be read and tested on their own.
//
// The mechanism itself lives in scripts/reaper.ps1 (with oc-pipe.cs next to it). opencode keeps owning
// the timeout: the model's own budget is what cuts a call. This only puts a hard ceiling under it and
// tells the reaper which call to watch, so the reaper can finish a kill that the tool's own taskkill
// could not finish - a survivor that inherited the call's stdout/stderr pipe.
import path from "node:path"
import { fileURLToPath } from "node:url"

// Everything is found relative to this file, so the project can live anywhere; no install-time rewriting.
const LIB_DIR = path.dirname(fileURLToPath(import.meta.url))
export const SCRIPTS_DIR = path.join(LIB_DIR, "..", "scripts")

export const REAPER_PS = path.join(SCRIPTS_DIR, "reaper.ps1")
export const REAPER_CONF = path.join(SCRIPTS_DIR, "conf.json")

export type ReaperConf = {
  enabled: boolean
  toolNames: string[]
  defaultTimeoutMs: number
  maxTimeoutMs: number
}

function positiveInt(value: unknown, at: string): number {
  if (typeof value !== "number" || !Number.isFinite(value) || value <= 0) throw new Error(`${at} must be a positive number, got ${JSON.stringify(value)}`)
  return Math.floor(value)
}

// Throws on a bad conf: a silently guessed default would hide a typo in the conf file.
export function parseConf(raw: string): ReaperConf {
  const j = JSON.parse(raw) as Record<string, unknown>
  if (typeof j.enabled !== "boolean") throw new Error(`enabled must be true or false, got ${JSON.stringify(j.enabled)}`)
  if (!Array.isArray(j.toolNames) || j.toolNames.length === 0 || j.toolNames.some((t) => typeof t !== "string" || t === "")) {
    throw new Error(`toolNames must be a non-empty array of tool ids, got ${JSON.stringify(j.toolNames)}`)
  }
  const defaultTimeoutMs = positiveInt(j.defaultTimeoutMs, "defaultTimeoutMs")
  const maxTimeoutMs = positiveInt(j.maxTimeoutMs, "maxTimeoutMs")
  if (maxTimeoutMs < defaultTimeoutMs) throw new Error(`maxTimeoutMs ${maxTimeoutMs} is below defaultTimeoutMs ${defaultTimeoutMs}`)
  return { enabled: j.enabled, toolNames: j.toolNames as string[], defaultTimeoutMs, maxTimeoutMs }
}

export type TimeoutSource = "model" | "default" | "cap"

export type TimeoutDecision = {
  timeout: number
  source: TimeoutSource
  asked: number | null
}

// The model's own budget wins, unless it is missing (then the host default) or past the ceiling (then the
// ceiling, so one call cannot park the session for an hour).
export function decideTimeout(modelTimeout: unknown, conf: ReaperConf): TimeoutDecision {
  const asked = typeof modelTimeout === "number" && Number.isFinite(modelTimeout) && modelTimeout > 0 ? Math.floor(modelTimeout) : null
  if (asked === null) return { timeout: conf.defaultTimeoutMs, source: "default", asked: null }
  if (asked > conf.maxTimeoutMs) return { timeout: conf.maxTimeoutMs, source: "cap", asked }
  return { timeout: asked, source: "model", asked }
}

// One call id is one armed job. A call id is host generated (call_...) and never carries the separator;
// a stray one is dropped rather than guessed at, so the protocol can never split a line wrong.
function idPart(id: string): string {
  return id.replace(/[|\r\n]/g, "")
}

// Local wall clock, same HH:mm:ss.fff shape reaper.ps1 writes, so a plugin line and the reaper line that
// belongs to it can be read side by side.
export function stamp(now: Date = new Date()): string {
  const pad = (n: number, w = 2) => String(n).padStart(w, "0")
  return `${pad(now.getHours())}:${pad(now.getMinutes())}:${pad(now.getSeconds())}.${pad(now.getMilliseconds(), 3)}`
}

export function armLine(id: string): string {
  return `ARM|${idPart(id)}\n`
}

export function doneLine(id: string): string {
  return `DONE|${idPart(id)}\n`
}

export const BYE_LINE = "BYE\n"
