# Devin host self-verify eval

On-demand, non-interactive, background scored run for Devin models through
OCP on **mimo**, **kilo**, **pi**, **omp**, or **dsh**. OpenCode is out of
this matrix. Do not use Cursor credentials or logs for this suite.

```bash
./scripts/ocp-dev.sh run pi
export DEVIN_API_KEY='devin-session-token$…'   # single-quote the $
OCP_EVAL_HOME=~/.cache/ocp-eval \
  ./scripts/self-verify-eval.sh --provider devin --host pi
# exit 0 pass | 1 fail | 2 incomplete
```

`bun test` covers scoring fixtures only. Manual paste fallback:
`docs/guides/devin-ocp-self-verify.md`.
