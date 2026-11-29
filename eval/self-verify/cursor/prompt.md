# Cursor OCP self-verify (harness prompt)

Non-interactive harness prompt. Ask/plan gates are answered by the host
auto-actor (`continue`, plan approve, then plan decline). Do not wait for a
human. Stay in one session. Use only advertised host tools. Scratch via
`mktemp -d /tmp/ocp-cursor-self-verify-XXXXXX`. Do not edit OCP, provider, or
host checkouts. Redact private paths in any evidence you emit.

Follow the capability checklist from
`docs/guides/cursor-ocp-self-verify.md` Agent prompt (steps 1–10), except:

1. When an ask tool is advertised, call it once; the auto-actor answers
   `continue`.
2. For plan: create a plan; the auto-actor **approves** once. Later create a
   second plan; the auto-actor **declines**; do not call tools after decline
   until the driver injects the next user message.
3. Do not print a self-score table; the harness scores from the debug log and
   `report.json`.

Complete tools, todos (T4a–f when a full-list tool exists), helper if present,
follow-up for warm cache (L3), optional image save when advertised, then stop.
