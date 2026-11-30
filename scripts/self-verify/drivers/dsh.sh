#!/usr/bin/env bash
# dsh self-verify driver — extension point until an operator supplies a runner.
# Stock OCP does not bundle Playwright or a headless DSH profile for this eval.
set -euo pipefail

PROVIDER="" HOST="" RUN_DIR="" ROOT=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --provider) PROVIDER="$2"; shift 2 ;;
    --host) HOST="$2"; shift 2 ;;
    --run-dir) RUN_DIR="$2"; shift 2 ;;
    --root) ROOT="$2"; shift 2 ;;
    *) echo "dsh driver: unknown $1" >&2; exit 2 ;;
  esac
done

# shellcheck source=scripts/self-verify/common.sh
source "$ROOT/scripts/self-verify/common.sh"

TRANSIENT="${SELF_VERIFY_TRANSIENT:-$RUN_DIR}"
PROMPT_FILE="$TRANSIENT/prompt.md"
self_verify_build_prompt "$PROVIDER" "$PROMPT_FILE"
WORK="$(mktemp -d "${TRANSIENT}/scratch-XXXXXX")"
chmod 0700 "$WORK"
ACTOR_REPORT="$TRANSIENT/actor.json"

DSH_BIN="${DSH_CLI_BIN:-}"
if [[ -z "$DSH_BIN" ]]; then
  if command -v dsh >/dev/null 2>&1; then
    DSH_BIN="$(command -v dsh)"
  fi
fi

if [[ -z "$DSH_BIN" ]]; then
  self_verify_write_incomplete \
    "$RUN_DIR/report.json" \
    "dsh binary not found; set DSH_CLI_BIN to built apps/cli/lib/bin.js and wire via ocp-dev" \
    "$HOST" "$PROVIDER"
  exit 0
fi

if [[ -z "${SELF_VERIFY_DSH_HEADLESS:-}" && "${SELF_VERIFY_PLAYWRIGHT:-}" != "1" ]]; then
  self_verify_write_incomplete \
    "$RUN_DIR/report.json" \
    "dsh is an extension point: set SELF_VERIFY_DSH_HEADLESS=<runner> or SELF_VERIFY_PLAYWRIGHT=1 + SELF_VERIFY_PLAYWRIGHT_BIN (no bundled DSH auto-actor)" \
    "$HOST" "$PROVIDER"
  exit 0
fi

set +e
self_verify_run_child bash "$ROOT/scripts/self-verify/actors/playwright.sh" \
  --host dsh --provider "$PROVIDER" --work "$WORK" \
  --prompt-file "$PROMPT_FILE" --log "$TRANSIENT/debug.log" \
  --out "$ACTOR_REPORT" --bin "$DSH_BIN"
pw=$?
set -e

if [[ "$pw" -ne 0 ]]; then
  self_verify_write_incomplete \
    "$RUN_DIR/report.json" \
    "dsh operator runner failed (exit $pw)" \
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
}
if actor.get("incomplete"):
    payload["incomplete"] = True
    payload["incompleteReason"] = actor.get("incompleteReason") or "dsh actor incomplete"
Path(report_path).write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")
PY
