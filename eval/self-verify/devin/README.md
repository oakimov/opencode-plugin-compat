# Devin host self-verify eval

On-demand, non-interactive, background scored run for Devin models through
OCP on **mimo**, **kilo**, **pi**, **omp**, or **dsh**. OpenCode is out of
this matrix. Do not use Cursor credentials or logs for this suite.

Live runs are **unsandboxed** (host auto-approval + live `DEVIN_API_KEY`).
Set `SELF_VERIFY_I_ACCEPT_UNSANDBOXED=1` and confine the process yourself.
Artifacts default to private `~/.cache/ocp-eval`.

```bash
./scripts/ocp-dev.sh run pi
export DEVIN_API_KEY='devin-session-token$…'   # single-quote the $
export SELF_VERIFY_I_ACCEPT_UNSANDBOXED=1
OCP_EVAL_HOME=~/.cache/ocp-eval \
  ./scripts/self-verify-eval.sh --provider devin --host pi
# exit 0 pass | 1 fail | 2 incomplete
```

**dsh** needs an operator-supplied runner (`SELF_VERIFY_DSH_HEADLESS` or
Playwright bin); there is no bundled DSH auto-actor.

`bun test` covers scoring fixtures only. Manual paste fallback:
`docs/guides/devin-ocp-self-verify.md`. The harness embeds `checklist.md`
with the submitted prompt.
