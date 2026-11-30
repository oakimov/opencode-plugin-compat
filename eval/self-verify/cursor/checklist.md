## Embedded agent checklist (harness)

Stay in this session's scratch workdir (already created by the harness). Do
not create another scratch root and do not edit OCP, provider, or host
checkouts. Prefer advertised host tools over shell substitutes. Auto-actors
answer ask/plan gates (`continue`, plan approve, then decline). Do not wait
for a human. Do not print a self-score table.

1. **Scratch** — Write `hello.txt` with one line; read it back.
2. **Files** — Write a second file; edit the first; read both; search for a
   unique string; list the scratch dir.
3. **Shell** — If a cwd/workdir field exists, set it to the scratch dir and
   run exactly `pwd`. Otherwise run plain `pwd`/`ls`.
4. **Ask** — If a structured question tool is advertised, call it once with
   two options; the auto-actor answers `continue`. Skip only when absent.
5. **Todos** — If a full-list todo tool exists, run five separate updates
   (`ocp-sv-a/b/c`): create → progress → complete one → drop/cancel `c` →
   finish remaining. Always send the entire list. Skip every T4 row only
   when no full-list tool is advertised.
6. **Helper** — If a helper/subagent tool exists, have it read `hello.txt`.
   Skip when absent or refused as unavailable.
7. **Follow-up** — End the turn so the harness can inject `continue` for
   warm-cache L3. Do not restart completed steps after continue.
8. **Plan** — If planning is advertised: create a tiny scratch plan (auto-
   actor approves). Later create a second plan (auto-actor declines); do not
   call tools after decline until the next user message. Skip when plan is
   unavailable.
9. **Image** — If `cursor_image_save` (or equivalent) is advertised, save a
   tiny image under the scratch project assets path. Otherwise skip.
10. **Stop** — Do not score yourself; the harness scores from the debug log
    and `report.json`.
