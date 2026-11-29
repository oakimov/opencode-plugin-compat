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
