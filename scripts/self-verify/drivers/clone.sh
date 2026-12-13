#!/usr/bin/env bash
# mimo / kilo self-verify driver (non-interactive).
# Prefers headless `run --format json` with that host's approval flag
# (json-run actor). Falls back to an operator-configured ACP runner.
set -euo pipefail

PROVIDER="" HOST="" RUN_DIR="" ROOT=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --provider) PROVIDER="$2"; shift 2 ;;
    --host) HOST="$2"; shift 2 ;;
    --run-dir) RUN_DIR="$2"; shift 2 ;;
    --root) ROOT="$2"; shift 2 ;;
    *) echo "clone driver: unknown $1" >&2; exit 2 ;;
  esac
done

# shellcheck source=scripts/self-verify/common.sh
source "$ROOT/scripts/self-verify/common.sh"

BIN=""
if ! BIN="$(self_verify_resolve_bin "$HOST")"; then
  self_verify_write_incomplete \
    "$RUN_DIR/report.json" \
    "host binary '$HOST' not on PATH (also checked ~/.$HOST/bin); wire with ocp-dev" \
    "$HOST" "$PROVIDER"
  exit 0
fi

TRANSIENT="${SELF_VERIFY_TRANSIENT:-$RUN_DIR}"
PROMPT_FILE="$TRANSIENT/prompt.md"
self_verify_build_prompt "$PROVIDER" "$PROMPT_FILE"
WORK="$(mktemp -d "${TRANSIENT}/scratch-XXXXXX")"
chmod 0700 "$WORK"
ACTOR_REPORT="$TRANSIENT/actor.json"
: >"$ACTOR_REPORT"

set +e
self_verify_run_child bash "$ROOT/scripts/self-verify/actors/json-run.sh" \
  --host "$HOST" --provider "$PROVIDER" --work "$WORK" \
  --prompt-file "$PROMPT_FILE" --log "$TRANSIENT/debug.log" \
  --out "$ACTOR_REPORT" --bin "$BIN"
json_code=$?
set -e

# Prints why the JSON lane is unusable, or nothing when its report can be scored.
json_reason="$(python3 - "$ACTOR_REPORT" "$json_code" <<'PY_ACTOR'
import json, sys
from pathlib import Path
path, code = sys.argv[1:3]
try:
    report = json.loads(Path(path).read_text(encoding="utf-8"))
except (OSError, ValueError):
    report = None
if code == "0" and isinstance(report, dict) and not report.get("incomplete"):
    raise SystemExit(0)
reason = report.get("incompleteReason") if isinstance(report, dict) else None
print(" ".join(str(reason or f"actor exited {code} without a usable report").split()))
PY_ACTOR
)"
if [[ -n "$json_reason" ]]; then
  : >"$ACTOR_REPORT"
  rm -f -- "$TRANSIENT"/debug.log.[0-9]*
  : >"$TRANSIENT/debug.log"
  WORK="$(mktemp -d "${TRANSIENT}/scratch-XXXXXX")"
  set +e
  self_verify_run_child bash "$ROOT/scripts/self-verify/actors/acp.sh" \
    --host "$HOST" --provider "$PROVIDER" --work "$WORK" \
    --prompt-file "$PROMPT_FILE" --log "$TRANSIENT/debug.log" \
    --out "$ACTOR_REPORT" --bin "$BIN"
  acp=$?
  [[ -s "$ACTOR_REPORT" ]] || acp=1
  set -e
  if [[ "$acp" -ne 0 ]]; then
    self_verify_write_incomplete \
      "$RUN_DIR/report.json" \
      "clone driver: JSON lane unusable ($json_reason) and no usable ACP report for $HOST" \
      "$HOST" \
      "$PROVIDER"
    exit 0
  fi
fi

python3 - "$RUN_DIR/report.json" "$HOST" "$PROVIDER" "$ACTOR_REPORT" <<'PY'
import json, sys
from pathlib import Path
report_path, host, provider, actor_path = sys.argv[1:5]
try:
    actor = json.loads(Path(actor_path).read_text(encoding="utf-8"))
    if not isinstance(actor, dict):
        raise ValueError("actor report must be an object")
except (OSError, ValueError):
    actor = {"incomplete": True, "incompleteReason": "missing or malformed actor report"}
# Do not persist the scratch directory. It is a private local path.
payload = {
    "host": host,
    "provider": provider,
    "model": actor.get("model"),
    "capabilities": actor.get("capabilities") or {
        "ask": False, "plan": False, "todoList": False,
        "helper": False, "imageSave": False,
    },
    "steps": actor.get("steps") or {},
    "actor": actor.get("actor") or {"ask": [], "plan": []},
    "tools": actor.get("tools"),
    "followUp": actor.get("followUp"),
    "catalogInspected": actor.get("catalogInspected") is True,
    "cursorBridgeAdvertised": actor.get("cursorBridgeAdvertised", False),
    "cursorBridgeEmitted": actor.get("cursorBridgeEmitted", False),
    "cursorBridgeNames": actor.get("cursorBridgeNames") or [],
    "imageTargetExists": actor.get("imageTargetExists", False),
    "imageTargetSize": actor.get("imageTargetSize", 0),
}
if actor.get("incomplete"):
    payload["incomplete"] = True
    payload["incompleteReason"] = actor.get("incompleteReason") or "clone actor incomplete"
Path(report_path).write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")
PY
