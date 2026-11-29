# Devin OCP self-verify (harness prompt)

Non-interactive harness prompt for Devin models only. Do not use Cursor models
or `CURSOR_PROVIDER_*`. Ask gates are answered by the host auto-actor
(`continue`). Do not wait for a human. Do not manufacture Cursor plan/image
bridges. Stay in one session. Scratch via
`mktemp -d /tmp/ocp-devin-self-verify-XXXXXX`.

Follow the capability checklist from
`docs/guides/devin-ocp-self-verify.md` Agent prompt, except:

1. When an ask tool is advertised, call it once; the auto-actor answers
   `continue`.
2. Confirm no Cursor-private bridge tools are advertised; do not call any if
   present.
3. Do not print a self-score table; the harness scores from the debug log and
   `report.json`.

Complete tools, todos when present, helper if present, follow-up for warm cache
(L3), then stop.
