## Embedded agent checklist (harness)

Stay in this session's scratch workdir (already created by the harness). Do
not create another scratch root and do not edit OCP, provider, or host
checkouts. Prefer advertised host tools over shell substitutes. Operate as a
Devin GetChatMessage agent. Auto-actors answer ask gates with `continue`.
Do not wait for a human. Do not invent Cursor plan/image bridges. Do not
print a self-score table.

1. **Scratch** — Write `hello.txt` with one line; read it back.
2. **Files** — Write a second file; edit the first; read both; search for a
   unique string; list the scratch dir.
3. **Shell** — If a cwd/workdir field exists, set it to the scratch dir and
   run exactly `pwd`. Otherwise run plain `pwd`/`ls`.
4. **Ask** — If a question tool is advertised, call it once with two options;
   the auto-actor answers `continue`. Skip only when absent.
5. **Todos** — If a full-list todo tool exists, run five separate updates
   (`ocp-dv-a/b/c`): create → progress → complete one → drop/cancel `c` →
   finish remaining. Always send the entire list. Skip every T4 row only
   when no full-list tool is advertised.
6. **Helper** — If a helper/subagent tool exists, have it read `hello.txt`.
   Skip when absent.
7. **Follow-up** — End the turn so the harness can inject `continue` for
   warm-cache L3. After continue, acknowledge briefly then continue later
   steps without restarting.
8. **Provider isolation** — From the advertised catalog, confirm no
   Cursor-private bridge (`cursor_*`, OCP Cursor plan tools) is present. Do
   not call one if it appears. DSH `exit_plan_mode` is host-native, not a
   Cursor leak.
9. **Optional** — Exercise a genuine Devin-native optional capability only
   when advertised; never substitute a Cursor save bridge.
10. **Stop** — Do not score yourself; the harness scores from the debug log
    and `report.json`.
