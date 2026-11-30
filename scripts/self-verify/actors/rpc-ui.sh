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

# Shell passes bin, host, provider, work, prompt, log, out, model. argv[0] is "-".
if len(sys.argv) != 9:
    raise SystemExit(f"rpc-ui: expected 8 arguments, got {len(sys.argv) - 1}")
bin_name, host, provider, work, prompt_file, log_path, out_path, model = sys.argv[1:]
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


PROJECT_CONFIG_DIRS = {
    "mimo": (".mimocode", ".opencode"),
    "kilo": (".kilo", ".kilocode", ".opencode"),
    "pi": (".pi", ".opencode"),
    "omp": (".omp", ".opencode"),
    "dsh": (".dsh", ".opencode"),
}


def project_config_hits(root: Path, host_name: str) -> list[str]:
    """Relative host project-config directories under scratch. Never absolute paths."""
    names = set(PROJECT_CONFIG_DIRS.get(host_name, (".opencode",)))
    found: list[str] = []
    for dirpath, dirnames, _files in os.walk(root):
        base = Path(dirpath)
        kept: list[str] = []
        for entry in dirnames:
            if entry == ".ocp-sv-state":
                continue
            if entry in names:
                found.append((base / entry).relative_to(root).as_posix())
                continue
            kept.append(entry)
        dirnames[:] = kept
    found.sort()
    return found


def catalog_names(value, *, allow_plain_dicts: bool, allow_empty: bool) -> list[str] | None:
    """Names from a catalog list. None when the value is a call payload."""
    if not isinstance(value, list):
        return None
    if not value:
        return [] if allow_empty else None
    names: list[str] = []
    for item in value:
        if isinstance(item, str) and item.strip():
            names.append(item.strip())
            continue
        if not isinstance(item, dict):
            return None
        raw = item.get("name") if isinstance(item.get("name"), str) else None
        if raw is None and isinstance(item.get("tool"), str):
            raw = item["tool"]
        if not isinstance(raw, str) or not raw.strip():
            return None
        descriptive = any(key in item for key in ("description", "parameters", "inputSchema", "schema"))
        callish = any(key in item for key in ("arguments", "args", "input", "state")) and not descriptive
        if callish or (not descriptive and not allow_plain_dicts):
            return None
        names.append(raw.strip())
    return names


def ingest_catalog(msg: dict) -> None:
    global catalog_inspected
    containers = [msg]
    params = msg.get("params") if isinstance(msg.get("params"), dict) else None
    if params:
        containers.append(params)
    for container in containers:
        for key, allow_plain, allow_empty in (
            ("availableTools", True, True),
            ("toolList", True, True),
            ("tools", False, False),
        ):
            names = catalog_names(
                container.get(key),
                allow_plain_dicts=allow_plain,
                allow_empty=allow_empty,
            )
            if names is None:
                continue
            catalog_inspected = True
            catalog_tools.update(names)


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
        # A tool call is not a catalog read. Only a tools/availableTools/toolList
        # list on some other event marks the advertised catalog inspected.
        if typ in ("tool_call", "tool", "tool_use"):
            name = msg.get("name") or msg.get("tool") or msg.get("toolName")
            if isinstance(name, str):
                tool_calls.append(name)
        else:
            ingest_catalog(msg)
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
config_hits = project_config_hits(Path(work), host)
if config_hits:
    listed = ", ".join(config_hits)
    h2 = {"ok": False, "evidence": f"host project-config under scratch: {listed}"}
    t7 = {"ok": False, "evidence": f"scratch absence check failed: {listed}"}
else:
    h2 = {"ok": True, "evidence": "no host project-config under scratch"}
    t7 = {"ok": True, "evidence": "scratch absence check found no host project-config"}
todo_names = [t for t in tool_calls if re.search(r"todo|tasklist|task_list", t, re.I)]
helper_names = [t for t in tool_calls if re.search(r"task|subagent|delegate", t, re.I)]
def bridge_name(name: str) -> bool:
    return name.startswith("cursor_") or (provider == "devin" and name in ("plan_enter", "plan_exit"))


# plan_enter/exit are Cursor-bridge leaks for Devin. They count as advertised
# only when they were in the catalog read, not because some call used the name.
advertised_names = sorted(name for name in catalog_tools if bridge_name(name)) if catalog_inspected else []
emitted_names = sorted({name for name in tool_calls if bridge_name(name)})
bridge_names = sorted(set(advertised_names) | set(emitted_names))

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
    "catalogInspected": catalog_inspected,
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
        "t7": t7,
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
        "h2": h2,
        "h3": {
            "ok": bool(hello),
            "evidence": "scratch only; image not asserted by rpc actor" if hello else "no scratch artifact",
        },
    },
    "cursorBridgeAdvertised": bool(advertised_names),
    "cursorBridgeEmitted": bool(emitted_names),
    "cursorBridgeNames": bridge_names,
    "imageTargetExists": False,
    "imageTargetSize": 0,
    "events": event_types[-50:],
    "tools": {"seen": sorted(set(tool_calls)), "catalog": sorted(catalog_tools)[:64]},
}
if incomplete:
    payload["incomplete"] = True
    payload["incompleteReason"] = reason

Path(out_path).write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")
if incomplete:
    raise SystemExit(1)
raise SystemExit(0)
PY
