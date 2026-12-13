import { describe, expect, test } from "bun:test"
import { spawn, spawnSync } from "node:child_process"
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

  test("L3 follows the resumed MiMo session past helper Runs and a same-group ephemeral call", () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "self-verify-main-session-"))
    try {
      const fixtureRun = fixture("cursor", "pass")
      const base = fs.readFileSync(fixtureRun.log, "utf8")
      const log = path.join(dir, "debug.log")
      const isolated = [
        "outbound Run: conversation=title conversationGroupId=title checkpointLen=0 incomingTools=1",
        ...base.split("\n").map(line => line.startsWith("outbound Run:")
          ? line + " conversationGroupId=main incomingTools=12"
          : line === "self-verify: follow-up boundary"
            ? [
              "outbound Run: conversation=ephemeral conversationGroupId=main checkpointLen=0 incomingTools=4",
              "cache diagnosis: conversation=ephemeral conversationGroupId=main continuity=cold coldReason=ephemeral",
              "self-verify: follow-up boundary main=main",
              "outbound Run: conversation=helper conversationGroupId=helper checkpointLen=0 incomingTools=8",
            ].join("\n") : line),
      ].join("\n")
      fs.writeFileSync(log, isolated)
      const args = ["--provider", "cursor", "--host", "mimo", "--log", log, "--report", fixtureRun.report]
      expect(score(args).status).toBe(0)
      fs.writeFileSync(log, isolated.replace(" main=main", ""))
      const ambiguous = score(args)
      expect(ambiguous.status).toBe(2)
      expect(JSON.parse(ambiguous.stdout).rows.find((r: { id: string }) => r.id === "L3").result).toBe("blocked")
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

  test("L3 fails when the follow-up Run has reset=true and its own warm line", () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "self-verify-l3-reset-"))
    try {
      const log = path.join(dir, "debug.log")
      const report = path.join(dir, "report.json")
      fs.writeFileSync(log, [
        "outbound Run: conversation=conv-1 checkpointLen=10 reset=false systemPromptLen=0 requestContextReused=true",
        "cache diagnosis: continuity=warm session=main",
        "self-verify: follow-up boundary",
        "outbound Run: conversation=conv-1 checkpointLen=20 reset=true systemPromptLen=0 requestContextReused=false",
        "cache diagnosis: continuity=warm session=main",
        "perModelCallCache=unavailable",
        "",
      ].join("\n"))
      fs.copyFileSync(fixture("cursor", "pass").report, report)
      const result = score([
        "--provider", "cursor", "--host", "mimo",
        "--log", log, "--report", report,
      ])
      expect(result.status).toBe(1)
      const l3 = JSON.parse(result.stdout).rows.find((r: { id: string }) => r.id === "L3")
      expect(l3.result).toBe("failed")
      expect(l3.evidence).toContain("reset=true")
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  }, TIMEOUT)

  test("L3 ignores a warm diagnosis that belongs to a later Run", () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "self-verify-l3-later-"))
    try {
      const log = path.join(dir, "debug.log")
      const report = path.join(dir, "report.json")
      fs.writeFileSync(log, [
        "outbound Run: conversation=conv-1 checkpointLen=0 reset=true systemPromptLen=1200 requestContextReused=false",
        "cache diagnosis: continuity=cold coldReason=no-checkpoint session=main",
        "self-verify: follow-up boundary",
        "outbound Run: conversation=conv-1 checkpointLen=4096 reset=false systemPromptLen=0 requestContextReused=false",
        "outbound Run: conversation=conv-1 checkpointLen=10 reset=true systemPromptLen=99 requestContextReused=false",
        "cache diagnosis: continuity=warm session=main",
        "perModelCallCache=unavailable",
        "",
      ].join("\n"))
      fs.copyFileSync(fixture("cursor", "pass").report, report)
      const result = score([
        "--provider", "cursor", "--host", "omp",
        "--log", log, "--report", report,
      ])
      expect(result.status).not.toBe(0)
      const l3 = JSON.parse(result.stdout).rows.find((r: { id: string }) => r.id === "L3")
      expect(l3.result).toBe("failed")
      expect(l3.evidence).not.toMatch(/continuity=warm/)
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  }, TIMEOUT)

  test("Devin L3 ignores a warm diagnosis that belongs to a later Run", () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "self-verify-l3-devin-later-"))
    try {
      const log = path.join(dir, "debug.log")
      const report = path.join(dir, "report.json")
      fs.writeFileSync(log, [
        "outbound Run: conversation=dev-1 checkpointLen=0 reset=true",
        "self-verify: follow-up boundary",
        "outbound Run: conversation=dev-1 checkpointLen=0 reset=true",
        "outbound Run: conversation=dev-1 checkpointLen=2048 reset=false",
        "cache diagnosis: continuity=warm prefixHash=abc123",
        "",
      ].join("\n"))
      fs.copyFileSync(fixture("devin", "pass").report, report)
      const result = score([
        "--provider", "devin", "--host", "pi",
        "--log", log, "--report", report,
      ])
      expect(result.status).not.toBe(0)
      const l3 = JSON.parse(result.stdout).rows.find((r: { id: string }) => r.id === "L3")
      expect(l3.result).toBe("failed")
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

  test("L5 fails on tool-less execution and ignores calls on ordinary Runs", () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "self-verify-l5-"))
    try {
      const log = path.join(dir, "debug.log")
      const report = path.join(dir, "report.json")
      const base = fs.readFileSync(fixture("cursor", "pass").log, "utf8")
      fs.writeFileSync(log, base + "outbound Run: incomingTools=0\nEMITTED tool-call name=bash\n")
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
      fs.writeFileSync(log, base + "outbound Run: incomingTools=1\nEMITTED tool-call name=bash\n")
      const ordinary = score(["--provider", "cursor", "--host", "omp", "--log", log, "--report", report])
      expect(JSON.parse(ordinary.stdout).rows.find((r: { id: string }) => r.id === "L5").result).toBe("skipped")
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
    const run = path.join(home, "operator's fixture-run")
    fs.mkdirSync(run)
    const src = path.join(ROOT, "eval", "self-verify", "cursor", "fixtures", "pass")
    fs.copyFileSync(path.join(src, "debug.log"), path.join(run, "debug.log"))
    fs.copyFileSync(path.join(src, "report.json"), path.join(run, "report.json"))
    try {
      const result = spawnSync("bash", [
        EVAL, "--provider", "cursor", "--host", "omp",
        "--score-only", run,
      ], { cwd: ROOT, env: { ...env, OCP_EVAL_HOME: path.join(home, "unused-cache") }, encoding: "utf8", timeout: TIMEOUT })
      expect(result.status).toBe(0)
      expect(result.stdout).toContain("SELF_VERIFY_VERDICT=pass")
      expect(fs.existsSync(path.join(home, "unused-cache"))).toBe(false)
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

async function waitFor(ready: () => boolean, ms: number) {
  const start = Date.now()
  while (Date.now() - start < ms) {
    if (ready()) return true
    await new Promise((resolve) => setTimeout(resolve, 50))
  }
  return ready()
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
      expect(jsonArgv).toContain("--dangerously-skip-permissions")
      expect(jsonArgv.split("\n")).not.toContain("--auto")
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

  test("an unadvertised tool event fails T7 and P3", () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "self-verify-t7-"))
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
          "--host", "mimo", "--provider", "cursor", "--work", work,
          "--prompt-file", prompt, "--log", log, "--out", out, "--bin", bin,
        ], { STUB_STDOUT: stdout })
        expect(result.status, result.stderr).toBe(0)
        return JSON.parse(fs.readFileSync(out, "utf8"))
      }

      const guessed = runJson(
        "guessed",
        JSON.stringify({ type: "tool_use", name: "not_a_host_tool" }),
        "",
      )
      expect(guessed.tools.seen).toContain("not_a_host_tool")
      expect(guessed.steps.t7.blocked).toBe(true)
      expect(guessed.steps.p3.blocked).toBe(true)

      const advertised = runJson(
        "advertised",
        JSON.stringify({ type: "tool_use", part: { type: "tool", tool: "bash" } }),
        "extractTools: 21 incoming → 21 advertised tools=abc [bash,read,write]\n",
      )
      expect(advertised.steps.t7.skipped).toBe(true)
      expect(advertised.steps.p3.ok).toBe(true)

      const outside = runJson(
        "outside",
        JSON.stringify({ type: "tool_use", name: "not_a_host_tool" }),
        "extractTools: read,bash\n",
      )
      expect(outside.steps.t7.ok).toBe(false)
      expect(outside.steps.p3.ok).toBe(false)
      expect(outside.steps.t7.evidence).toContain("not_a_host_tool")

      const rpcWork = path.join(dir, "rpc")
      const rpcLog = path.join(dir, "rpc.log")
      const rpcOut = path.join(dir, "rpc.json")
      fs.mkdirSync(rpcWork)
      fs.writeFileSync(rpcLog, "")
      const rpc = runActor(path.join(ROOT, "scripts/self-verify/actors/rpc-ui.sh"), [
        "--host", "omp", "--provider", "cursor", "--work", rpcWork,
        "--prompt-file", prompt, "--log", rpcLog, "--out", rpcOut, "--bin", bin,
      ], { STUB_STDOUT: JSON.stringify({ type: "tool_call", name: "not_a_host_tool" }) })
      expect(rpc.status, rpc.stderr).toBe(0)
      const rpcPayload = JSON.parse(fs.readFileSync(rpcOut, "utf8"))
      expect(rpcPayload.tools.seen).toContain("not_a_host_tool")
      expect(rpcPayload.steps.t7.blocked).toBe(true)
      expect(rpcPayload.steps.p3.blocked).toBe(true)
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  }, TIMEOUT)

  test("a MiMo actor event joined to an advertised task call passes T7 and P3", () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "self-verify-actor-join-"))
    try {
      const bin = path.join(dir, "host-stub")
      writeExe(bin, "#!/bin/sh\nif [ -n \"$STUB_STDOUT\" ]; then printf '%s\\n' \"$STUB_STDOUT\"; fi\nexit 0\n")
      const prompt = path.join(dir, "prompt.md")
      fs.writeFileSync(prompt, "hello\n")
      const catalog = "extractTools: 4 incoming → 4 advertised tools=abc [bash,read,task,write]\n"
      const callId = "cursor_sess_4"

      function runJson(name: string, event: unknown, logText: string) {
        const work = path.join(dir, name)
        const log = path.join(dir, `${name}.log`)
        const out = path.join(dir, `${name}.json`)
        fs.mkdirSync(work)
        fs.writeFileSync(log, logText)
        const result = runActor(path.join(ROOT, "scripts/self-verify/actors/json-run.sh"), [
          "--host", "mimo", "--provider", "cursor", "--work", work,
          "--prompt-file", prompt, "--log", log, "--out", out, "--bin", bin,
        ], { STUB_STDOUT: JSON.stringify(event) })
        expect(result.status, result.stderr).toBe(0)
        return JSON.parse(fs.readFileSync(out, "utf8"))
      }

      const joined = runJson(
        "joined",
        { type: "tool_use", part: { type: "tool", tool: "actor", callID: callId } },
        catalog + `exec: EMITTED tool-call toolCallId=${callId} toolName=task inputLen=11\n`,
      )
      expect(joined.tools.seen).toContain("actor")
      expect(joined.steps.t7.skipped).toBe(true)
      expect(joined.steps.t7.evidence).not.toContain("actor")
      expect(joined.steps.p3.ok).toBe(true)
      expect(joined.steps.p3.evidence).not.toContain("actor")

      // part.id is the part's own id. An explicit callID that does not match
      // must not join a different EMITTED call through that field.
      const unmatched = runJson(
        "unmatched",
        {
          type: "tool_use",
          part: { type: "tool", id: "cursor_other_1", tool: "bash", callID: "cursor_sess_missing" },
        },
        catalog + "exec: EMITTED tool-call toolCallId=cursor_other_1 toolName=not_a_host_tool inputLen=2\n",
      )
      expect(unmatched.steps.t7.skipped).toBe(true)
      expect(unmatched.steps.p3.ok).toBe(true)
      expect(unmatched.steps.t7.evidence).not.toContain("not_a_host_tool")

      const rpcWork = path.join(dir, "rpc")
      const rpcLog = path.join(dir, "rpc.log")
      const rpcOut = path.join(dir, "rpc.json")
      fs.mkdirSync(rpcWork)
      fs.writeFileSync(
        rpcLog,
        catalog + `exec: EMITTED tool-call toolCallId=${callId} toolName=task inputLen=11\n`,
      )
      const rpc = runActor(path.join(ROOT, "scripts/self-verify/actors/rpc-ui.sh"), [
        "--host", "omp", "--provider", "cursor", "--work", rpcWork,
        "--prompt-file", prompt, "--log", rpcLog, "--out", rpcOut, "--bin", bin,
      ], {
        STUB_STDOUT: [
          JSON.stringify({ type: "ready", availableTools: ["bash", "read", "task", "write"] }),
          JSON.stringify({ type: "tool_call", name: "actor", callID: callId }),
        ].join("\n"),
      })
      expect(rpc.status, rpc.stderr).toBe(0)
      const rpcPayload = JSON.parse(fs.readFileSync(rpcOut, "utf8"))
      expect(rpcPayload.tools.seen).toContain("actor")
      expect(rpcPayload.steps.t7.skipped).toBe(true)
      expect(rpcPayload.steps.t7.evidence).not.toContain("actor")
      expect(rpcPayload.steps.p3.ok).toBe(true)
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  }, TIMEOUT)

  test("an emitted tool name that was not advertised still fails T7 and P3", () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "self-verify-emitted-name-"))
    try {
      const bin = path.join(dir, "host-stub")
      writeExe(bin, "#!/bin/sh\nif [ -n \"$STUB_STDOUT\" ]; then printf '%s\\n' \"$STUB_STDOUT\"; fi\nexit 0\n")
      const prompt = path.join(dir, "prompt.md")
      fs.writeFileSync(prompt, "hello\n")
      const catalog = "extractTools: 3 incoming → 3 advertised tools=abc [bash,read,task]\n"
      const callId = "cursor_sess_9"

      const work = path.join(dir, "emitted")
      const log = path.join(dir, "emitted.log")
      const out = path.join(dir, "emitted.json")
      fs.mkdirSync(work)
      fs.writeFileSync(
        log,
        catalog + `exec: EMITTED tool-call toolCallId=${callId} toolName=not_a_host_tool inputLen=4\n`,
      )
      const result = runActor(path.join(ROOT, "scripts/self-verify/actors/json-run.sh"), [
        "--host", "mimo", "--provider", "cursor", "--work", work,
        "--prompt-file", prompt, "--log", log, "--out", out, "--bin", bin,
      ], {
        STUB_STDOUT: JSON.stringify({
          type: "tool_use",
          part: { type: "tool", tool: "actor", callID: callId },
        }),
      })
      expect(result.status, result.stderr).toBe(0)
      const payload = JSON.parse(fs.readFileSync(out, "utf8"))
      expect(payload.steps.t7.ok).toBe(false)
      expect(payload.steps.t7.evidence).toContain("not_a_host_tool")
      expect(payload.steps.t7.evidence).not.toContain("actor")
      expect(payload.steps.p3.ok).toBe(false)
      expect(payload.steps.p3.evidence).toContain("not_a_host_tool")

      const fallbackWork = path.join(dir, "fallback")
      const fallbackLog = path.join(dir, "fallback.log")
      const fallbackOut = path.join(dir, "fallback.json")
      fs.mkdirSync(fallbackWork)
      fs.writeFileSync(fallbackLog, catalog)
      const fallback = runActor(path.join(ROOT, "scripts/self-verify/actors/json-run.sh"), [
        "--host", "mimo", "--provider", "cursor", "--work", fallbackWork,
        "--prompt-file", prompt, "--log", fallbackLog, "--out", fallbackOut, "--bin", bin,
      ], {
        STUB_STDOUT: JSON.stringify({
          type: "tool_use",
          part: { type: "tool", tool: "actor", callID: "cursor_sess_missing" },
        }),
      })
      expect(fallback.status, fallback.stderr).toBe(0)
      const fallbackPayload = JSON.parse(fs.readFileSync(fallbackOut, "utf8"))
      expect(fallbackPayload.steps.t7.ok).toBe(false)
      expect(fallbackPayload.steps.t7.evidence).toContain("actor")
      expect(fallbackPayload.steps.p3.ok).toBe(false)

      const rpcWork = path.join(dir, "rpc")
      const rpcLog = path.join(dir, "rpc.log")
      const rpcOut = path.join(dir, "rpc.json")
      fs.mkdirSync(rpcWork)
      fs.writeFileSync(
        rpcLog,
        `exec: EMITTED tool-call toolCallId=${callId} toolName=not_a_host_tool inputLen=4\n`,
      )
      const rpc = runActor(path.join(ROOT, "scripts/self-verify/actors/rpc-ui.sh"), [
        "--host", "omp", "--provider", "cursor", "--work", rpcWork,
        "--prompt-file", prompt, "--log", rpcLog, "--out", rpcOut, "--bin", bin,
      ], {
        STUB_STDOUT: [
          JSON.stringify({ type: "ready", availableTools: ["bash", "read", "task"] }),
          JSON.stringify({ type: "tool_call", name: "actor", callID: callId }),
        ].join("\n"),
      })
      expect(rpc.status, rpc.stderr).toBe(0)
      const rpcPayload = JSON.parse(fs.readFileSync(rpcOut, "utf8"))
      expect(rpcPayload.steps.t7.ok).toBe(false)
      expect(rpcPayload.steps.t7.evidence).toContain("not_a_host_tool")
      expect(rpcPayload.steps.t7.evidence).not.toContain("actor")
      expect(rpcPayload.steps.p3.ok).toBe(false)
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  }, TIMEOUT)

  test("H2 ignores the host startup directory and does not assign it to T7", () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "self-verify-h2-"))
    try {
      const bin = path.join(dir, "host-stub")
      writeExe(bin, "#!/bin/sh\nexit 0\n")
      const prompt = path.join(dir, "prompt.md")
      fs.writeFileSync(prompt, "hello\n")

      function runJson(name: string, plant: "none" | "startup" | "plans") {
        const work = path.join(dir, name)
        const log = path.join(dir, `${name}.log`)
        const out = path.join(dir, `${name}.json`)
        fs.mkdirSync(work)
        fs.writeFileSync(log, "")
        if (plant !== "none") {
          const startup = path.join(work, ".mimocode")
          fs.mkdirSync(startup)
          fs.writeFileSync(path.join(startup, ".gitignore"), "*\n")
          fs.writeFileSync(path.join(startup, ".cron-lock"), "")
          if (plant === "plans") {
            fs.mkdirSync(path.join(startup, "plans"))
            fs.writeFileSync(path.join(startup, "plans", "plan.md"), "# plan\n")
          }
        }
        const result = runActor(path.join(ROOT, "scripts/self-verify/actors/json-run.sh"), [
          "--host", "mimo", "--provider", "cursor", "--work", work,
          "--prompt-file", prompt, "--log", log, "--out", out, "--bin", bin,
        ])
        expect(result.status, result.stderr).toBe(0)
        const payload = JSON.parse(fs.readFileSync(out, "utf8"))
        expect(JSON.stringify(payload)).not.toContain(work)
        return payload
      }

      const startup = runJson("startup", "startup")
      expect(startup.steps.h2.ok).toBe(true)
      expect(startup.steps.h2.evidence).toMatch(/no plan-tool/)
      expect(startup.steps.t7.blocked).toBe(true)
      expect(startup.steps.t7.ok).toBeUndefined()

      const planned = runJson("plans", "plans")
      expect(planned.steps.h2.ok).toBe(false)
      expect(planned.steps.h2.evidence).toContain(".mimocode/plans")
      expect(planned.steps.h2.evidence).not.toContain(dir)
      expect(planned.steps.t7.blocked).toBe(true)
      expect(planned.steps.t7.evidence ?? "").not.toContain(".mimocode")

      const rpcWork = path.join(dir, "rpc-plans")
      const rpcLog = path.join(dir, "rpc-plans.log")
      const rpcOut = path.join(dir, "rpc-plans.json")
      fs.mkdirSync(path.join(rpcWork, ".mimocode", "plans"), { recursive: true })
      fs.writeFileSync(path.join(rpcWork, ".mimocode", ".gitignore"), "*\n")
      fs.writeFileSync(path.join(rpcWork, ".mimocode", ".cron-lock"), "")
      fs.writeFileSync(path.join(rpcWork, ".mimocode", "plans", "plan.md"), "# plan\n")
      fs.writeFileSync(rpcLog, "")
      writeExe(bin, "#!/bin/sh\nprintf '%s\\n' '{\"type\":\"ready\"}'\nexit 0\n")
      const rpc = runActor(path.join(ROOT, "scripts/self-verify/actors/rpc-ui.sh"), [
        "--host", "mimo", "--provider", "cursor", "--work", rpcWork,
        "--prompt-file", prompt, "--log", rpcLog, "--out", rpcOut, "--bin", bin,
      ])
      expect(rpc.status, rpc.stderr).toBe(0)
      const rpcPayload = JSON.parse(fs.readFileSync(rpcOut, "utf8"))
      expect(rpcPayload.steps.h2.ok).toBe(false)
      expect(rpcPayload.steps.h2.evidence).toContain(".mimocode/plans")
      expect(rpcPayload.steps.h2.evidence).not.toContain(rpcWork)
      expect(rpcPayload.steps.t7.blocked).toBe(true)
      expect(rpcPayload.steps.t7.evidence ?? "").not.toContain(".mimocode")
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  }, TIMEOUT)

  test("clone driver report omits the scratch path and defaults catalogInspected to false", () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "self-verify-clone-"))
    try {
      const binDir = path.join(dir, "bin")
      fs.mkdirSync(binDir)
      writeExe(path.join(binDir, "mimo"), "#!/bin/sh\nprintf '%s\\n' '{\"type\":\"text\"}'\n")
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

  test("clone driver keeps the JSON lane's reason when no ACP client exists", () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "self-verify-clone-reason-"))
    try {
      const binDir = path.join(dir, "bin")
      fs.mkdirSync(binDir)
      writeExe(path.join(binDir, "mimo"), "#!/bin/sh\nexit 0\n")
      const runDir = path.join(dir, "run")
      fs.mkdirSync(runDir)
      fs.writeFileSync(path.join(runDir, "debug.log"), "")
      const result = runActor(path.join(ROOT, "scripts/self-verify/drivers/clone.sh"), [
        "--provider", "cursor", "--host", "mimo", "--run-dir", runDir, "--root", ROOT,
      ], { PATH: `${binDir}:${process.env.PATH ?? ""}`, SELF_VERIFY_ACP_BIN: "" })
      expect(result.status, result.stderr).toBe(0)
      const report = JSON.parse(fs.readFileSync(path.join(runDir, "report.json"), "utf8"))
      expect(report.incomplete).toBe(true)
      expect(report.incompleteReason).toContain("mimo run exited 0 with empty JSON events")
      expect(report.incompleteReason).not.toContain(dir)
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  }, TIMEOUT)

  test("an advertised image tool no longer blocks H3; actors check the staged target", () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "self-verify-h3-"))
    try {
      const bin = path.join(dir, "host-stub")
      writeExe(bin, "#!/bin/sh\necho hi > hello.txt\nif [ -n \"$STUB_STDOUT\" ]; then printf '%s\\n' \"$STUB_STDOUT\"; fi\nexit 0\n")
      const prompt = path.join(dir, "prompt.md")
      fs.writeFileSync(prompt, "hello\n")
      const catalog = "extractTools: 3 incoming → 3 advertised tools=abc [cursor_image_save,read,write]\n"
      const event = JSON.stringify({ type: "tool_use", part: { type: "tool", tool: "write", callID: "c1" } })
      const assets = path.join(dir, "project folder", "assets")
      fs.mkdirSync(assets, { recursive: true })
      const image = path.join(assets, "tiny.png")
      fs.writeFileSync(image, "png!")
      const staged = (target: string) =>
        `exec: binary write STAGED toolCallId=cursor_s_1 requested=${JSON.stringify(target)} ` +
        `target=${JSON.stringify(target)} bytes=4 kind=generated callId=g1\n`

      function runJson(name: string, logText: string) {
        const work = path.join(dir, name)
        const log = path.join(dir, `${name}.log`)
        const out = path.join(dir, `${name}.json`)
        fs.mkdirSync(work, { recursive: true })
        fs.writeFileSync(log, logText)
        const result = runActor(path.join(ROOT, "scripts/self-verify/actors/json-run.sh"), [
          "--host", "kilo", "--provider", "cursor", "--work", work,
          "--prompt-file", prompt, "--log", log, "--out", out, "--bin", bin,
        ], { STUB_STDOUT: event })
        expect(result.status, result.stderr).toBe(0)
        const text = fs.readFileSync(out, "utf8")
        expect(text).not.toContain(dir)
        return { work, payload: JSON.parse(text) }
      }

      const unused = runJson("unused", catalog)
      expect(unused.payload.capabilities.imageSave).toBe(true)
      expect(unused.payload.steps.h3.ok).toBe(true)
      expect(unused.payload.steps.h3.blocked).toBeUndefined()

      const saved = runJson("saved", catalog + staged(image))
      expect(saved.payload.steps.h3.ok).toBe(true)
      expect(saved.payload.imageTargetExists).toBe(true)
      expect(saved.payload.imageTargetSize).toBe(4)

      const missing = runJson("missing", catalog + staged(path.join(assets, "gone.png")))
      expect(missing.payload.steps.h3.ok).toBe(false)
      expect(missing.payload.steps.h3.evidence).toContain("missing or empty")

      const inScratch = path.join(dir, "scratch-image")
      fs.mkdirSync(inScratch)
      fs.writeFileSync(path.join(inScratch, "tiny.png"), "png!")
      const scratchSave = runJson("scratch-image", catalog + staged(path.join(inScratch, "tiny.png")))
      expect(scratchSave.payload.steps.h3.ok).toBe(false)
      expect(scratchSave.payload.steps.h3.evidence).toContain("under the scratch dir")

      // The retained log keeps only target equality, so the scorer must take
      // the actor's on-disk failure even though the STAGED line looks valid.
      const retainedLog = path.join(dir, "retained.log")
      const rawLog = path.join(dir, "raw.log")
      fs.writeFileSync(rawLog, fs.readFileSync(fixture("cursor", "pass").log, "utf8")
        .replace(/^binary write STAGED.*\n/m, "") + staged(path.join(inScratch, "tiny.png")))
      const retain = spawnSync("python3", [path.join(ROOT, "scripts/self-verify/retain-evidence.py"), rawLog, retainedLog], {
        cwd: ROOT, env, encoding: "utf8", timeout: TIMEOUT,
      })
      expect(retain.status, retain.stderr).toBe(0)
      const retained = fs.readFileSync(retainedLog, "utf8")
      expect(retained).toContain("binary write STAGED requested=image-target target=image-target")
      expect(retained).not.toContain(dir)
      const report = JSON.parse(fs.readFileSync(fixture("cursor", "pass").report, "utf8"))
      report.steps.h3 = scratchSave.payload.steps.h3
      const reportPath = path.join(dir, "report.json")
      fs.writeFileSync(reportPath, JSON.stringify(report))
      const scored = score(["--provider", "cursor", "--host", "kilo", "--log", retainedLog, "--report", reportPath])
      expect(scored.status).toBe(1)
      const h3 = JSON.parse(scored.stdout).rows.find((row: { id: string }) => row.id === "H3")
      expect(h3.result).toBe("failed")

      const rpcWork = path.join(dir, "rpc")
      const rpcLog = path.join(dir, "rpc.log")
      const rpcOut = path.join(dir, "rpc.json")
      fs.mkdirSync(rpcWork)
      fs.writeFileSync(rpcLog, catalog + staged(image))
      const rpc = runActor(path.join(ROOT, "scripts/self-verify/actors/rpc-ui.sh"), [
        "--host", "omp", "--provider", "cursor", "--work", rpcWork,
        "--prompt-file", prompt, "--log", rpcLog, "--out", rpcOut, "--bin", bin,
      ], { STUB_STDOUT: JSON.stringify({ type: "tool_call", name: "write", callID: "c1" }) })
      expect(rpc.status, rpc.stderr).toBe(0)
      const rpcPayload = JSON.parse(fs.readFileSync(rpcOut, "utf8"))
      expect(rpcPayload.steps.h3.ok).toBe(true)
      expect(rpcPayload.imageTargetExists).toBe(true)
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  }, TIMEOUT)

  test("json-run uses the approval flag that host's CLI accepts", () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "self-verify-approve-"))
    try {
      const bin = path.join(dir, "host-stub")
      const argvFile = path.join(dir, "argv.txt")
      writeExe(bin, "#!/bin/sh\nprintf '%s\\n' \"$@\" >> \"$STUB_ARGV\"\nexit 0\n")
      const prompt = path.join(dir, "prompt.md")
      fs.writeFileSync(prompt, "hello\n")

      function flagsFor(host: string) {
        const work = path.join(dir, host)
        const log = path.join(dir, `${host}.log`)
        const out = path.join(dir, `${host}.json`)
        fs.mkdirSync(work)
        fs.writeFileSync(log, "")
        fs.writeFileSync(argvFile, "")
        const result = runActor(path.join(ROOT, "scripts/self-verify/actors/json-run.sh"), [
          "--host", host, "--provider", "cursor", "--work", work,
          "--prompt-file", prompt, "--log", log, "--out", out, "--bin", bin,
        ], { STUB_ARGV: argvFile })
        expect(result.status, result.stderr).toBe(0)
        return fs.readFileSync(argvFile, "utf8").split("\n")
      }

      const mimo = flagsFor("mimo")
      expect(mimo).toContain("--dangerously-skip-permissions")
      expect(mimo).not.toContain("--auto")
      const kilo = flagsFor("kilo")
      expect(kilo).toContain("--auto")
      expect(kilo).not.toContain("--dangerously-skip-permissions")
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  }, TIMEOUT)

  test("json-run kills the host process group when the actor is signalled", async () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "self-verify-kill-"))
    const pidFile = path.join(dir, "pid")
    const signalFile = path.join(dir, "signalled")
    try {
      const bin = path.join(dir, "host-stub")
      writeExe(bin, "#!/bin/sh\ntrap 'echo term > \"$STUB_SIGNAL\"; exit 0' TERM INT HUP\necho $$ > \"$STUB_PID\"\nsleep 60\n")
      const prompt = path.join(dir, "prompt.md")
      const log = path.join(dir, "debug.log")
      const work = path.join(dir, "work")
      const out = path.join(dir, "actor.json")
      fs.writeFileSync(prompt, "hello\n")
      fs.writeFileSync(log, "")
      fs.mkdirSync(work)
      const child = spawn("bash", [
        path.join(ROOT, "scripts/self-verify/actors/json-run.sh"),
        "--host", "mimo", "--provider", "cursor", "--work", work,
        "--prompt-file", prompt, "--log", log, "--out", out, "--bin", bin,
      ], {
        cwd: ROOT,
        env: { ...env, STUB_PID: pidFile, STUB_SIGNAL: signalFile, SELF_VERIFY_RUN_TIMEOUT: "20" },
      })
      let stderr = ""
      child.stderr?.on("data", (chunk) => { stderr += String(chunk) })
      const started = await waitFor(() => fs.existsSync(pidFile), 10_000)
      expect(started, stderr).toBe(true)
      child.kill("SIGTERM")
      const exitCode = await new Promise<number | null>((resolve) => {
        if (child.exitCode !== null) resolve(child.exitCode)
        else child.once("exit", (code) => resolve(code))
      })
      const signalled = await waitFor(() => fs.existsSync(signalFile), 10_000)
      expect(signalled, `exit=${exitCode} stderr=${stderr}`).toBe(true)
      const pid = Number(fs.readFileSync(pidFile, "utf8").trim())
      expect(Number.isInteger(pid)).toBe(true)
      const alive = spawnSync("kill", ["-0", String(pid)])
      expect(alive.status).not.toBe(0)
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  }, TIMEOUT)

  test("rpc confirm is a plan review only for a plan or mode dialog", () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "self-verify-plan-"))
    try {
      const bin = path.join(dir, "host-stub")
      const resp = path.join(dir, "resp.txt")
      writeExe(bin, `#!/bin/sh
IFS= read -r _prompt
printf '%s\\n' "$STUB_EVENTS"
while IFS= read -r line; do
  printf '%s\\n' "$line" >> "$STUB_RESP"
  count=$(wc -l < "$STUB_RESP")
  if [ "$count" -ge "$STUB_EXPECT" ]; then
    exit 0
  fi
done
exit 0
`)
      const prompt = path.join(dir, "prompt.md")
      fs.writeFileSync(prompt, "hello\n")

      function run(name: string, events: string, expectLines: number) {
        const work = path.join(dir, name)
        const log = path.join(dir, `${name}.log`)
        const out = path.join(dir, `${name}.json`)
        fs.mkdirSync(work)
        fs.writeFileSync(log, "")
        fs.writeFileSync(resp, "")
        const result = runActor(path.join(ROOT, "scripts/self-verify/actors/rpc-ui.sh"), [
          "--host", "omp", "--provider", "cursor", "--work", work,
          "--prompt-file", prompt, "--log", log, "--out", out, "--bin", bin,
        ], { STUB_EVENTS: events, STUB_RESP: resp, STUB_EXPECT: String(expectLines) })
        expect(result.status, result.stderr).toBe(0)
        return {
          payload: JSON.parse(fs.readFileSync(out, "utf8")),
          responses: fs.readFileSync(resp, "utf8").trim().split("\n").filter(Boolean).map((line) => JSON.parse(line)),
        }
      }

      const ordinary = run(
        "ordinary",
        JSON.stringify({ type: "extension_ui_request", id: "c1", method: "confirm", title: "Delete the scratch file?" }),
        1,
      )
      expect(ordinary.payload.actor.plan).toEqual([])
      expect(ordinary.payload.steps.p1.skipped).toBe(true)
      expect(ordinary.responses[0].confirmed).toBe(false)

      const plan = run(
        "plan",
        [
          JSON.stringify({ type: "extension_ui_request", id: "p1", method: "confirm", title: "Switch mode?" }),
          JSON.stringify({ type: "extension_ui_request", id: "p2", method: "confirm", title: "Leave plan mode?" }),
        ].join("\n"),
        2,
      )
      expect(plan.payload.actor.plan).toEqual([{ outcome: "approved" }, { outcome: "declined" }])
      expect(plan.responses.map((item: { confirmed: boolean }) => item.confirmed)).toEqual([true, false])
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  }, TIMEOUT)

  test("rpc schema row does not pass when the actor stops the host", () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "self-verify-t2-"))
    try {
      const prompt = path.join(dir, "prompt.md")
      fs.writeFileSync(prompt, "hello\n")

      function run(name: string, body: string) {
        const bin = path.join(dir, `${name}-stub`)
        const work = path.join(dir, name)
        const log = path.join(dir, `${name}.log`)
        const out = path.join(dir, `${name}.json`)
        writeExe(bin, body)
        fs.mkdirSync(work)
        fs.writeFileSync(log, "events\n")
        const result = runActor(path.join(ROOT, "scripts/self-verify/actors/rpc-ui.sh"), [
          "--host", "omp", "--provider", "cursor", "--work", work,
          "--prompt-file", prompt, "--log", log, "--out", out, "--bin", bin,
        ], { SELF_VERIFY_RPC_TIMEOUT: "1" })
        expect(result.status, result.stderr).toBe(0)
        return JSON.parse(fs.readFileSync(out, "utf8"))
      }

      const clean = run("clean", "#!/bin/sh\nprintf '%s\\n' '{\"type\":\"agent_end\"}'\nexit 0\n")
      expect(clean.steps.t2.blocked).toBe(true)

      const killed = run("killed", "#!/bin/sh\nprintf '%s\\n' '{\"type\":\"agent_end\"}'\nsleep 30\n")
      expect(killed.steps.t2.ok).toBeUndefined()
      expect(killed.steps.t2.blocked).toBe(true)
      expect(killed.steps.t2.evidence).toMatch(/schema exercise incomplete/)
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

describe("self-verify run boundaries", () => {
  test("RPC waits for both settled turns and records stock tool execution events", () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "self-verify-rpc-turns-"))
    try {
      const bin = path.join(dir, "host")
      writeExe(bin, `#!/usr/bin/env python3
import json, os, select, sys
from pathlib import Path

def emit(**event):
    print(json.dumps(event), flush=True)

host = os.environ["STUB_HOST"]
for index in range(2):
    request = json.loads(sys.stdin.readline())
    assert request["message"] == ("initial exercise" if index == 0 else "continue")
    emit(type="agent_end")
    assert not select.select([sys.stdin], [], [], 0.1)[0], "follow-up arrived before settlement"
    emit(type="tool_execution_start", toolName="write", toolCallId="call-stub")
    emit(type="tool_execution_end", toolName="write", toolCallId="call-stub", isError=False)
    Path("hello.txt").write_text("hello")
    if host == "omp":
        emit(type="prompt_result", id=request["id"], status="completed", agentInvoked=True, sessionSettled=False)
        assert not select.select([sys.stdin], [], [], 0.1)[0], "follow-up arrived before session_settled"
        emit(type="session_settled")
    else:
        emit(type="agent_settled", aborted=False)
sys.stdin.read()
`)
      const prompt = path.join(dir, "prompt")
      fs.writeFileSync(prompt, "initial exercise")
      for (const host of ["pi", "omp"]) {
        const work = path.join(dir, host)
        fs.mkdirSync(work)
        const log = path.join(work, "debug.log")
        const out = path.join(work, "actor.json")
        fs.writeFileSync(log, "extractTools: 1 incoming → 1 advertised [write]\n")
        const result = runActor(path.join(ROOT, "scripts/self-verify/actors/rpc-ui.sh"), [
          "--host", host, "--provider", "cursor", "--work", work, "--prompt-file", prompt,
          "--log", log, "--out", out, "--bin", bin,
        ], { STUB_HOST: host, SELF_VERIFY_RPC_TIMEOUT: "5" })
        expect(result.status, result.stderr).toBe(0)
        const actor = JSON.parse(fs.readFileSync(out, "utf8"))
        expect(actor.followUp.delivered).toBe(true)
        expect(actor.tools.seen).toContain("write")
        expect(actor.steps.t2.evidence).toContain("completed turns=2")
        expect(actor.steps.t2.ok).toBe(true)
        expect(actor.steps.p3.ok).toBe(true)
        expect(fs.readFileSync(log, "utf8")).toContain("self-verify: follow-up boundary")
      }
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  }, TIMEOUT)

  test("Pi settlement does not hide the final assistant's error", () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "self-verify-pi-error-"))
    try {
      const bin = path.join(dir, "pi-stub")
      writeExe(bin, `#!/bin/sh
IFS= read -r prompt
printf '%s\\n' '{"type":"message_end","message":{"role":"assistant","stopReason":"error","errorMessage":"fixture error"}}'
printf '%s\\n' '{"type":"agent_settled","aborted":false}'
cat >/dev/null
`)
      const prompt = path.join(dir, "prompt")
      const log = path.join(dir, "debug.log")
      const out = path.join(dir, "actor.json")
      fs.writeFileSync(prompt, "probe")
      fs.writeFileSync(log, "")
      const result = runActor(path.join(ROOT, "scripts/self-verify/actors/rpc-ui.sh"), [
        "--host", "pi", "--provider", "cursor", "--work", dir, "--prompt-file", prompt,
        "--log", log, "--out", out, "--bin", bin,
      ], { SELF_VERIFY_RPC_TIMEOUT: "5" })
      expect(result.status, result.stderr).toBe(0)
      const actor = JSON.parse(fs.readFileSync(out, "utf8"))
      expect(actor.followUp.delivered).toBe(false)
      expect(actor.steps.t2.ok).toBe(false)
      expect(actor.steps.t2.evidence).toContain("prompt failed=True")
      expect(fs.readFileSync(out, "utf8")).not.toContain("fixture error")
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  }, TIMEOUT)

  test("DSH runner receives the prompt and log and leaves only projected evidence", () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "self-verify-dsh-"))
    try {
      const runner = path.join(dir, "runner")
      writeExe(runner, `#!/usr/bin/env bash
set -eu
while [[ $# -gt 0 ]]; do
  case "$1" in
    --prompt-file) prompt="$2" ;;
    --log) log="$2" ;;
    --out) out="$2" ;;
  esac
  shift 2
done
grep -q 'Embedded agent checklist' "$prompt"
test "$log" = "$DEVIN_PROVIDER_DEBUG_FILE"
printf '%s\n' 'outbound Run: cascadeIdHash=fixture-cascade tools=2' 'cache diagnosis: continuity=cold cascadeIdHash=fixture-cascade prefixHash=aa' >"$log.1"
printf '%s\n' "debug: enabled file=$log" 'unstructured diagnostic fixture-private-data' 'self-verify: follow-up boundary' 'outbound Run: cascadeIdHash=fixture-cascade tools=2' 'cache diagnosis: continuity=warm cascadeIdHash=fixture-cascade prefixHash=aa' >"$log"
cp "$STUB_REPORT" "$out"
`)
      const home = path.join(dir, "runs")
      const result = spawnSync("bash", [EVAL, "--provider", "devin", "--host", "dsh"], {
        cwd: ROOT,
        env: {
          ...env, OCP_EVAL_HOME: home, DSH_CLI_BIN: "/usr/bin/true", SELF_VERIFY_DSH_HEADLESS: runner,
          SELF_VERIFY_I_ACCEPT_UNSANDBOXED: "1", DEVIN_API_KEY: "test-key", STUB_REPORT: fixture("devin", "pass").report,
        },
        encoding: "utf8", timeout: TIMEOUT,
      })
      expect(result.error).toBeUndefined()
      const run = path.join(home, fs.readdirSync(home)[0]!)
      expect(fs.readdirSync(run).sort()).toEqual(["debug.log", "report.json", "score.json"])
      const retained = fs.readFileSync(path.join(run, "debug.log"), "utf8")
      expect(retained).not.toContain(dir)
      expect(retained).not.toContain("fixture-cascade")
      expect(retained).not.toContain("fixture-private-data")
      expect(retained).toContain("cascadeIdHash=run-1")
      const payload = JSON.parse(fs.readFileSync(path.join(run, "score.json"), "utf8"))
      expect(payload.rows.find((row: { id: string }) => row.id === "L3").result).toBe("passed")
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  }, TIMEOUT)

  test("an invalid score-only report replaces the previous result with incomplete", () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "self-verify-invalid-"))
    try {
      const args = [EVAL, "--provider", "cursor", "--host", "omp", "--score-only", dir]
      fs.copyFileSync(fixture("cursor", "pass").log, path.join(dir, "debug.log"))
      fs.copyFileSync(fixture("cursor", "pass").report, path.join(dir, "report.json"))
      expect(spawnSync("bash", args, { cwd: ROOT, env, timeout: TIMEOUT }).status).toBe(0)
      fs.writeFileSync(path.join(dir, "report.json"), "{")
      const bad = spawnSync("bash", args, { cwd: ROOT, env, encoding: "utf8", timeout: TIMEOUT })
      expect(bad.status).toBe(2)
      expect(bad.stdout).toContain("SELF_VERIFY_VERDICT=incomplete")
      expect(JSON.parse(fs.readFileSync(path.join(dir, "score.json"), "utf8")).verdict).toBe("incomplete")
    } finally {
      fs.rmSync(dir, { recursive: true, force: true })
    }
  }, TIMEOUT)
})

test("cancelling the eval entrypoint reaps its host before deleting the scratch directory", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "self-verify-cancel-eval-"))
  try {
    const host = path.join(dir, "mimo")
    const marker = path.join(dir, "host-ready")
    const finished = path.join(dir, "host-stopped")
    writeExe(host, `#!/usr/bin/env python3
import os, signal, sys, time
from pathlib import Path

def stop(*_):
    Path(os.environ["STUB_STOPPED"]).write_text(str(Path("hello.txt").exists()))
    sys.exit(0)

signal.signal(signal.SIGTERM, stop)
Path("hello.txt").write_text("hello")
Path(os.environ["STUB_READY"]).write_text(str(os.getpid()))
while True:
    time.sleep(0.05)
`)
    const home = path.join(dir, "runs")
    const child = spawn("bash", [EVAL, "--provider", "cursor", "--host", "mimo"], {
      cwd: ROOT,
      env: {
        ...env, PATH: dir + path.delimiter + (process.env.PATH ?? ""), OCP_EVAL_HOME: home, STUB_READY: marker,
        STUB_STOPPED: finished, CURSOR_API_KEY: "test-key", SELF_VERIFY_I_ACCEPT_UNSANDBOXED: "1",
      },
      stdio: ["ignore", "ignore", "pipe"],
    })
    const exited = new Promise<number | null>((resolve) => child.once("exit", (code) => resolve(code)))
    try {
      expect(await waitFor(() => fs.existsSync(marker), 8_000)).toBe(true)
      child.kill("SIGTERM")
      expect(await exited).toBe(143)
      expect(fs.readFileSync(finished, "utf8")).toBe("True")
      const stoppedPid = Number(fs.readFileSync(marker, "utf8"))
      expect(spawnSync("kill", ["-0", String(stoppedPid)]).status).not.toBe(0)
      const run = path.join(home, fs.readdirSync(home)[0]!)
      expect(fs.readdirSync(run)).toEqual(["debug.log"])
    } finally {
      if (child.exitCode === null && child.signalCode === null) {
        child.kill("SIGTERM")
        await exited
      }
    }
  } finally {
    fs.rmSync(dir, { recursive: true, force: true })
  }
}, TIMEOUT)
