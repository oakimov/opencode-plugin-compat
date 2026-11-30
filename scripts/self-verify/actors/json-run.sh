#!/usr/bin/env bash
# Clone-host headless JSON run auto-actor (mimo/kilo run --format json --auto).
# Ask/plan are denied in non-interactive run rules → reported as unavailable
# (capabilities ask/plan false) so the scorer skips those rows instead of hanging.
#
# Session ids stay in memory only. Tool evidence is redacted before any on-disk
# actor report. Host --auto inherits live credentials: operators must confine
# the process (see SELF_VERIFY_I_ACCEPT_UNSANDBOXED).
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
python3 - "$BIN" "$HOST" "$PROVIDER" "$WORK" "$PROMPT_FILE" "$LOG" "$OUT" "$MODEL" <<'PY'
import json, os, re, subprocess, sys, time
from pathlib import Path

# Shell passes bin, host, provider, work, prompt, log, out, model. argv[0] is "-".
if len(sys.argv) != 9:
    raise SystemExit(f"json-run: expected 8 arguments, got {len(sys.argv) - 1}")
bin_path, host, provider, work, prompt_file, log_path, out_path, model = sys.argv[1:]
prompt = Path(prompt_file).read_text(encoding="utf-8")
timeout_s = int(os.environ.get("SELF_VERIFY_RUN_TIMEOUT", "480"))
stderr_path = Path(work) / "stderr.log"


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


def is_tool_execution(ev: dict) -> bool:
    typ = str(ev.get("type") or "")
    if typ in ("tool", "tool_use", "tool-call", "tool_call"):
        return True
    part = ev.get("part")
    return isinstance(part, dict) and part.get("type") == "tool"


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
        tail = re.sub(r"\bcount=\d+\b", " ", tail)
        tail = tail.replace("names=", " ")
        names = [
            part
            for part in re.split(r"[\s,]+", tail.strip())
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
    cmd = [bin_path, "run", "--format", "json", "--auto", "--dir", work, "--model", model]
    if session_id:
        cmd.extend(["--session", session_id])
    cmd.extend(["--", message])
    # Prefer timeout(1) when available.
    if subprocess.call(["bash", "-lc", "command -v timeout >/dev/null"], stdout=subprocess.DEVNULL) == 0:
        cmd = ["timeout", str(timeout_s), *cmd]
    proc = subprocess.run(
        cmd,
        capture_output=True,
        text=True,
        env=os.environ.copy(),
        cwd=work,
    )
    stderr_path.write_text(
        (stderr_path.read_text(encoding="utf-8", errors="replace") if stderr_path.exists() else "")
        + (proc.stderr or ""),
        encoding="utf-8",
        errors="replace",
    )
    return proc.returncode, parse_events(proc.stdout or ""), proc.stdout or ""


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
    if name:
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

if note_extract_tools(Path(log_path).read_text(encoding="utf-8", errors="replace"), catalog):
    catalog_inspected = True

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

config_hits = project_config_hits(Path(work), host)
if config_hits:
    listed = ", ".join(config_hits)
    h2 = {"ok": False, "evidence": f"host project-config under scratch: {listed}"}
    t7 = {"ok": False, "evidence": f"scratch absence check failed: {listed}"}
else:
    h2 = {"ok": True, "evidence": "no host project-config under scratch"}
    t7 = {"ok": True, "evidence": "scratch absence check found no host project-config"}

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
        "p3": {
            "ok": True if tools else False,
            "evidence": "tools from host events" if tools else "no tools to check against catalog",
        },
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
