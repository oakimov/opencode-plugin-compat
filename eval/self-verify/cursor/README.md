# Cursor host self-verify eval

On-demand, non-interactive, background scored run for Cursor models through
OCP on **mimo**, **kilo**, **pi**, **omp**, or **dsh**. OpenCode is out of
this matrix.

```bash
./scripts/ocp-dev.sh run omp   # wire once
export CURSOR_API_KEY=…
OCP_EVAL_HOME=~/.cache/ocp-eval \
  ./scripts/self-verify-eval.sh --provider cursor --host omp
# → $OCP_EVAL_HOME/<id>/{debug.log,report.json,score.json}
# exit 0 pass | 1 fail | 2 incomplete
```

Score a recorded run without calling a host:

```bash
./scripts/self-verify-eval.sh --provider cursor --host omp --score-only <run-dir>
```

`bun test ./test/self-verify-score.test.ts` exercises the scorer and CLI
gates with fixtures only. It does not start a host or spend Cursor quota.

Manual paste fallback: `docs/guides/cursor-ocp-self-verify.md`.
