#!/usr/bin/env bash
# pi / omp self-verify driver via --mode rpc + extension_ui auto-actor.
set -euo pipefail

PROVIDER="" HOST="" RUN_DIR="" ROOT=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --provider) PROVIDER="$2"; shift 2 ;;
    --host) HOST="$2"; shift 2 ;;
    --run-dir) RUN_DIR="$2"; shift 2 ;;
    --root) ROOT="$2"; shift 2 ;;
    *) echo "pi-family driver: unknown $1" >&2; exit 2 ;;
  esac
done

# shellcheck source=scripts/self-verify/common.sh
source "$ROOT/scripts/self-verify/common.sh"

BIN=""
if ! BIN="$(self_verify_resolve_bin "$HOST")"; then
  self_verify_write_incomplete \
    "$RUN_DIR/report.json" \
    "host binary '$HOST' not on PATH (also checked ~/.$HOST/bin); wire with ./scripts/ocp-dev.sh run $HOST" \
    "$HOST" "$PROVIDER"
  exit 0
fi

TRANSIENT="${SELF_VERIFY_TRANSIENT:-$RUN_DIR}"
PROMPT_FILE="$TRANSIENT/prompt.md"
self_verify_build_prompt "$PROVIDER" "$PROMPT_FILE"
WORK="$(mktemp -d "${TRANSIENT}/scratch-XXXXXX")"
chmod 0700 "$WORK"
ACTOR_REPORT="$TRANSIENT/actor.json"

set +e
self_verify_run_child bash "$ROOT/scripts/self-verify/actors/rpc-ui.sh" \
  --host "$HOST" --provider "$PROVIDER" --work "$WORK" \
  --prompt-file "$PROMPT_FILE" --log "$TRANSIENT/debug.log" \
  --out "$ACTOR_REPORT" --bin "$BIN"
rpc=$?
set -e

if [[ "$rpc" -ne 0 ]]; then
  self_verify_write_incomplete \
    "$RUN_DIR/report.json" \
    "pi-family RPC auto-actor failed for $HOST (exit $rpc)" \
    "$HOST" "$PROVIDER"
  exit 0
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
payload = {
    "host": host,
    "provider": provider,
    "model": actor.get("model"),
    "capabilities": actor.get("capabilities") or {
        "ask": True, "plan": provider == "cursor", "todoList": False,
        "helper": False, "imageSave": False,
    },
    "steps": actor.get("steps") or {},
    "actor": actor.get("actor") or {"ask": [], "plan": []},
    "followUp": actor.get("followUp"),
    "catalogInspected": actor.get("catalogInspected", False),
    "cursorBridgeAdvertised": actor.get("cursorBridgeAdvertised", False),
    "cursorBridgeEmitted": actor.get("cursorBridgeEmitted", False),
    "cursorBridgeNames": actor.get("cursorBridgeNames") or [],
    "imageTargetExists": actor.get("imageTargetExists", False),
    "imageTargetSize": actor.get("imageTargetSize", 0),
    "tools": actor.get("tools"),
}
if actor.get("incomplete"):
    payload["incomplete"] = True
    payload["incompleteReason"] = actor.get("incompleteReason") or "rpc actor incomplete"
Path(report_path).write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")
PY
