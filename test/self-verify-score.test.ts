import { describe, expect, test } from "bun:test"
import { spawnSync } from "node:child_process"
import fs from "node:fs"
import os from "node:os"
import path from "node:path"

const ROOT = path.resolve(import.meta.dir, "..")
const env = { ...process.env, PYTHONDONTWRITEBYTECODE: "1" }
const SCORE = path.join(ROOT, "scripts", "self-verify-score.py")
const EVAL = path.join(ROOT, "scripts", "self-verify-eval.sh")
const TIMEOUT = 60_000

function score(args: string[]) {
  return spawnSync("python3", [SCORE, ...args], {
    cwd: ROOT,
    env,
    encoding: "utf8",
    timeout: TIMEOUT,
  })
}

function fixture(provider: string, name: string) {
  const base = path.join(ROOT, "eval", "self-verify", provider, "fixtures", name)
  return {
    log: path.join(base, "debug.log"),
    report: path.join(base, "report.json"),
  }
}

describe("self-verify-score", () => {
  test("cursor pass fixture exits 0 with verdict pass", () => {
    const f = fixture("cursor", "pass")
    const result = score([
      "--provider", "cursor", "--host", "omp",
      "--log", f.log, "--report", f.report,
    ])
    expect(result.error).toBeUndefined()
    expect(result.status).toBe(0)
    const payload = JSON.parse(result.stdout)
    expect(payload.verdict).toBe("pass")
    expect(payload.rows.map((r: { id: string }) => r.id)).toContain("L3")
    expect(payload.rows.map((r: { id: string }) => r.id)).toContain("T4f")
    expect(payload.rows.map((r: { id: string }) => r.id)).toContain("P2")
  }, TIMEOUT)

  test("cursor fail-l3 fixture exits 1", () => {
    const f = fixture("cursor", "fail-l3")
    const result = score([
      "--provider", "cursor", "--host", "mimo",
      "--log", f.log, "--report", f.report,
    ])
    expect(result.status).toBe(1)
    const payload = JSON.parse(result.stdout)
    expect(payload.verdict).toBe("fail")
    const l3 = payload.rows.find((r: { id: string }) => r.id === "L3")
    expect(l3.result).toBe("failed")
  }, TIMEOUT)

  test("incomplete report exits 2", () => {
    const f = fixture("cursor", "incomplete")
    const result = score([
      "--provider", "cursor", "--host", "dsh",
      "--log", f.log, "--report", f.report,
    ])
    expect(result.status).toBe(2)
    expect(JSON.parse(result.stdout).verdict).toBe("incomplete")
  }, TIMEOUT)

  test("devin pass and bridge failure", () => {
    const pass = fixture("devin", "pass")
    const ok = score([
      "--provider", "devin", "--host", "pi",
      "--log", pass.log, "--report", pass.report,
    ])
    expect(ok.status).toBe(0)
    expect(JSON.parse(ok.stdout).verdict).toBe("pass")

    const bad = fixture("devin", "fail-bridge")
    const fail = score([
      "--provider", "devin", "--host", "kilo",
      "--log", bad.log, "--report", bad.report,
    ])
    expect(fail.status).toBe(1)
    const payload = JSON.parse(fail.stdout)
    expect(payload.verdict).toBe("fail")
    expect(payload.rows.find((r: { id: string }) => r.id === "P1").result).toBe("failed")
  }, TIMEOUT)

  test("rejects opencode host", () => {
    const f = fixture("cursor", "pass")
    const result = score([
      "--provider", "cursor", "--host", "opencode",
      "--log", f.log, "--report", f.report,
    ])
    expect(result.status).toBe(2)
    expect(JSON.parse(result.stdout).verdict).toBe("incomplete")
  }, TIMEOUT)

  test("writes score.json when --out is set", () => {
    const f = fixture("cursor", "pass")
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "self-verify-score-"))
    const out = path.join(dir, "score.json")
    try {
      const result = score([
        "--provider", "cursor", "--host", "omp",
        "--log", f.log, "--report", f.report, "--out", out,
      ])
      expect(result.status).toBe(0)
      expect(JSON.parse(fs.readFileSync(out, "utf8")).verdict).toBe("pass")
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  }, TIMEOUT)

  test("requiredWhenPresent skips fail when capability is claimed", () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "self-verify-t4-"))
    try {
      const log = path.join(dir, "debug.log")
      const report = path.join(dir, "report.json")
      fs.copyFileSync(fixture("cursor", "pass").log, log)
      const body = JSON.parse(fs.readFileSync(fixture("cursor", "pass").report, "utf8"))
      body.capabilities.todoList = true
      body.steps.t4 = { skipped: true, evidence: "actor skipped despite todoList" }
      fs.writeFileSync(report, JSON.stringify(body, null, 2) + "\n")
      const result = score([
        "--provider", "cursor", "--host", "omp",
        "--log", log, "--report", report,
      ])
      expect(result.status).not.toBe(0)
      const payload = JSON.parse(result.stdout)
      expect(["fail", "incomplete"]).toContain(payload.verdict)
      const t4a = payload.rows.find((r: { id: string }) => r.id === "T4a")
      expect(t4a.result).not.toBe("skipped")
      expect(t4a.result).not.toBe("passed")
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  }, TIMEOUT)

  test("L3 fails without follow-up boundary marker", () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "self-verify-l3-"))
    try {
      const log = path.join(dir, "debug.log")
      const report = path.join(dir, "report.json")
      const raw = fs.readFileSync(fixture("cursor", "pass").log, "utf8")
        .split("\n")
        .filter((line) => !line.includes("self-verify: follow-up boundary"))
        .join("\n")
      fs.writeFileSync(log, raw)
      const body = JSON.parse(fs.readFileSync(fixture("cursor", "pass").report, "utf8"))
      delete body.followUp
      fs.writeFileSync(report, JSON.stringify(body, null, 2) + "\n")
      const result = score([
        "--provider", "cursor", "--host", "omp",
        "--log", log, "--report", report,
      ])
      expect(result.status).toBe(1)
      const l3 = JSON.parse(result.stdout).rows.find((r: { id: string }) => r.id === "L3")
      expect(l3.result).toBe("failed")
      expect(l3.evidence).toMatch(/follow-up boundary/i)
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  }, TIMEOUT)

  test("Devin bridge rows block when catalog was not inspected", () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "self-verify-p1-"))
    try {
      const log = path.join(dir, "debug.log")
      const report = path.join(dir, "report.json")
      fs.copyFileSync(fixture("devin", "pass").log, log)
      const body = JSON.parse(fs.readFileSync(fixture("devin", "pass").report, "utf8"))
      body.catalogInspected = false
      body.cursorBridgeAdvertised = false
      body.cursorBridgeEmitted = false
      fs.writeFileSync(report, JSON.stringify(body, null, 2) + "\n")
      const result = score([
        "--provider", "devin", "--host", "pi",
        "--log", log, "--report", report,
      ])
      expect(result.status).toBe(2)
      const payload = JSON.parse(result.stdout)
      expect(payload.verdict).toBe("incomplete")
      expect(payload.rows.find((r: { id: string }) => r.id === "P1").result).toBe("blocked")
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  }, TIMEOUT)

  test("L3 ignores a warm line from before the follow-up Run", () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "self-verify-l3-warm-"))
    try {
      const log = path.join(dir, "debug.log")
      const report = path.join(dir, "report.json")
      const lines = fs.readFileSync(fixture("cursor", "pass").log, "utf8").split("\n")
      const marker = lines.findIndex((line) => line.includes("self-verify: follow-up boundary"))
      const prior = lines.findIndex((line) => line.includes("cache diagnosis:"))
      const followRun = lines.findIndex((line, index) => index > marker && line.includes("outbound Run:"))
      const followDiag = lines.findIndex((line, index) => index > followRun && line.includes("cache diagnosis:"))
      lines[prior] = "cache diagnosis: continuity=warm session=main"
      lines[followRun] = lines[followRun]!
        .replace("reset=false", "reset=true")
        .replace("systemPromptLen=0", "systemPromptLen=1200")
        .replace("requestContextReused=true", "requestContextReused=false")
      lines[followDiag] = "cache diagnosis: continuity=cold coldReason=remint session=main"
      fs.writeFileSync(log, lines.join("\n"))
      fs.copyFileSync(fixture("cursor", "pass").report, report)
      const result = score([
        "--provider", "cursor", "--host", "omp",
        "--log", log, "--report", report,
      ])
      expect(result.status).toBe(1)
      const l3 = JSON.parse(result.stdout).rows.find((r: { id: string }) => r.id === "L3")
      expect(l3.result).toBe("failed")
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  }, TIMEOUT)

  test("L3 does not treat a missing systemPromptLen as zero", () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "self-verify-l3-sys-"))
    try {
      const log = path.join(dir, "debug.log")
      const report = path.join(dir, "report.json")
      const lines = fs.readFileSync(fixture("cursor", "pass").log, "utf8").split("\n")
      const marker = lines.findIndex((line) => line.includes("self-verify: follow-up boundary"))
      const followRun = lines.findIndex((line, index) => index > marker && line.includes("outbound Run:"))
      lines[followRun] = lines[followRun]!.replace(/ systemPromptLen=\S+/, "")
      fs.writeFileSync(log, lines.join("\n"))
      fs.copyFileSync(fixture("cursor", "pass").report, report)
      const result = score([
        "--provider", "cursor", "--host", "omp",
        "--log", log, "--report", report,
      ])
      expect(result.status).toBe(1)
      const l3 = JSON.parse(result.stdout).rows.find((r: { id: string }) => r.id === "L3")
      expect(l3.result).toBe("failed")
      expect(l3.evidence).toMatch(/systemPromptLen/)
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  }, TIMEOUT)

  test("Devin L3 ignores a warm line that is not the follow-up Run", () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "self-verify-l3-devin-"))
    try {
      const log = path.join(dir, "debug.log")
      const report = path.join(dir, "report.json")
      const lines = fs.readFileSync(fixture("devin", "pass").log, "utf8").split("\n")
      const marker = lines.findIndex((line) => line.includes("self-verify: follow-up boundary"))
      const prior = lines.findIndex((line) => line.includes("cache diagnosis:"))
      const followRun = lines.findIndex((line, index) => index > marker && line.includes("outbound Run:"))
      const followDiag = lines.findIndex((line, index) => index > followRun && line.includes("cache diagnosis:"))
      lines[prior] = "cache diagnosis: continuity=warm prefixHash=abc123"
      lines[followRun] = "outbound Run: conversation=dev-1 checkpointLen=0 reset=true"
      lines[followDiag] = "cache diagnosis: continuity=cold coldReason=remint"
      fs.writeFileSync(log, lines.join("\n"))
      fs.copyFileSync(fixture("devin", "pass").report, report)
      const result = score([
        "--provider", "devin", "--host", "pi",
        "--log", log, "--report", report,
      ])
      expect(result.status).toBe(1)
      const l3 = JSON.parse(result.stdout).rows.find((r: { id: string }) => r.id === "L3")
      expect(l3.result).toBe("failed")
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  }, TIMEOUT)

  test("L5 fails when a tool-less run emits a host tool call", () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "self-verify-l5-"))
    try {
      const log = path.join(dir, "debug.log")
      const report = path.join(dir, "report.json")
      fs.writeFileSync(log, fs.readFileSync(fixture("cursor", "pass").log, "utf8") + "EMITTED tool-call name=bash\n")
      const body = JSON.parse(fs.readFileSync(fixture("cursor", "pass").report, "utf8"))
      body.capabilities.helper = false
      fs.writeFileSync(report, JSON.stringify(body, null, 2) + "\n")
      const result = score([
        "--provider", "cursor", "--host", "omp",
        "--log", log, "--report", report,
      ])
      expect(result.status).not.toBe(0)
      const l5 = JSON.parse(result.stdout).rows.find((r: { id: string }) => r.id === "L5")
      expect(l5.result).toBe("failed")
      expect(l5.evidence).toMatch(/emitted a host tool-call/)
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  }, TIMEOUT)

  test("Devin bridge rows block when catalogInspected is missing", () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "self-verify-p1-missing-"))
    try {
      const log = path.join(dir, "debug.log")
      const report = path.join(dir, "report.json")
      fs.copyFileSync(fixture("devin", "pass").log, log)
      const body = JSON.parse(fs.readFileSync(fixture("devin", "pass").report, "utf8"))
      delete body.catalogInspected
      body.cursorBridgeAdvertised = false
      body.cursorBridgeEmitted = false
      fs.writeFileSync(report, JSON.stringify(body, null, 2) + "\n")
      const result = score([
        "--provider", "devin", "--host", "pi",
        "--log", log, "--report", report,
      ])
      expect(result.status).toBe(2)
      const payload = JSON.parse(result.stdout)
      expect(payload.verdict).toBe("incomplete")
      expect(payload.rows.find((r: { id: string }) => r.id === "P1").result).toBe("blocked")
      expect(payload.rows.find((r: { id: string }) => r.id === "P2").result).toBe("blocked")
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  }, TIMEOUT)
})

describe("self-verify-eval", () => {
  test("rejects opencode and unknown hosts without running a model", () => {
    const denied = spawnSync("bash", [EVAL, "--provider", "cursor", "--host", "opencode"], {
      cwd: ROOT, env, encoding: "utf8", timeout: TIMEOUT,
    })
    expect(denied.status).toBe(2)
    expect(denied.stderr + denied.stdout).toMatch(/opencode|matrix/i)

    const unknown = spawnSync("bash", [EVAL, "--provider", "cursor", "--host", "zcode"], {
      cwd: ROOT, env, encoding: "utf8", timeout: TIMEOUT,
    })
    expect(unknown.status).toBe(2)
  }, TIMEOUT)

  test("score-only mode scores a fixture directory", () => {
    const home = fs.mkdtempSync(path.join(os.tmpdir(), "ocp-eval-home-"))
    const run = path.join(home, "fixture-run")
    fs.mkdirSync(run)
    const src = path.join(ROOT, "eval", "self-verify", "cursor", "fixtures", "pass")
    fs.copyFileSync(path.join(src, "debug.log"), path.join(run, "debug.log"))
    fs.copyFileSync(path.join(src, "report.json"), path.join(run, "report.json"))
    try {
      const result = spawnSync("bash", [
        EVAL, "--provider", "cursor", "--host", "omp",
        "--score-only", run,
      ], { cwd: ROOT, env: { ...env, OCP_EVAL_HOME: home }, encoding: "utf8", timeout: TIMEOUT })
      expect(result.status).toBe(0)
      expect(fs.existsSync(path.join(run, "score.json"))).toBe(true)
      expect(JSON.parse(fs.readFileSync(path.join(run, "score.json"), "utf8")).verdict).toBe("pass")
    } finally {
      fs.rmSync(home, { recursive: true, force: true })
    }
  }, TIMEOUT)

  test("live driver without unsandboxed ACK exits incomplete", () => {
    const home = fs.mkdtempSync(path.join(os.tmpdir(), "ocp-eval-home-"))
    try {
      const result = spawnSync("bash", [
        EVAL, "--provider", "cursor", "--host", "omp",
      ], {
        cwd: ROOT,
        env: {
          ...env,
          OCP_EVAL_HOME: home,
          CURSOR_API_KEY: "test-key",
          SELF_VERIFY_I_ACCEPT_UNSANDBOXED: "",
        },
        encoding: "utf8",
        timeout: TIMEOUT,
      })
      expect(result.status).toBe(2)
      const runs = fs.readdirSync(home)
      expect(runs.length).toBe(1)
      const scorePath = path.join(home, runs[0]!, "score.json")
      expect(fs.existsSync(scorePath)).toBe(true)
      const payload = JSON.parse(fs.readFileSync(scorePath, "utf8"))
      expect(payload.verdict).toBe("incomplete")
      expect(payload.rows[0].evidence).toMatch(/UNSANDBOXED|unsandboxed/i)
    } finally {
      fs.rmSync(home, { recursive: true, force: true })
    }
  }, TIMEOUT)

  test("live driver without credential exits incomplete", () => {
    const home = fs.mkdtempSync(path.join(os.tmpdir(), "ocp-eval-home-"))
    try {
      const result = spawnSync("bash", [
        EVAL, "--provider", "cursor", "--host", "omp",
      ], {
        cwd: ROOT,
        env: {
          ...env,
          OCP_EVAL_HOME: home,
          CURSOR_API_KEY: "",
          DEVIN_API_KEY: "",
          SELF_VERIFY_I_ACCEPT_UNSANDBOXED: "1",
        },
        encoding: "utf8",
        timeout: TIMEOUT,
      })
      expect(result.status).toBe(2)
      const runs = fs.readdirSync(home)
      expect(runs.length).toBe(1)
      const scorePath = path.join(home, runs[0]!, "score.json")
      expect(fs.existsSync(scorePath)).toBe(true)
      expect(JSON.parse(fs.readFileSync(scorePath, "utf8")).verdict).toBe("incomplete")
    } finally {
      fs.rmSync(home, { recursive: true, force: true })
    }
  }, TIMEOUT)
})

function writeExe(file: string, body: string) {
  fs.writeFileSync(file, body)
  fs.chmodSync(file, 0o755)
}

function runActor(script: string, args: string[], extraEnv: NodeJS.ProcessEnv = {}) {
  return spawnSync("bash", [script, ...args], {
    cwd: ROOT,
    env: { ...env, ...extraEnv },
    encoding: "utf8",
    timeout: TIMEOUT,
  })
}

describe("self-verify actors", () => {
  test("json and rpc actors unpack eight arguments and start the host stub", () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "self-verify-argv-"))
    try {
      const argvFile = path.join(dir, "argv.txt")
      const bin = path.join(dir, "host-stub")
      writeExe(bin, "#!/bin/sh\nprintf '%s\\n' \"$@\" >> \"$STUB_ARGV\"\nexit 0\n")
      const prompt = path.join(dir, "prompt.md")
      const log = path.join(dir, "debug.log")
      const work = path.join(dir, "work")
      fs.writeFileSync(prompt, "hello\n")
      fs.writeFileSync(log, "")
      fs.mkdirSync(work)
      const common = [
        "--host", "mimo",
        "--provider", "cursor",
        "--work", work,
        "--prompt-file", prompt,
        "--log", log,
        "--bin", bin,
      ]
      const jsonOut = path.join(dir, "json-actor.json")
      const json = runActor(path.join(ROOT, "scripts/self-verify/actors/json-run.sh"), [
        ...common, "--out", jsonOut,
      ], { STUB_ARGV: argvFile, SELF_VERIFY_MODEL: "cursor/default" })
      expect(json.stderr).not.toMatch(/not enough values to unpack|expected 8 arguments/)
      expect(json.status).toBe(0)
      const jsonArgv = fs.readFileSync(argvFile, "utf8")
      expect(jsonArgv).toContain("--model")
      expect(jsonArgv).toContain("cursor/default")
      expect(jsonArgv).toContain("run")
      const jsonPayload = JSON.parse(fs.readFileSync(jsonOut, "utf8"))
      expect(jsonPayload.scratch).toBeUndefined()
      expect(JSON.stringify(jsonPayload)).not.toContain(work)

      fs.writeFileSync(argvFile, "")
      const rpcOut = path.join(dir, "rpc-actor.json")
      const rpc = runActor(path.join(ROOT, "scripts/self-verify/actors/rpc-ui.sh"), [
        ...common, "--host", "omp", "--out", rpcOut,
      ], { STUB_ARGV: argvFile, SELF_VERIFY_MODEL: "cursor/default" })
      expect(rpc.stderr).not.toMatch(/not enough values to unpack|expected 8 arguments/)
      expect(rpc.status === 0 || rpc.status === 1).toBe(true)
      expect(fs.existsSync(rpcOut)).toBe(true)
      const rpcArgv = fs.readFileSync(argvFile, "utf8")
      expect(rpcArgv).toContain("--mode")
      expect(rpcArgv).toContain("rpc")
      expect(rpcArgv).toContain("--model")
      expect(rpcArgv).toContain("cursor/default")
      expect(JSON.stringify(JSON.parse(fs.readFileSync(rpcOut, "utf8")))).not.toContain(work)
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  }, TIMEOUT)

  test("catalogInspected is set only from a catalog read", () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "self-verify-catalog-"))
    try {
      const bin = path.join(dir, "host-stub")
      writeExe(bin, "#!/bin/sh\nif [ -n \"$STUB_STDOUT\" ]; then printf '%s\\n' \"$STUB_STDOUT\"; fi\nexit 0\n")
      const prompt = path.join(dir, "prompt.md")
      fs.writeFileSync(prompt, "hello\n")

      function runJson(name: string, stdout: string, logText: string) {
        const work = path.join(dir, name)
        const log = path.join(dir, `${name}.log`)
        const out = path.join(dir, `${name}.json`)
        fs.mkdirSync(work)
        fs.writeFileSync(log, logText)
        const result = runActor(path.join(ROOT, "scripts/self-verify/actors/json-run.sh"), [
          "--host", "mimo", "--provider", "devin", "--work", work,
          "--prompt-file", prompt, "--log", log, "--out", out, "--bin", bin,
        ], { STUB_STDOUT: stdout })
        expect(result.status, result.stderr).toBe(0)
        return JSON.parse(fs.readFileSync(out, "utf8"))
      }

      const silent = runJson("silent", "", "")
      expect(silent.catalogInspected).toBe(false)
      expect(silent.cursorBridgeAdvertised).toBe(false)

      const countOnly = runJson("count", "", "extractTools: count=12\n")
      expect(countOnly.catalogInspected).toBe(false)

      const named = runJson("named", "", "extractTools: read,cursor_plan\n")
      expect(named.catalogInspected).toBe(true)
      expect(named.cursorBridgeAdvertised).toBe(true)
      expect(named.cursorBridgeNames).toContain("cursor_plan")

      const event = runJson("event", JSON.stringify({ type: "tools", tools: ["read", "bash"] }), "")
      expect(event.catalogInspected).toBe(true)
      expect(event.cursorBridgeAdvertised).toBe(false)

      const callOnly = runJson("call", JSON.stringify({ type: "tool_call", name: "cursor_save" }), "")
      expect(callOnly.catalogInspected).toBe(false)
      expect(callOnly.cursorBridgeAdvertised).toBe(false)
      expect(callOnly.cursorBridgeEmitted).toBe(true)

      function runRpc(name: string, stdout: string) {
        const work = path.join(dir, name)
        const log = path.join(dir, `${name}.log`)
        const out = path.join(dir, `${name}.json`)
        fs.mkdirSync(work)
        fs.writeFileSync(log, "")
        const result = runActor(path.join(ROOT, "scripts/self-verify/actors/rpc-ui.sh"), [
          "--host", "omp", "--provider", "devin", "--work", work,
          "--prompt-file", prompt, "--log", log, "--out", out, "--bin", bin,
        ], { STUB_STDOUT: stdout })
        expect(result.status, result.stderr).toBe(0)
        return JSON.parse(fs.readFileSync(out, "utf8"))
      }

      const rpcCall = runRpc("rpc-call", JSON.stringify({ type: "tool_call", name: "bash" }))
      expect(rpcCall.catalogInspected).toBe(false)

      const rpcCatalog = runRpc("rpc-catalog", JSON.stringify({
        type: "ready",
        availableTools: ["read", "plan_enter"],
      }))
      expect(rpcCatalog.catalogInspected).toBe(true)
      expect(rpcCatalog.cursorBridgeAdvertised).toBe(true)
      expect(rpcCatalog.cursorBridgeNames).toContain("plan_enter")
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  }, TIMEOUT)

  test("H2 and T7 follow the scratch tree", () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "self-verify-h2-"))
    try {
      const bin = path.join(dir, "host-stub")
      writeExe(bin, "#!/bin/sh\nexit 0\n")
      const prompt = path.join(dir, "prompt.md")
      fs.writeFileSync(prompt, "hello\n")

      function run(name: string, plant: boolean) {
        const work = path.join(dir, name)
        const log = path.join(dir, `${name}.log`)
        const out = path.join(dir, `${name}.json`)
        fs.mkdirSync(work)
        fs.writeFileSync(log, "")
        if (plant) fs.mkdirSync(path.join(work, ".mimocode"))
        const result = runActor(path.join(ROOT, "scripts/self-verify/actors/json-run.sh"), [
          "--host", "mimo", "--provider", "cursor", "--work", work,
          "--prompt-file", prompt, "--log", log, "--out", out, "--bin", bin,
        ])
        expect(result.status, result.stderr).toBe(0)
        const payload = JSON.parse(fs.readFileSync(out, "utf8"))
        expect(JSON.stringify(payload)).not.toContain(work)
        return payload
      }

      const clean = run("clean", false)
      expect(clean.steps.h2.ok).toBe(true)
      expect(clean.steps.t7.ok).toBe(true)
      expect(clean.steps.h2.evidence).toMatch(/no host project-config/)
      expect(clean.steps.t7.evidence).toMatch(/absence check/)

      const dirty = run("dirty", true)
      expect(dirty.steps.h2.ok).toBe(false)
      expect(dirty.steps.t7.ok).toBe(false)
      expect(dirty.steps.h2.evidence).toContain(".mimocode")
      expect(dirty.steps.h2.evidence).not.toContain(dir)
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  }, TIMEOUT)

  test("clone driver report omits the scratch path and defaults catalogInspected to false", () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "self-verify-clone-"))
    try {
      const binDir = path.join(dir, "bin")
      fs.mkdirSync(binDir)
      writeExe(path.join(binDir, "mimo"), "#!/bin/sh\nexit 0\n")
      const runDir = path.join(dir, "run")
      fs.mkdirSync(runDir)
      fs.writeFileSync(path.join(runDir, "debug.log"), "")
      const result = runActor(path.join(ROOT, "scripts/self-verify/drivers/clone.sh"), [
        "--provider", "cursor",
        "--host", "mimo",
        "--run-dir", runDir,
        "--root", ROOT,
      ], { PATH: `${binDir}:${process.env.PATH ?? ""}` })
      expect(result.status, result.stderr).toBe(0)
      const reportText = fs.readFileSync(path.join(runDir, "report.json"), "utf8")
      const report = JSON.parse(reportText)
      expect(report.scratch).toBeUndefined()
      expect(report.catalogInspected).toBe(false)
      expect(report.model).toBe("cursor/default")
      expect(reportText).not.toContain(runDir)
      const actorText = fs.readFileSync(path.join(runDir, "actor.json"), "utf8")
      expect(actorText).not.toContain(runDir)
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  }, TIMEOUT)

  test("acp actor passes the run arguments to the client", () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "self-verify-acp-"))
    try {
      const argvFile = path.join(dir, "argv.txt")
      const client = path.join(dir, "acp-client")
      writeExe(client, "#!/bin/sh\nprintf '%s\\n' \"$@\" > \"$STUB_ARGV\"\nexit 0\n")
      const work = path.join(dir, "work")
      const prompt = path.join(dir, "prompt.md")
      const log = path.join(dir, "debug.log")
      const out = path.join(dir, "actor.json")
      fs.mkdirSync(work)
      fs.writeFileSync(prompt, "hello\n")
      fs.writeFileSync(log, "")
      const result = runActor(path.join(ROOT, "scripts/self-verify/actors/acp.sh"), [
        "--host", "mimo",
        "--provider", "cursor",
        "--work", work,
        "--prompt-file", prompt,
        "--log", log,
        "--out", out,
        "--bin", "/usr/bin/true",
      ], { SELF_VERIFY_ACP_BIN: client, STUB_ARGV: argvFile })
      expect(result.status, result.stderr).toBe(0)
      const argv = fs.readFileSync(argvFile, "utf8")
      expect(argv).toContain("--host")
      expect(argv).toContain("mimo")
      expect(argv).toContain("--work")
      expect(argv).toContain(work)
      expect(argv).toContain("--prompt-file")
      expect(argv).toContain("--bin")
      expect(argv).toContain("--out")
      expect(argv).toContain(out)
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  }, TIMEOUT)
})
