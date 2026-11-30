#!/usr/bin/env bash
# mimo / kilo self-verify driver (non-interactive).
# Prefers headless `run --format json` with that host's approval flag
# (json-run actor). Falls back to ACP / tmux when configured.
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

PROMPT_FILE="$RUN_DIR/prompt.md"
self_verify_build_prompt "$PROVIDER" "$PROMPT_FILE"
WORK="$(mktemp -d "${RUN_DIR}/scratch-XXXXXX")"
chmod 0700 "$WORK"
ACTOR_REPORT="$RUN_DIR/actor.json"
: >"$ACTOR_REPORT"

set +e
bash "$ROOT/scripts/self-verify/actors/json-run.sh" \
  --host "$HOST" --provider "$PROVIDER" --work "$WORK" \
  --prompt-file "$PROMPT_FILE" --log "$RUN_DIR/debug.log" \
  --out "$ACTOR_REPORT" --bin "$BIN"
json_code=$?
set -e

if [[ "$json_code" -ne 0 ]]; then
  set +e
  bash "$ROOT/scripts/self-verify/actors/acp.sh" \
    --host "$HOST" --provider "$PROVIDER" --work "$WORK" \
    --prompt-file "$PROMPT_FILE" --log "$RUN_DIR/debug.log" \
    --out "$ACTOR_REPORT" --bin "$BIN"
  acp=$?
  set -e
  if [[ "$acp" -ne 0 ]]; then
    set +e
    bash "$ROOT/scripts/self-verify/actors/tmux-script.sh" \
      --host "$HOST" --provider "$PROVIDER" --work "$WORK" \
      --prompt-file "$PROMPT_FILE" --log "$RUN_DIR/debug.log" \
      --out "$ACTOR_REPORT" --bin "$BIN"
    tmux_code=$?
    set -e
    if [[ "$tmux_code" -ne 0 ]]; then
      self_verify_write_incomplete \
        "$RUN_DIR/report.json" \
        "clone driver: json-run/ACP/tmux unavailable for $HOST" \
        "$HOST" "$PROVIDER"
      exit 0
    fi
  fi
fi

python3 - "$RUN_DIR/report.json" "$HOST" "$PROVIDER" "$ACTOR_REPORT" "$WORK" <<'PY'
import json, sys
from pathlib import Path
report_path, host, provider, actor_path, _work = sys.argv[1:6]
actor = {}
if Path(actor_path).is_file() and Path(actor_path).stat().st_size:
    actor = json.loads(Path(actor_path).read_text(encoding="utf-8"))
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
