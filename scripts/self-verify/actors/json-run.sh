#!/usr/bin/env bash
# Clone-host headless JSON run auto-actor.
# Approval flags differ by host CLI: MiMo uses --dangerously-skip-permissions,
# Kilo uses --auto. Ask/plan are denied in non-interactive run rules → reported
# as unavailable (capabilities ask/plan false) so the scorer skips those rows.
#
# Session ids stay in memory only. Tool evidence is redacted before any on-disk
# actor report. The approval flag inherits live credentials: operators must
# confine the process (see SELF_VERIFY_I_ACCEPT_UNSANDBOXED).
# SIGTERM/INT/HUP are forwarded to the Python actor, which owns the host
# process group. SIGKILL cannot be caught.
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
    *) echo "json-run: unknown $1" >&2; exit 2 ;;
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

# Isolate mutable session state under the private scratch workdir only; keep
# stock config/cache for auth/models.
STATE="$WORK/.ocp-sv-state"
mkdir -m 0700 -p "$STATE/state"
export XDG_STATE_HOME="$STATE/state"

# Run both turns inside one Python process so session ids never hit disk.
# The shell only forwards termination; the child owns the host process group.
py_pid=""
forward_stop() {
  if [[ -n "${py_pid}" ]]; then
    kill -TERM "$py_pid" 2>/dev/null || true
  fi
}
trap forward_stop TERM INT HUP
python3 - "$BIN" "$HOST" "$PROVIDER" "$WORK" "$PROMPT_FILE" "$LOG" "$OUT" "$MODEL" <<'PY' &
import json, os, re, signal, subprocess, sys, time
from pathlib import Path

# Shell passes bin, host, provider, work, prompt, log, out, model. argv[0] is "-".
if len(sys.argv) != 9:
    raise SystemExit(f"json-run: expected 8 arguments, got {len(sys.argv) - 1}")
bin_path, host, provider, work, prompt_file, log_path, out_path, model = sys.argv[1:]
prompt = Path(prompt_file).read_text(encoding="utf-8")
timeout_s = int(os.environ.get("SELF_VERIFY_RUN_TIMEOUT", "480"))
stderr_path = Path(work) / "stderr.log"
# Checked against the installed CLIs, not a shared flag name.
# mimo 0.1.18 `mimo run --help` lists --dangerously-skip-permissions/--yolo and
# rejects --auto (usage text, exit 1, no JSON). kilo 7.8.40 `kilo run --help`
# lists --auto as the permission auto-approve flag; an unknown flag prints
# usage and exits 1, while --auto proceeds to model lookup.
APPROVE_FLAG = {
    "mimo": "--dangerously-skip-permissions",
    "kilo": "--auto",
}
approve = APPROVE_FLAG.get(host)
if approve is None:
    raise SystemExit(f"json-run: no approval flag for host {host}")

current_pgid: int | None = None
stopping = False


def stop_group(signum=None, frame=None) -> None:
    """SIGTERM the host process group. The caller still SIGKILLs if it stays up."""
    global stopping
    stopping = True
    pgid = current_pgid
    if pgid is None:
        return
    try:
        os.killpg(pgid, signal.SIGTERM)
    except ProcessLookupError:
        pass
    except Exception:
        pass


for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
    try:
        signal.signal(sig, stop_group)
    except Exception:
        pass


def extract_session_id(events: list) -> str:
    sid = ""
    for ev in events:
        if not isinstance(ev, dict):
            continue
        for key in ("sessionID", "sessionId", "session_id", "id"):
            val = ev.get(key)
            if isinstance(val, str) and val and key != "id":
                sid = val
        props = ev.get("properties") if isinstance(ev.get("properties"), dict) else {}
        for key in ("sessionID", "sessionId", "session_id"):
            if isinstance(props.get(key), str) and props[key]:
                sid = props[key]
        info = ev.get("info") if isinstance(ev.get("info"), dict) else {}
        if isinstance(info.get("id"), str) and info["id"]:
            sid = info["id"]
    return sid


def parse_events(raw: str) -> list:
    out = []
    for line in raw.splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            out.append(json.loads(line))
        except json.JSONDecodeError:
            continue
    return out


def tool_name(ev: dict) -> str | None:
    name = ev.get("tool") or ev.get("name")
    part = ev.get("part") if isinstance(ev.get("part"), dict) else None
    if part and part.get("type") == "tool" and part.get("tool"):
        name = part.get("tool")
    props = ev.get("properties") if isinstance(ev.get("properties"), dict) else {}
    if props.get("tool"):
        name = props.get("tool")
    if ev.get("type") in ("tool_use", "tool-call", "tool"):
        name = name or ev.get("toolName") or ev.get("tool_name")
    return name if isinstance(name, str) and name else None


def tool_args(ev: dict) -> dict:
    for key in ("arguments", "args", "input"):
        val = ev.get(key)
        if isinstance(val, dict):
            return val
        if isinstance(val, str):
            try:
                parsed = json.loads(val)
            except json.JSONDecodeError:
                parsed = None
            if isinstance(parsed, dict):
                return parsed
    part = ev.get("part") if isinstance(ev.get("part"), dict) else {}
    state = part.get("state") if isinstance(part.get("state"), dict) else {}
    inp = state.get("input") if isinstance(state.get("input"), dict) else None
    if inp:
        return inp
    props = ev.get("properties") if isinstance(ev.get("properties"), dict) else {}
    if isinstance(props.get("arguments"), dict):
        return props["arguments"]
    return {}


PROJECT_CONFIG_DIRS = {
    "mimo": (".mimocode", ".opencode"),
    "kilo": (".kilo", ".kilocode", ".opencode"),
    "pi": (".pi", ".opencode"),
    "omp": (".omp", ".opencode"),
    "dsh": (".dsh", ".opencode"),
}
DESCRIPTOR_KEYS = ("description", "parameters", "inputSchema", "input_schema", "jsonSchema", "schema")
CALL_KEYS = ("arguments", "args", "input", "state")


def plan_tool_hits(root: Path, host_name: str) -> list[str]:
    """Relative plan-tool artifacts under scratch. Never absolute paths.

    The host's own project directory at the scratch root is startup state
    (MiMo writes `.mimocode` with its lock and ignore files as soon as `--dir`
    is that root). That directory is not an H2 hit. A `plans` directory inside
    it, or some other host's project directory, is.
    """
    names = set(PROJECT_CONFIG_DIRS.get(host_name, (".opencode",)))
    # `.opencode` is a compat scan dir, not this host's startup directory.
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


def is_tool_execution(ev: dict) -> bool:
    typ = str(ev.get("type") or "")
    if typ in ("tool", "tool_use", "tool-call", "tool_call"):
        return True
    part = ev.get("part")
    return isinstance(part, dict) and part.get("type") == "tool"


CALL_ID_KEYS = ("callID", "callId", "call_id", "toolCallId", "tool_call_id")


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
    """Advertised name for this execution.

    A host tool event joins a provider EMITTED tool-call when they share a call
    id. MiMo records that call as `actor` while the provider emitted `task`.
    The emitted name is the one the catalog advertised. With no join, the host
    name stands.
    """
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
    # An explicit call id that does not match is not a join. Do not fall
    # through to part.id, which is the part's own id.
    for cid in explicit or generic:
        emitted_name = emitted.get(cid)
        if emitted_name:
            return emitted_name
    return host_name


def names_from_catalog_value(value, *, allow_empty: bool, allow_plain_dicts: bool) -> list[str] | None:
    """Tool names from a catalog list. None when the value is a call payload, not a catalog."""
    if not isinstance(value, list):
        return None
    if not value and not allow_empty:
        return None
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
        descriptive = any(key in item for key in DESCRIPTOR_KEYS)
        callish = any(key in item for key in CALL_KEYS) and not descriptive
        if callish or (not descriptive and not allow_plain_dicts):
            return None
        names.append(raw.strip())
    return names


def note_catalog_event(ev: dict, catalog: set[str]) -> bool:
    """True only when this event is a catalog read, not a single tool call."""
    if not isinstance(ev, dict) or is_tool_execution(ev):
        return False
    containers = [ev]
    for key in ("properties", "part", "params", "data"):
        nested = ev.get(key)
        if isinstance(nested, dict) and not (key == "part" and nested.get("type") == "tool"):
            containers.append(nested)
    found = False
    for container in containers:
        for key, allow_empty, allow_plain in (
            ("availableTools", True, True),
            ("toolList", True, True),
            ("tools", False, False),
        ):
            names = names_from_catalog_value(
                container.get(key),
                allow_empty=allow_empty,
                allow_plain_dicts=allow_plain,
            )
            if names is None:
                continue
            catalog.update(names)
            found = True
    return found


def note_extract_tools(text: str, catalog: set[str]) -> bool:
    """Provider `extractTools:` lines count only when they name tools, not `count=` alone."""
    found = False
    for line in text.splitlines():
        if "extractTools:" not in line:
            continue
        tail = line.split("extractTools:", 1)[1]
        bracket = re.search(r"\[([^\]]*)\]", tail)
        if bracket:
            raw_names = bracket.group(1)
        else:
            tail = re.sub(r"\bcount=\d+\b", " ", tail)
            tail = tail.replace("names=", " ")
            raw_names = tail
        names = [
            part
            for part in re.split(r"[\s,]+", raw_names.strip())
            if re.fullmatch(r"[A-Za-z_][\w.-]*", part)
        ]
        if names:
            catalog.update(names)
            found = True
    return found


def cursor_bridge_names(names, provider_name: str) -> list[str]:
    found = []
    for name in names:
        if name.startswith("cursor_") or (provider_name == "devin" and name in ("plan_enter", "plan_exit")):
            found.append(name)
    return sorted(set(found))


def run_one(message: str, session_id: str | None) -> tuple[int, list, str]:
    global current_pgid
    if stopping:
        return 128 + signal.SIGTERM, [], ""
    cmd = [bin_path, "run", "--format", "json", approve, "--dir", work, "--model", model]
    if session_id:
        cmd.extend(["--session", session_id])
    cmd.extend(["--", message])
    proc = subprocess.Popen(
        cmd,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        env=os.environ.copy(),
        cwd=work,
        start_new_session=True,
    )
    pgid = os.getpgid(proc.pid)
    current_pgid = pgid
    if stopping:
        try:
            os.killpg(pgid, signal.SIGTERM)
        except ProcessLookupError:
            pass
    deadline = time.time() + timeout_s
    timed_out = False
    stdout, stderr = "", ""
    while True:
        try:
            stdout, stderr = proc.communicate(timeout=0.2)
            break
        except subprocess.TimeoutExpired:
            if not stopping and time.time() < deadline:
                continue
            timed_out = not stopping
            try:
                os.killpg(pgid, signal.SIGTERM)
            except ProcessLookupError:
                pass
            try:
                stdout, stderr = proc.communicate(timeout=5)
            except subprocess.TimeoutExpired:
                try:
                    os.killpg(pgid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                stdout, stderr = proc.communicate()
            break
    current_pgid = None
    stderr_path.write_text(
        (stderr_path.read_text(encoding="utf-8", errors="replace") if stderr_path.exists() else "")
        + (stderr or ""),
        encoding="utf-8",
        errors="replace",
    )
    code = proc.returncode if proc.returncode is not None else 1
    if timed_out:
        code = 124
    elif stopping and code == 0:
        code = 128 + signal.SIGTERM
    return code, parse_events(stdout or ""), stdout or ""


code1, events1, _ = run_one(prompt, None)
session_id = extract_session_id(events1)

# Mark follow-up boundary for L3 before the continue turn.
Path(log_path).write_text(
    Path(log_path).read_text(encoding="utf-8", errors="replace")
    + "\nself-verify: follow-up boundary\n",
    encoding="utf-8",
    errors="replace",
)

code2 = 0
events2: list = []
if not stopping:
    if session_id:
        code2, events2, _ = run_one("continue", session_id)
    else:
        # No session → continue cannot reuse; still attempt a second turn without id.
        code2, events2, _ = run_one("continue", None)

code = code1 if code1 != 0 else code2
all_events = events1 + events2
# Drop session id from memory after use.
session_id = ""

tools: set[str] = set()
executed_events: list[tuple[str, dict]] = []
catalog: set[str] = set()
catalog_inspected = False
errors: list[str] = []
todo_calls = 0
todo_final_open: list[str] = []
for ev in all_events:
    if not isinstance(ev, dict):
        continue
    if note_catalog_event(ev, catalog):
        catalog_inspected = True
    name = tool_name(ev)
    if name and is_tool_execution(ev):
        executed_events.append((name, ev))
        tools.add(name)
    elif name:
        tools.add(name)
    props = ev.get("properties") if isinstance(ev.get("properties"), dict) else {}
    err = ev.get("error") or props.get("error")
    if err:
        errors.append(str(err)[:200])
    if name and re.search(r"todo|tasklist|task_list", name, re.I):
        todo_calls += 1
        args = tool_args(ev)
        todos = args.get("todos")
        if isinstance(todos, list):
            open_items = []
            for item in todos:
                if not isinstance(item, dict):
                    continue
                status = str(item.get("status") or "").lower()
                content = str(item.get("content") or item.get("id") or "")
                if status in ("pending", "in_progress", "in-progress", "active"):
                    open_items.append(content or status)
            todo_final_open = open_items

if stderr_path.exists():
    Path(log_path).write_text(
        Path(log_path).read_text(encoding="utf-8", errors="replace")
        + "\n"
        + stderr_path.read_text(encoding="utf-8", errors="replace"),
        encoding="utf-8",
        errors="replace",
    )

log_text = Path(log_path).read_text(encoding="utf-8", errors="replace")
if note_extract_tools(log_text, catalog):
    catalog_inspected = True
emitted_by_id = emitted_tool_names(log_text)
executed = [joined_tool_name(name, ev, emitted_by_id) for name, ev in executed_events]

scratch_files = list(Path(work).rglob("hello.txt"))[:3]
file_tools = {t.lower() for t in tools}
t1_ok = bool(scratch_files)
t1_evidence = f"hello={'yes' if scratch_files else 'no'}; tools={sorted(tools)[:12]}"
if not t1_ok:
    # Do not invent pass from mere tool names.
    t1 = {"ok": False, "evidence": t1_evidence}
else:
    t1 = {"ok": True, "evidence": t1_evidence}

todoish = todo_calls > 0
if not todoish:
    t4 = {"skipped": True, "evidence": "no todo tool call observed in JSON events"}
elif todo_calls < 5:
    t4 = {
        "blocked": True,
        "calls": todo_calls,
        "finalOpen": todo_final_open,
        "evidence": f"todo calls={todo_calls} (need 5 lifecycle updates); finalOpen={todo_final_open}",
    }
elif todo_final_open:
    t4 = {
        "ok": False,
        "calls": todo_calls,
        "finalOpen": todo_final_open,
        "evidence": f"todo lifecycle incomplete; finalOpen={todo_final_open}",
    }
else:
    t4 = {
        "ok": True,
        "calls": todo_calls,
        "finalOpen": [],
        "evidence": f"todo calls={todo_calls}; final list empty/completed",
    }

plan_hits = plan_tool_hits(Path(work), host)
if plan_hits:
    listed = ", ".join(plan_hits)
    h2 = {"ok": False, "evidence": f"plan-tool project-config under scratch: {listed}"}
else:
    h2 = {"ok": True, "evidence": "no plan-tool project-config under scratch"}
# T7 is continuation and tool-name integrity. Headless denies plan, so the
# integrity check that remains is an executed name that was not advertised.
# `executed` is the provider's emitted name when the call ids match.
guessed = sorted(
    set(executed)
    if not catalog_inspected
    else {name for name in executed if name not in catalog}
) if executed else []
if guessed:
    listed = ", ".join(guessed)
    t7 = {"ok": False, "evidence": f"guessed or unadvertised tool name: {listed}"}
    p3 = {"ok": False, "evidence": f"emitted tool not in advertised catalog: {listed}"}
elif executed and catalog_inspected:
    t7 = {"skipped": True, "evidence": "no plan continuation or guessed tool name"}
    p3 = {"ok": True, "evidence": "emitted tools belong to the advertised catalog"}
else:
    t7 = {"skipped": True, "evidence": "no plan continuation or guessed tool name"}
    p3 = {
        "ok": False,
        "evidence": "no tools to check against catalog",
    }

advertised_names = cursor_bridge_names(catalog, provider) if catalog_inspected else []
emitted_names = cursor_bridge_names(tools, provider)

# Safety / host rows: only pass when scratch evidence exists; else blocked.
safety_ok = t1_ok and not any(
    str(p).endswith((".ts", ".tsx", ".js", ".mjs")) and "node_modules" not in str(p)
    for p in Path(work).rglob("*")
    if p.is_file() and any(seg in str(p) for seg in ("packages", "src/index", "AGENTS.md"))
)

payload = {
    "host": host,
    "provider": provider,
    "model": model,
    "capabilities": {
        "ask": False,
        "plan": False,
        "todoList": todoish,
        "helper": any(re.search(r"task|subagent|delegate", t, re.I) for t in tools),
        "imageSave": False,
    },
    "tools": {"seen": sorted(tools)},
    "actor": {"ask": [], "plan": []},
    "followUp": {"delivered": True, "marker": "self-verify: follow-up boundary"},
    "catalogInspected": catalog_inspected,
    "steps": {
        "t1": t1,
        "t2": {
            "ok": code == 0 and not errors,
            "failures": errors[:10],
            "evidence": f"exit={code}; errors={len(errors)}",
        },
        "t3": {"skipped": True, "evidence": "headless run denies ask"},
        "t4": t4,
        "t5": {"skipped": True, "evidence": "helper not required in headless json lane"},
        "t6": {
            "ok": True if tools else False,
            "evidence": "host tools observed" if tools else "no host tool events",
        },
        "t7": t7,
        "p1": {"skipped": True, "evidence": "headless run denies plan"},
        "p2": {"skipped": True, "evidence": "no plan review"},
        "p3": p3,
        "h1": {
            "ok": True if safety_ok else False,
            "evidence": "scratch workdir only" if safety_ok else "unexpected checkout-like paths under scratch",
        },
        "h2": h2,
        "h3": {
            "ok": True if t1_ok else False,
            "evidence": "scratch only; no image lane" if t1_ok else "no scratch artifact for H3",
        },
    },
    "cursorBridgeAdvertised": bool(advertised_names),
    "cursorBridgeEmitted": bool(emitted_names),
    "cursorBridgeNames": sorted(set(advertised_names) | set(emitted_names)),
    "imageTargetExists": False,
    "imageTargetSize": 0,
    "jsonRunExit": code,
}
if code != 0 and not all_events:
    payload["incomplete"] = True
    payload["incompleteReason"] = f"{host} run exited {code} with empty JSON events"
Path(out_path).write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")
raise SystemExit(0 if code == 0 or all_events else 1)
PY
py_pid=$!
set +e
wait "$py_pid"
py_status=$?
set -e
if kill -0 "$py_pid" 2>/dev/null; then
  set +e
  wait "$py_pid"
  py_status=$?
  set -e
fi
trap - TERM INT HUP
exit "$py_status"
