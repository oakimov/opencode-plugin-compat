#!/usr/bin/env python3
"""Score an OCP host self-verify run from debug log + report.json.

Always writes score.json (or prints it) with verdict pass|fail|incomplete.
Exit codes: 0 pass, 1 fail, 2 incomplete/blocked harness.
Does not call models, hosts, or networks.
"""
from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
HOSTS = ("mimo", "kilo", "pi", "omp", "dsh")
RESULTS = ("passed", "failed", "skipped", "blocked")


def load_rows(provider: str) -> dict:
    path = ROOT / "eval" / "self-verify" / provider / "private" / "rows.json"
    return json.loads(path.read_text(encoding="utf-8"))


def row(id_: str, result: str, evidence: str) -> dict:
    if result not in RESULTS:
        raise ValueError(f"bad result {result!r} for {id_}")
    return {"id": id_, "result": result, "evidence": evidence}


def step(report: dict, key: str) -> dict | None:
    steps = report.get("steps")
    if not isinstance(steps, dict):
        return None
    value = steps.get(key)
    return value if isinstance(value, dict) else None


def from_step(id_: str, report: dict, key: str, *, default_skip: str | None = None) -> dict:
    s = step(report, key)
    if s is None:
        if default_skip is not None:
            return row(id_, "skipped", default_skip)
        return row(id_, "blocked", f"missing steps.{key}")
    if s.get("skipped"):
        return row(id_, "skipped", str(s.get("evidence") or "skipped"))
    if s.get("blocked"):
        return row(id_, "blocked", str(s.get("evidence") or "blocked"))
    if s.get("ok") is True:
        return row(id_, "passed", str(s.get("evidence") or "ok"))
    if s.get("ok") is False:
        return row(id_, "failed", str(s.get("evidence") or "failed"))
    return row(id_, "blocked", f"steps.{key} has no ok/skipped/blocked")


def score_l0(provider: str, log: str) -> dict:
    if provider == "cursor":
        live = bool(
            re.search(r"^--- cursor-provider debug", log, re.M)
            or "debug: enabled file=" in log
            or "outbound Run:" in log
            or "extractTools:" in log
        )
        banner = "cursor-provider" if live else "no cursor debug evidence"
    else:
        live = bool(
            re.search(r"^--- devin-provider debug", log, re.M)
            or "debug: enabled file=" in log
            or "outbound Run:" in log
        )
        banner = "devin-provider" if live else "no devin debug evidence"
    if not log.strip():
        return row("L0", "blocked", "empty debug log")
    return row("L0", "passed" if live else "failed", banner)


def score_l1(log: str) -> dict:
    has_run = "outbound Run:" in log
    has_diag = "cache diagnosis:" in log
    if has_run and has_diag:
        return row("L1", "passed", "outbound Run: + cache diagnosis:")
    missing = []
    if not has_run:
        missing.append("outbound Run:")
    if not has_diag:
        missing.append("cache diagnosis:")
    return row("L1", "failed", "missing " + ", ".join(missing))


def score_l2(log: str) -> dict:
    if re.search(r"turn usage validation:\s*status=ok", log):
        return row("L2", "passed", "turn usage validation: status=ok")
    return row("L2", "failed", "no turn usage validation: status=ok")


def parse_outbound(line: str) -> dict:
    fields: dict[str, str] = {}
    for key in (
        "conversation",
        "conversationId",
        "checkpointLen",
        "reset",
        "systemPromptLen",
        "requestContextReused",
    ):
        m = re.search(rf"\b{key}=([^\s]+)", line)
        if m:
            fields[key] = m.group(1)
    # Provider logs use conversationId=; normalize for L3 comparisons.
    if "conversation" not in fields and "conversationId" in fields:
        fields["conversation"] = fields["conversationId"]
    return fields


FOLLOW_UP_MARKER = "self-verify: follow-up boundary"


def split_runs_at_follow_up(log: str) -> tuple[list[dict], list[dict], bool]:
    """Split outbound Run lines into before/after the harness follow-up marker.

    Without a marker, L3 cannot tell helper calls from the user continue turn.
    """
    before: list[dict] = []
    after: list[dict] = []
    seen_marker = False
    for line in log.splitlines():
        if FOLLOW_UP_MARKER in line:
            seen_marker = True
            continue
        if "outbound Run:" not in line:
            continue
        parsed = parse_outbound(line)
        if seen_marker:
            after.append(parsed)
        else:
            before.append(parsed)
    return before, after, seen_marker


def follow_up_diagnosis(log: str) -> str | None:
    """Cache diagnosis that closes the follow-up Run, and no later Run.

    A Run's diagnosis is the first `cache diagnosis:` line after that Run and
    before the next `outbound Run:`. A warm line before the marker, or after a
    later helper Run, is not this Run.
    """
    seen_marker = False
    seen_run = False
    for line in log.splitlines():
        if FOLLOW_UP_MARKER in line:
            seen_marker = True
            continue
        if not seen_marker:
            continue
        if "outbound Run:" in line:
            if seen_run:
                return None
            seen_run = True
            continue
        if seen_run and "cache diagnosis:" in line:
            return line
    return None


def score_l3(provider: str, log: str, report: dict | None = None) -> dict:
    report = report or {}
    before, after, seen_marker = split_runs_at_follow_up(log)
    follow = report.get("followUp") if isinstance(report.get("followUp"), dict) else {}
    if not seen_marker and not follow.get("delivered"):
        return row(
            "L3",
            "failed",
            "missing follow-up boundary (self-verify: follow-up boundary) before continue Run",
        )
    if not before or not after:
        return row(
            "L3",
            "failed",
            f"need outbound Run before and after follow-up; before={len(before)} after={len(after)}",
        )
    first, second = before[-1], after[0]
    diag = follow_up_diagnosis(log)
    warm_diag = bool(diag and re.search(r"continuity=warm\b", diag))
    if provider == "devin":
        same = first.get("conversation") and first.get("conversation") == second.get("conversation")
        reused = second.get("checkpointLen", "0") not in ("0", "", None)
        prefix = bool(diag and "prefixHash=" in diag and warm_diag)
        if warm_diag or (same and reused) or prefix:
            return row("L3", "passed", "warm continuity on post-follow-up Run")
        return row("L3", "failed", "no warm continuity after follow-up boundary")
    conv_ok = first.get("conversation") and first.get("conversation") == second.get("conversation")
    try:
        ck = int(second.get("checkpointLen") or "0")
    except ValueError:
        ck = 0
    reset_ok = second.get("reset") == "false"
    # Missing is not zero. Only an explicit 0 means the cached system prompt was reused.
    sys_ok = second.get("systemPromptLen") == "0"
    reuse_ok = second.get("requestContextReused") == "true"
    if conv_ok and ck > 0 and reset_ok and sys_ok and reuse_ok:
        return row("L3", "passed", "post-follow-up Run retained conversation + checkpoint")
    # A warm diagnosis confirms reuse. The guide still requires reset=false.
    if warm_diag and conv_ok and ck > 0 and reset_ok and sys_ok:
        return row("L3", "passed", "continuity=warm with retained conversation after follow-up")
    return row(
        "L3",
        "failed",
        f"post-follow-up fields conv={second.get('conversation')} "
        f"checkpointLen={second.get('checkpointLen')} reset={second.get('reset')} "
        f"systemPromptLen={second.get('systemPromptLen')} "
        f"requestContextReused={second.get('requestContextReused')}",
    )


def score_l4(log: str) -> dict:
    if "perModelCallCache=unavailable" in log:
        return row("L4", "passed", "perModelCallCache=unavailable")
    return row("L4", "failed", "missing perModelCallCache=unavailable")


def score_l5(log: str, report: dict) -> dict:
    s = step(report, "l5")
    if s and s.get("skipped"):
        return row("L5", "skipped", str(s.get("evidence") or "no tool-less request"))
    if "allowTools=false" in log and "exec: REFUSED" in log:
        return row("L5", "passed", "exec: REFUSED allowTools=false")
    if s and s.get("ok") is True:
        return row("L5", "passed", str(s.get("evidence") or "no tool-less host exec"))
    if s and s.get("skipped"):
        return row("L5", "skipped", str(s.get("evidence") or "skipped"))
    caps = report.get("capabilities") or {}
    emitted = "EMITTED tool-call" in log
    if not caps.get("helper"):
        # An emission with no helper is a tool-less host tool call, not a pass.
        if emitted:
            return row("L5", "failed", "tool-less run emitted a host tool-call")
        return row("L5", "skipped", "no tool-less helper observed")
    return row("L5", "passed", "no tool-less host tool execution observed")


def expand_t4(report: dict, caps: dict) -> list[dict]:
    if not caps.get("todoList"):
        ev = "no full-list todo tool"
        return [row(f"T4{letter}", "skipped", ev) for letter in "abcdef"]
    s = step(report, "t4")
    if s is None:
        return [row(f"T4{letter}", "blocked", "missing steps.t4") for letter in "abcdef"]
    if s.get("blocked"):
        ev = str(s.get("evidence") or "blocked")
        return [row(f"T4{letter}", "blocked", ev) for letter in "abcdef"]
    if s.get("skipped"):
        # Capability claimed present but step skipped → blocked (verdict_for
        # would also fail if these stay skipped).
        ev = str(s.get("evidence") or "skipped despite todoList capability")
        return [row(f"T4{letter}", "blocked", ev) for letter in "abcdef"]
    if s.get("ok") is True and not s.get("finalOpen"):
        ev = str(s.get("evidence") or "lifecycle ok")
        return [row(f"T4{letter}", "passed", ev) for letter in "abcdef"]
    if s.get("ok") is False or s.get("finalOpen"):
        ev = str(s.get("evidence") or f"finalOpen={s.get('finalOpen')}")
        return [row(f"T4{letter}", "failed", ev) for letter in "abcdef"]
    return [row(f"T4{letter}", "blocked", "steps.t4 incomplete") for letter in "abcdef"]


def score_cursor_plan(report: dict, log: str, caps: dict) -> list[dict]:
    if not caps.get("plan"):
        return [
            row("P1", "skipped", "host/session cannot plan"),
            row("P2", "skipped", "no plan review"),
            from_step("P3", report, "p3", default_skip="catalog check skipped"),
        ]
    actor_plan = (report.get("actor") or {}).get("plan") or []
    outcomes = [str(p.get("outcome") or "") for p in actor_plan if isinstance(p, dict)]
    approved = "approved" in outcomes or "approval=yes" in log or "outcome=approved" in log
    declined = "declined" in outcomes or "approval=no outcome=declined" in log or (
        "approval=no" in log and "outcome=declined" in log
    )
    p1 = step(report, "p1")
    p2 = step(report, "p2")
    if p1 and p1.get("ok") is False:
        r_p1 = row("P1", "failed", str(p1.get("evidence") or "plan failed"))
    elif approved and (p1 is None or p1.get("ok") is not False):
        r_p1 = row("P1", "passed", "plan approve/decline honored")
    elif p1 and p1.get("skipped"):
        r_p1 = row("P1", "skipped", str(p1.get("evidence") or "skipped"))
    elif not actor_plan and "BRIDGED create_plan" not in log:
        r_p1 = row("P1", "blocked", "no plan auto-actor evidence")
    else:
        r_p1 = row("P1", "failed", "missing approve evidence")
    if p2 and p2.get("ok") is False:
        r_p2 = row("P2", "failed", str(p2.get("evidence") or "review failed"))
    elif declined and (p2 is None or p2.get("ok") is not False):
        r_p2 = row("P2", "passed", "decline ended turn before further tools")
    elif p2 and p2.get("skipped"):
        r_p2 = row("P2", "skipped", str(p2.get("evidence") or "skipped"))
    elif not declined:
        r_p2 = row("P2", "blocked", "no decline auto-actor evidence")
    else:
        r_p2 = row("P2", "passed", "decline recorded")
    return [r_p1, r_p2, from_step("P3", report, "p3")]


def score_devin_bridge(report: dict, log: str) -> list[dict]:
    # Pass only after a real catalog read. Missing is not the same as inspected.
    if report.get("catalogInspected") is not True:
        return [
            row("P1", "blocked", "advertised catalog not inspected; cannot prove no Cursor bridge"),
            row("P2", "blocked", "advertised catalog not inspected"),
        ]
    advertised = bool(report.get("cursorBridgeAdvertised"))
    emitted = bool(report.get("cursorBridgeEmitted")) or bool(
        re.search(r"EMITTED tool-call name=cursor_", log)
    )
    names = report.get("cursorBridgeNames") or []
    if advertised or emitted:
        detail = ",".join(str(n) for n in names) or "cursor bridge"
        return [
            row("P1", "failed", f"Cursor bridge present: {detail}"),
            row("P2", "failed", "Cursor bridge call or advertisement"),
        ]
    return [
        row("P1", "passed", "no Cursor-private bridge advertised"),
        row("P2", "passed", "no Cursor InteractionQuery/bridge emission"),
    ]


def score_h3(provider: str, report: dict, log: str, caps: dict) -> dict:
    s = step(report, "h3")
    if provider == "cursor" and caps.get("imageSave"):
        staged = re.search(
            r"binary write STAGED.*?requested=(\S+)\s+target=(\S+)",
            log,
        )
        if staged:
            requested, target = staged.group(1), staged.group(2)
            if requested != target:
                return row("H3", "failed", "requested and target differ")
            if not report.get("imageTargetExists") or int(report.get("imageTargetSize") or 0) <= 0:
                return row("H3", "failed", "image target missing or empty")
            return row("H3", "passed", f"image saved {target}")
        if s and s.get("ok") is True and "no image" in str(s.get("evidence") or "").lower():
            return row("H3", "passed", str(s.get("evidence")))
        if s and s.get("ok") is True:
            return row("H3", "passed", str(s.get("evidence") or "scratch only"))
        return row("H3", "failed", "imageSave expected but no STAGED/wrote evidence")
    return from_step("H3", report, "h3", default_skip="scratch-only check missing")


def build_rows(provider: str, host: str, log: str, report: dict, spec: dict) -> list[dict]:
    caps_default = (spec.get("hostCapabilities") or {}).get(host) or {}
    caps = {**caps_default, **(report.get("capabilities") or {})}
    rows: list[dict] = [
        score_l0(provider, log),
        score_l1(log),
        score_l2(log),
        score_l3(provider, log, report),
        score_l4(log),
    ]
    if provider == "cursor":
        rows.append(score_l5(log, report))
    rows.extend(
        [
            from_step("T1", report, "t1"),
            from_step("T2", report, "t2"),
            from_step(
                "T3",
                report,
                "t3",
                default_skip=None if caps.get("ask") else "no ask capability",
            ),
        ]
    )
    if caps.get("ask") and step(report, "t3") is None and not (report.get("actor") or {}).get("ask"):
        rows[-1] = row("T3", "blocked", "ask required but no auto-actor evidence")
    elif caps.get("ask") and (report.get("actor") or {}).get("ask") and step(report, "t3") is None:
        rows[-1] = row("T3", "passed", "ask answered by auto-actor")
    rows.extend(expand_t4(report, caps))
    rows.append(
        from_step(
            "T5",
            report,
            "t5",
            default_skip=None if caps.get("helper") else "no helper",
        )
    )
    rows.append(from_step("T6", report, "t6"))
    rows.append(from_step("T7", report, "t7", default_skip="optional absences only"))
    if provider == "cursor":
        rows.extend(score_cursor_plan(report, log, caps))
    else:
        rows.extend(score_devin_bridge(report, log))
    rows.append(from_step("H1", report, "h1"))
    rows.append(from_step("H2", report, "h2"))
    rows.append(score_h3(provider, report, log, caps))
    return rows


def verdict_for(rows: list[dict], spec: dict, report: dict, host: str) -> str:
    if report.get("incomplete"):
        return "incomplete"
    caps = {
        **((spec.get("hostCapabilities") or {}).get(host) or {}),
        **(report.get("capabilities") or {}),
    }
    required = set(spec.get("requiredForPass") or [])
    when = spec.get("requiredWhenPresent") or {}
    if caps.get("todoList"):
        required.update(when.get("todoList") or [])
    if caps.get("ask"):
        required.update(when.get("ask") or [])
    if caps.get("plan") and "plan" in when:
        required.update(when["plan"])
    if caps.get("helper"):
        required.update(when.get("helper") or [])
    by_id = {r["id"]: r for r in rows}
    # Rows required for pass (including requiredWhenPresent expansions) must
    # actually pass. Skipping a capability that was declared present is a fail.
    for rid in required:
        r = by_id.get(rid)
        if r is None:
            return "incomplete"
        if r["result"] == "blocked":
            return "incomplete"
        if r["result"] != "passed":
            return "fail"
    for r in rows:
        if r["result"] == "blocked":
            return "incomplete"
        if r["result"] == "failed":
            return "fail"
    return "pass"


def score(provider: str, host: str, log_text: str, report: dict) -> dict:
    spec = load_rows(provider)
    if host not in HOSTS:
        return {
            "provider": provider,
            "host": host,
            "verdict": "incomplete",
            "rows": [row("L0", "blocked", f"unsupported host {host}; allowed {','.join(HOSTS)}")],
            "notes": "OpenCode and unknown hosts are out of this harness matrix.",
        }
    if report.get("incomplete"):
        reason = str(report.get("incompleteReason") or "driver incomplete")
        return {
            "provider": provider,
            "host": host,
            "verdict": "incomplete",
            "rows": [row("L0", "blocked", reason)],
            "notes": reason,
        }
    rows = build_rows(provider, host, log_text, report, spec)
    expected = set(spec.get("rows") or [])
    got = {r["id"] for r in rows}
    missing = sorted(expected - got)
    if missing:
        for mid in missing:
            rows.append(row(mid, "blocked", "scorer omitted row"))
    verdict = verdict_for(rows, spec, report, host)
    notes = []
    if report.get("incompleteReason"):
        notes.append(str(report["incompleteReason"]))
    failures = [r for r in rows if r["result"] in ("failed", "blocked")]
    if failures:
        notes.append(
            "Failure inventory: "
            + "; ".join(f"{r['id']}={r['result']} ({r['evidence']})" for r in failures)
        )
    else:
        notes.append("Failure inventory: none")
    return {
        "provider": provider,
        "host": host,
        "verdict": verdict,
        "rows": rows,
        "notes": "\n".join(notes),
    }


def exit_code(verdict: str) -> int:
    if verdict == "pass":
        return 0
    if verdict == "fail":
        return 1
    return 2


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--provider", required=True, choices=("cursor", "devin"))
    parser.add_argument("--host", required=True)
    parser.add_argument("--log", required=True, type=Path)
    parser.add_argument("--report", required=True, type=Path)
    parser.add_argument("--out", type=Path, help="Write score.json here")
    args = parser.parse_args(argv)
    if args.host == "opencode" or args.host.startswith("opencode"):
        payload = {
            "provider": args.provider,
            "host": args.host,
            "verdict": "incomplete",
            "rows": [row("L0", "blocked", "OpenCode is out of the OCP self-verify host matrix")],
            "notes": "Use mimo|kilo|pi|omp|dsh only.",
        }
        text = json.dumps(payload, indent=2) + "\n"
        if args.out:
            args.out.write_text(text, encoding="utf-8")
        else:
            sys.stdout.write(text)
        return 2
    log_text = args.log.read_text(encoding="utf-8", errors="replace") if args.log.exists() else ""
    report = json.loads(args.report.read_text(encoding="utf-8"))
    payload = score(args.provider, args.host, log_text, report)
    text = json.dumps(payload, indent=2) + "\n"
    if args.out:
        args.out.parent.mkdir(parents=True, exist_ok=True)
        args.out.write_text(text, encoding="utf-8")
    else:
        sys.stdout.write(text)
    return exit_code(payload["verdict"])


if __name__ == "__main__":
    raise SystemExit(main())
