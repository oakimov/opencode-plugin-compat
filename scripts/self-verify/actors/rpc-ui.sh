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
    bufsize=0,
    env=env,
    cwd=work,
    start_new_session=True,  # own process group for cancellation
)
assert proc.stdin and proc.stdout and proc.stderr
pgid = os.getpgid(proc.pid)

ask_answers = []
plan_outcomes = []
plan_phase = 0
event_types = []
catalog_tools: set[str] = set()
catalog_inspected = False
tool_calls: list[str] = []
tool_events: list[tuple[str, dict]] = []
CALL_ID_KEYS = ("callID", "callId", "call_id", "toolCallId", "tool_call_id")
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
    if stopping or proc.poll() is not None or proc.stdin is None:
        return
    proc.stdin.write((json.dumps(obj) + "\n").encode())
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
        # plan_phase starts at 0, so `plan_phase >= 0` is true for every confirm.
        # Only a plan or mode dialog is a plan review. Anything else is confirmed
        # and is not stored as an approved or declined plan.
        if "plan" in title or "mode" in title:
            confirmed = plan_phase == 0
            plan_outcomes.append({"outcome": "approved" if confirmed else "declined"})
            if confirmed:
                plan_phase = 1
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


def plan_tool_hits(root: Path, host_name: str) -> list[str]:
    """Relative plan-tool artifacts under scratch. Never absolute paths.

    The host's own project directory at the scratch root is startup state.
    A `plans` directory inside it, or some other host's project directory, is
    an H2 hit. T7 does not reuse this list.
    """
    names = set(PROJECT_CONFIG_DIRS.get(host_name, (".opencode",)))
    if host_name == "mimo":
        own = {".mimocode"}
    elif host_name == "kilo":
        own = {".kilo", ".kilocode"}
    elif host_name in ("pi", "omp", "dsh"):
        own = {f".{host_name}"}
    else:
        own = set()
    found: list[str] = []
    for dirpath, dirnames, _files in os.walk(root):
        base = Path(dirpath)
        rel_dir = base.relative_to(root).as_posix()
        if rel_dir == ".":
            rel_dir = ""
        parent_name = Path(rel_dir).name if rel_dir else ""
        kept: list[str] = []
        for entry in dirnames:
            if entry == ".ocp-sv-state":
                continue
            rel = f"{rel_dir}/{entry}" if rel_dir else entry
            under_project = parent_name in names or rel in names
            if entry == "plans" and under_project:
                found.append(rel)
                continue
            if entry in names and rel not in own:
                found.append(rel)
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


def emitted_tool_names(text: str) -> dict[str, str]:
    """Provider `exec: EMITTED tool-call toolCallId=… toolName=…` lines, last name per id."""
    found: dict[str, str] = {}
    for match in re.finditer(
        r"exec:\s*EMITTED tool-call\s+toolCallId=(\S+)\s+toolName=(\S+)",
        text,
    ):
        name = match.group(2).strip()
        if name:
            found[match.group(1)] = name
    return found


def joined_tool_name(host_name: str, ev: dict, emitted: dict[str, str]) -> str:
    """Advertised name for this execution. See json-run.sh for the join rule."""
    part = ev.get("part") if isinstance(ev.get("part"), dict) else None
    explicit: list[str] = []
    generic: list[str] = []
    for container in (part, ev):
        if not isinstance(container, dict):
            continue
        for key in CALL_ID_KEYS:
            val = container.get(key)
            if isinstance(val, str) and val.strip():
                explicit.append(val.strip())
        val = container.get("id")
        if isinstance(val, str) and val.strip():
            generic.append(val.strip())
    for cid in explicit or generic:
        emitted_name = emitted.get(cid)
        if emitted_name:
            return emitted_name
    return host_name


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

# Bytes already taken off the pipe stay here. select() cannot see them, so a
# second JSON line in the same write must be returned without waiting for idle.
stdout_buf = b""


def read_stdout_line(timeout: float) -> str | None:
    """One stdout line, None on timeout, or '' on EOF."""
    global stdout_buf
    deadline_at = time.time() + timeout
    while b"\n" not in stdout_buf:
        remaining = deadline_at - time.time()
        if remaining <= 0:
            return None
        ready, _, _ = select.select([proc.stdout], [], [], remaining)
        if not ready:
            return None
        chunk = os.read(proc.stdout.fileno(), 65536)
        if not chunk:
            if not stdout_buf:
                return ""
            line, stdout_buf = stdout_buf, b""
            return line.decode("utf-8", "replace")
        stdout_buf += chunk
    raw, stdout_buf = stdout_buf.split(b"\n", 1)
    return raw.decode("utf-8", "replace")


follow_up_sent = False
idle_rounds = 0
try:
    while time.time() < deadline and not stopping:
        line = read_stdout_line(1.0)
        if line is None:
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
        if line == "":
            break
        idle_rounds = 0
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
            part = msg.get("part") if isinstance(msg.get("part"), dict) else None
            if part and isinstance(part.get("tool"), str):
                name = part.get("tool")
            if isinstance(name, str):
                tool_calls.append(name)
                tool_events.append((name, msg))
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
        stderr = proc.stderr.read().decode("utf-8", "replace")[-4000:]
except Exception:
    pass

Path(log_path).write_text(
    Path(log_path).read_text(encoding="utf-8", errors="replace") + ("\n" + stderr if stderr else ""),
    encoding="utf-8",
    errors="replace",
)

hello = list(Path(work).rglob("hello.txt"))[:3]
plan_hits = plan_tool_hits(Path(work), host)
if plan_hits:
    listed = ", ".join(plan_hits)
    h2 = {"ok": False, "evidence": f"plan-tool project-config under scratch: {listed}"}
else:
    h2 = {"ok": True, "evidence": "no plan-tool project-config under scratch"}
# T7 is continuation and tool-name integrity. Judge the provider's emitted
# name when the host event's call id matches an EMITTED tool-call; otherwise
# the host name. A name absent from the advertised catalog is guessed.
log_text = Path(log_path).read_text(encoding="utf-8", errors="replace")
emitted_by_id = emitted_tool_names(log_text)
judged = [joined_tool_name(name, ev, emitted_by_id) for name, ev in tool_events]
guessed = sorted(
    set(judged)
    if not catalog_inspected
    else {name for name in judged if name not in catalog_tools}
) if judged else []
if guessed:
    listed = ", ".join(guessed)
    t7 = {"ok": False, "evidence": f"guessed or unadvertised tool name: {listed}"}
    p3 = {"ok": False, "evidence": f"emitted tool not in advertised catalog: {listed}"}
elif tool_calls and catalog_inspected:
    t7 = {"skipped": True, "evidence": "no plan continuation or guessed tool name"}
    p3 = {"ok": True, "evidence": "emitted tools belong to the advertised catalog"}
else:
    t7 = {"skipped": True, "evidence": "no plan continuation or guessed tool name"}
    p3 = {"ok": False, "evidence": "no tool calls to validate"}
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
        "t2": (
            {
                "blocked": True,
                "failures": [],
                "evidence": (
                    f"rpc exit={proc.returncode}; actor stopped the host before a schema check"
                ),
            }
            if proc.returncode in (-signal.SIGTERM, -signal.SIGKILL, None)
            else {
                "ok": not incomplete and proc.returncode == 0,
                "failures": [],
                "evidence": f"rpc exit={proc.returncode}; events={len(event_types)}",
            }
        ),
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
        "p3": p3,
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
