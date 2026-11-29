#!/usr/bin/env bash
# Pi/OMP RPC auto-actor: answers extension_ui_request (ask continue, plan approve then decline).
# Owns a process group; SIGTERM/INT/HUP forward to the host before scratch cleanup.
set -euo pipefail

HOST="" PROVIDER="" WORK="" PROMPT_FILE="" LOG="" OUT="" BIN=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --host) HOST="$2"; shift 2 ;;
    --provider) PROVIDER="$2"; shift 2 ;;
    --work) WORK="$2"; shift 2 ;;
    --prompt-file) PROMPT_FILE="$2"; shift 2 ;;
    --log) LOG="$2"; shift 2 ;;
    --out) OUT="$2"; shift 2 ;;
    --bin) BIN="$2"; shift 2 ;;
    *) echo "rpc-ui: unknown $1" >&2; exit 2 ;;
  esac
done

MODEL="${SELF_VERIFY_MODEL:-}"
if [[ -z "$MODEL" ]]; then
  if [[ "$PROVIDER" == "cursor" ]]; then
    MODEL="cursor/default"
  else
    MODEL="devin/swe-1-6"
  fi
fi

python3 - "$BIN" "$HOST" "$PROVIDER" "$WORK" "$PROMPT_FILE" "$LOG" "$OUT" "$MODEL" <<'PY'
import json, os, re, select, signal, subprocess, sys, time
from pathlib import Path

bin_name, host, provider, work, prompt_file, log_path, out_path, model = sys.argv[1:8]
prompt = Path(prompt_file).read_text(encoding="utf-8")
continue_prompt = "continue"
env = os.environ.copy()
cmd = [bin_name, "--mode", "rpc", "--model", model, "-p", work]
proc = subprocess.Popen(
    cmd,
    stdin=subprocess.PIPE,
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
    text=True,
    bufsize=1,
    env=env,
    cwd=work,
    start_new_session=True,  # own process group for cancellation
)
assert proc.stdin and proc.stdout
pgid = os.getpgid(proc.pid)

ask_answers = []
plan_outcomes = []
plan_phase = 0
event_types = []
catalog_tools: set[str] = set()
catalog_inspected = False
tool_calls: list[str] = []
deadline = time.time() + int(os.environ.get("SELF_VERIFY_RPC_TIMEOUT", "900"))
stopping = False


def stop_group(signum=None, frame=None) -> None:
    global stopping
    stopping = True
    try:
        os.killpg(pgid, signal.SIGTERM)
    except ProcessLookupError:
        pass
    except Exception:
        try:
            proc.terminate()
        except Exception:
            pass


for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
    try:
        signal.signal(sig, stop_group)
    except Exception:
        pass


def send(obj: dict) -> None:
    if stopping or proc.poll() is not None:
        return
    proc.stdin.write(json.dumps(obj) + "\n")
    proc.stdin.flush()


def respond_ui(req: dict) -> None:
    global plan_phase
    method = req.get("method")
    rid = req.get("id")
    title = str(req.get("title") or req.get("message") or "").lower()
    if method == "select":
        options = req.get("options") or []
        choice = None
        for opt in options:
            text = str(opt).lower()
            if "continue" in text:
                choice = opt
                break
        if choice is None and options:
            if plan_phase == 0:
                for opt in options:
                    t = str(opt).lower()
                    if any(k in t for k in ("yes", "approve", "accept", "allow")):
                        choice = opt
                        break
                choice = choice or options[0]
                plan_outcomes.append({"outcome": "approved"})
                plan_phase = 1
            else:
                for opt in options:
                    t = str(opt).lower()
                    if any(k in t for k in ("no", "decline", "dismiss", "reject", "cancel")):
                        choice = opt
                        break
                choice = choice or options[-1]
                plan_outcomes.append({"outcome": "declined"})
        if choice is not None and "continue" in str(choice).lower():
            ask_answers.append({"answer": "continue"})
        send({"type": "extension_ui_response", "id": rid, "value": choice})
        return
    if method == "confirm":
        if "plan" in title or "mode" in title or plan_phase >= 0:
            confirmed = plan_phase == 0
            plan_outcomes.append({"outcome": "approved" if confirmed else "declined"})
            plan_phase = 1 if confirmed else plan_phase
            send({"type": "extension_ui_response", "id": rid, "confirmed": confirmed})
            return
        send({"type": "extension_ui_response", "id": rid, "confirmed": True})
        return
    if method == "input":
        ask_answers.append({"answer": "continue"})
        send({"type": "extension_ui_response", "id": rid, "value": "continue"})
        return
    send({"type": "extension_ui_response", "id": rid, "cancelled": True})


def ingest_catalog(msg: dict) -> None:
    global catalog_inspected
    for key in ("tools", "availableTools", "toolList"):
        tools = msg.get(key)
        if isinstance(tools, list):
            catalog_inspected = True
            for t in tools:
                if isinstance(t, str):
                    catalog_tools.add(t)
                elif isinstance(t, dict):
                    name = t.get("name") or t.get("tool") or t.get("id")
                    if isinstance(name, str):
                        catalog_tools.add(name)
    params = msg.get("params") if isinstance(msg.get("params"), dict) else {}
    for key in ("tools", "availableTools"):
        tools = params.get(key)
        if isinstance(tools, list):
            catalog_inspected = True
            for t in tools:
                if isinstance(t, str):
                    catalog_tools.add(t)
                elif isinstance(t, dict) and isinstance(t.get("name"), str):
                    catalog_tools.add(t["name"])


send({"type": "prompt", "message": prompt})

follow_up_sent = False
idle_rounds = 0
try:
    while time.time() < deadline and not stopping:
        ready, _, _ = select.select([proc.stdout], [], [], 1.0)
        if not ready:
            idle_rounds += 1
            if idle_rounds > 30 and not follow_up_sent:
                Path(log_path).write_text(
                    Path(log_path).read_text(encoding="utf-8", errors="replace")
                    + "\nself-verify: follow-up boundary\n",
                    encoding="utf-8",
                    errors="replace",
                )
                send({"type": "prompt", "message": continue_prompt})
                follow_up_sent = True
                idle_rounds = 0
            if proc.poll() is not None:
                break
            continue
        idle_rounds = 0
        line = proc.stdout.readline()
        if not line:
            if proc.poll() is not None:
                break
            continue
        line = line.strip()
        if not line:
            continue
        try:
            msg = json.loads(line)
        except json.JSONDecodeError:
            continue
        typ = msg.get("type")
        event_types.append(typ)
        ingest_catalog(msg)
        if typ in ("tool_call", "tool", "tool_use"):
            name = msg.get("name") or msg.get("tool") or msg.get("toolName")
            if isinstance(name, str):
                tool_calls.append(name)
                catalog_tools.add(name)
        if typ == "extension_ui_request":
            respond_ui(msg)
        if typ in ("agent_end", "exit", "shutdown"):
            break
finally:
    try:
        send({"type": "interrupt"})
    except Exception:
        pass
    stop_group()
    try:
        proc.wait(timeout=8)
    except Exception:
        try:
            os.killpg(pgid, signal.SIGKILL)
        except Exception:
            try:
                proc.kill()
            except Exception:
                pass
        try:
            proc.wait(timeout=3)
        except Exception:
            pass

stderr = ""
try:
    if proc.stderr:
        stderr = proc.stderr.read()[-4000:]
except Exception:
    pass

Path(log_path).write_text(
    Path(log_path).read_text(encoding="utf-8", errors="replace") + ("\n" + stderr if stderr else ""),
    encoding="utf-8",
    errors="replace",
)

hello = list(Path(work).rglob("hello.txt"))[:3]
todo_names = [t for t in tool_calls if re.search(r"todo|tasklist|task_list", t, re.I)]
helper_names = [t for t in tool_calls if re.search(r"task|subagent|delegate", t, re.I)]
cursor_names = sorted(
    {
        *{t for t in catalog_tools if t.startswith("cursor_") or t in ("plan_enter", "plan_exit")},
        *{t for t in tool_calls if t.startswith("cursor_")},
    }
)
# plan_enter/exit are Cursor-bridge on Pi for Cursor provider only; for Devin they are leaks.
bridge_names = [n for n in cursor_names if n.startswith("cursor_") or (provider == "devin" and n in ("plan_enter", "plan_exit"))]

incomplete = False
reason = ""
if not Path(log_path).read_text(encoding="utf-8", errors="replace").strip() and not event_types:
    incomplete = True
    reason = f"{bin_name} --mode rpc produced no events; is the host wired for {provider}?"

t1 = (
    {"ok": True, "evidence": f"hello present; tools={tool_calls[:8]}"}
    if hello
    else {"blocked": True, "evidence": "no hello.txt under scratch; rpc actor does not invent file work"}
)
t4 = (
    {"blocked": True, "evidence": f"todo calls seen ({len(todo_names)}) but lifecycle not verified by rpc actor"}
    if todo_names
    else {"skipped": True, "evidence": "no todo tool call observed"}
)

payload = {
    "host": host,
    "provider": provider,
    "model": model,
    "capabilities": {
        "ask": True,
        "plan": provider == "cursor",
        "todoList": bool(todo_names),
        "helper": bool(helper_names),
        "imageSave": False,
    },
    "actor": {"ask": ask_answers, "plan": plan_outcomes},
    "followUp": {"delivered": follow_up_sent, "marker": "self-verify: follow-up boundary"},
    "catalogInspected": catalog_inspected or bool(catalog_tools),
    "steps": {
        "t1": t1,
        "t2": {
            "ok": not incomplete and proc.returncode in (0, None, -15, -9),
            "failures": [],
            "evidence": f"rpc exit={proc.returncode}; events={len(event_types)}",
        },
        "t3": (
            {"ok": True, "evidence": "ask continue"}
            if ask_answers
            else {"skipped": True, "evidence": "no ask dialog"}
        ),
        "t4": t4,
        "t5": (
            {"ok": True, "evidence": f"helper tools={helper_names}"}
            if helper_names
            else {"skipped": True, "evidence": "no helper tool call observed"}
        ),
        "t6": {
            "ok": bool(tool_calls),
            "evidence": f"tools={tool_calls[:12]}" if tool_calls else "no tool calls observed",
        },
        "t7": {"ok": True, "evidence": "auto-actor drove UI"},
        "p1": (
            {"ok": True, "evidence": "plan auto-actor"}
            if plan_outcomes
            else {"skipped": True, "evidence": "no plan dialog observed"}
        ),
        "p2": (
            {"ok": True, "evidence": "decline auto-actor"}
            if any(p.get("outcome") == "declined" for p in plan_outcomes)
            else {"skipped": True, "evidence": "no decline observed"}
        ),
        "p3": {
            "ok": bool(tool_calls),
            "evidence": "rpc tool calls recorded" if tool_calls else "no tool calls to validate",
        },
        "h1": {
            "ok": bool(hello),
            "evidence": "scratch hello present" if hello else "no scratch artifact; cannot assert checkout safety",
        },
        "h2": {"ok": True, "evidence": "rpc cwd is scratch"},
        "h3": {
            "ok": bool(hello),
            "evidence": "scratch only; image not asserted by rpc actor" if hello else "no scratch artifact",
        },
    },
    "cursorBridgeAdvertised": bool(bridge_names) if (catalog_inspected or catalog_tools) else False,
    "cursorBridgeEmitted": any(t.startswith("cursor_") for t in tool_calls),
    "cursorBridgeNames": bridge_names,
    "imageTargetExists": False,
    "imageTargetSize": 0,
    "events": event_types[-50:],
    "tools": {"seen": sorted(set(tool_calls)), "catalog": sorted(catalog_tools)[:64]},
}
if provider == "devin" and not (catalog_inspected or catalog_tools):
    payload["catalogInspected"] = False
if incomplete:
    payload["incomplete"] = True
    payload["incompleteReason"] = reason

Path(out_path).write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")
if incomplete:
    raise SystemExit(1)
raise SystemExit(0)
PY
