# Cursor host self-verify eval

On-demand, non-interactive, background scored run for Cursor models through
OCP on **mimo**, **kilo**, **pi**, **omp**, or **dsh**. OpenCode is out of
this matrix.

Live runs start the host with auto-approval and inherit your provider
credentials. They are **not sandboxed**. Confine them yourself (dedicated
user or container) and set `SELF_VERIFY_I_ACCEPT_UNSANDBOXED=1`.

Artifacts default to a private `~/.cache/ocp-eval` tree (`chmod 0700`), not
world-writable `/tmp`.

```bash
./scripts/ocp-dev.sh run omp   # wire once
export CURSOR_API_KEY=…
export SELF_VERIFY_I_ACCEPT_UNSANDBOXED=1
OCP_EVAL_HOME=~/.cache/ocp-eval \
  ./scripts/self-verify-eval.sh --provider cursor --host omp
# → $OCP_EVAL_HOME/<id>/{debug.log,report.json,score.json}
# exit 0 pass | 1 fail | 2 incomplete
```

**dsh** is supported as a host id but has **no bundled auto-actor**. Supply
`SELF_VERIFY_DSH_HEADLESS=<runner>` or `SELF_VERIFY_PLAYWRIGHT=1` plus
`SELF_VERIFY_PLAYWRIGHT_BIN` before a live dsh run; otherwise the driver
records `incomplete`.

Score a recorded run without calling a host:

```bash
./scripts/self-verify-eval.sh --provider cursor --host omp --score-only <run-dir>
```

`bun test ./test/self-verify-score.test.ts` exercises the scorer and CLI
gates with fixtures only. It does not start a host or spend Cursor quota.

Manual paste fallback: `docs/guides/cursor-ocp-self-verify.md`.
The harness prompt embeds `checklist.md` so the model does not need the
guide path inside an empty scratch dir.
