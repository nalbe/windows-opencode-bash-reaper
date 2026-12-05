/**
 * windows-opencode-bash-reaper - keeps a shell tool call from waiting for output after its own budget passed.
 *
 * The timeout stays opencode's: the model's `timeout` (or the conf default when it passed none) is what
 * cuts the call, and opencode's kill (taskkill /T /F on the shell it started) is what does the cutting.
 * This plugin adds two things around that mechanism:
 *
 * - a ceiling: `maxTimeoutMs` in scripts/conf.json caps the requested budget, so one call cannot park a
 *   session;
 * - a witness: each call is announced to a watcher process (scripts/reaper.ps1) before it runs and closed
 *   when the tool returns.
 *
 * The witness exists because opencode's kill is not always enough to end the call. A shell that exits
 * while a stranger keeps its stdout/stderr write handles open leaves the tool waiting for output that
 * will never come - a launcher that exits (cmd /c start /b, gradlew -> java daemon) breaks the parent
 * chain taskkill walks. So when the watched shell is gone and the call still has not returned, the
 * reaper terminates every process holding a write handle on that call's pipe objects, which is what
 * finally lets the call answer.
 *
 * Everything is found relative to this file (lib/core, lib/run, scripts/), so the same folder works in
 * the source tree and in an installed copy; install.ps1 drops it into <config>/plugins/ and registers it
 * in opencode.jsonc. The plugin is written for the 1.18.18 hook door (`server` returning
 * `tool.execute.before` / `tool.execute.after`); the desktop runtime's hook door is not wired because
 * nothing here runs the reaper through it and an unverified hook name would be a guess.
 *
 * Both halves log into the system temp directory under opencode\bash-reaper: plugin.log from here,
 * reaper.log from the watcher.
 */

import fs from "node:fs"
import { decideTimeout, parseConf, REAPER_CONF, type ReaperConf } from "./lib/core"
import { armCall, doneCall, ensureReaper, log, stopReaper } from "./lib/run"

type CallInfo = { tool: string; callID?: string }
type CallArgs = { args: Record<string, unknown> }

function loadConf(): ReaperConf | null {
  try {
    return parseConf(fs.readFileSync(REAPER_CONF, "utf8"))
  } catch (e) {
    log("CONF_FAIL", `${REAPER_CONF} ${String(e)}`)
    console.warn(`bash-reaper: watching nothing, conf unreadable at ${REAPER_CONF}: ${String(e)}`)
    return null
  }
}

const id = "windows-opencode-bash-reaper"

async function server(_input: unknown) {
  const conf = loadConf()
  if (conf === null) return {}
  if (!conf.enabled) {
    log("DISABLED", "enabled=false in scripts/conf.json")
    return {}
  }

  // Started before the first call, so the watcher is already reading when the first ARM line is written.
  ensureReaper()
  process.on("exit", stopReaper)

  return {
    "tool.execute.before": async (input: CallInfo, output: CallArgs) => {
      if (!conf.toolNames.includes(input.tool)) return
      const decision = decideTimeout(output.args.timeout, conf)
      output.args.timeout = decision.timeout
      if (decision.source !== "model") {
        log("TIMEOUT", `call=${input.callID ?? "?"} asked=${decision.asked ?? "none"} used=${decision.timeout} (${decision.source})`)
      }
      armCall(input.callID ?? "")
    },

    "tool.execute.after": async (input: CallInfo) => {
      if (!conf.toolNames.includes(input.tool)) return
      doneCall(input.callID ?? "")
    },
  }
}

export default { id, server }
