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

BIN="$HOST"
if ! command -v "$BIN" >/dev/null 2>&1; then
  self_verify_write_incomplete \
    "$RUN_DIR/report.json" \
    "host binary '$BIN' not on PATH; wire with ./scripts/ocp-dev.sh run $HOST" \
    "$HOST" "$PROVIDER"
  exit 0
fi

PROMPT_FILE="$ROOT/eval/self-verify/$PROVIDER/prompt.md"
WORK="$(mktemp -d "/tmp/ocp-${PROVIDER}-self-verify-XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
ACTOR_REPORT="$RUN_DIR/actor.json"

set +e
bash "$ROOT/scripts/self-verify/actors/rpc-ui.sh" \
  --host "$HOST" --provider "$PROVIDER" --work "$WORK" \
  --prompt-file "$PROMPT_FILE" --log "$RUN_DIR/debug.log" \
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

python3 - "$RUN_DIR/report.json" "$HOST" "$PROVIDER" "$ACTOR_REPORT" "$WORK" <<'PY'
import json, sys
from pathlib import Path
report_path, host, provider, actor_path, work = sys.argv[1:6]
actor = json.loads(Path(actor_path).read_text(encoding="utf-8"))
payload = {
    "host": host,
    "provider": provider,
    "scratch": work,
    "capabilities": actor.get("capabilities") or {
        "ask": True, "plan": provider == "cursor", "todoList": True,
        "helper": True, "imageSave": provider == "cursor",
    },
    "steps": actor.get("steps") or {},
    "actor": actor.get("actor") or {"ask": [], "plan": []},
    "cursorBridgeAdvertised": actor.get("cursorBridgeAdvertised", False),
    "cursorBridgeEmitted": actor.get("cursorBridgeEmitted", False),
    "imageTargetExists": actor.get("imageTargetExists", False),
    "imageTargetSize": actor.get("imageTargetSize", 0),
}
if actor.get("incomplete"):
    payload["incomplete"] = True
    payload["incompleteReason"] = actor.get("incompleteReason") or "rpc actor incomplete"
Path(report_path).write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")
PY
