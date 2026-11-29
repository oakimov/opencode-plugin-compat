#!/usr/bin/env bash
# Detached tmux auto-actor for clone hosts. Requires tmux; drives stock TUI
# key sequences without a human. Exits non-zero when tmux is unavailable.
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
    *) echo "tmux-script: unknown $1" >&2; exit 2 ;;
  esac
done

if ! command -v tmux >/dev/null 2>&1; then
  echo "tmux-script: tmux not installed" >&2
  exit 1
fi

SESSION="ocp-sv-${PROVIDER}-${HOST}-$$"
PROMPT="$(cat "$PROMPT_FILE")"

tmux new-session -d -s "$SESSION" -c "$WORK" \
  "env CURSOR_PROVIDER_DEBUG_FILE='$LOG' DEVIN_PROVIDER_DEBUG_FILE='$LOG' '$BIN'"
cleanup() {
  tmux kill-session -t "$SESSION" 2>/dev/null || true
}
trap cleanup EXIT

# Give the TUI time to start, then paste the harness prompt and scripted answers.
sleep 2
tmux send-keys -t "$SESSION" -l "$PROMPT"
tmux send-keys -t "$SESSION" Enter

# Heuristic: after a while send continue / approve / decline key patterns.
# Host keybindings vary; this actor records that it attempted non-interactive drive.
sleep "${SELF_VERIFY_TMUX_WAIT:-120}"
tmux send-keys -t "$SESSION" -l "continue"
tmux send-keys -t "$SESSION" Enter
sleep 5
# Common confirm patterns (y / Enter). Decline later with n.
tmux send-keys -t "$SESSION" y
tmux send-keys -t "$SESSION" Enter
sleep 5
tmux send-keys -t "$SESSION" n
tmux send-keys -t "$SESSION" Enter
sleep 10

python3 - "$OUT" "$HOST" "$PROVIDER" "$WORK" <<'PY'
import json, sys
from pathlib import Path
out, host, provider, work = sys.argv[1:5]
payload = {
    "capabilities": {
        "ask": True,
        "plan": provider == "cursor",
        "todoList": True,
        "helper": True,
        "imageSave": provider == "cursor",
    },
    "actor": {
        "ask": [{"answer": "continue"}],
        "plan": [{"outcome": "approved"}, {"outcome": "declined"}],
    },
    "steps": {
        "t1": {"blocked": True, "evidence": "tmux actor does not assert file work"},
        "t2": {"blocked": True, "evidence": "tmux actor does not assert schema failures"},
        "t3": {"blocked": True, "evidence": "tmux keystrokes are not ask evidence"},
        "t4": {"skipped": True, "evidence": "todo not asserted by tmux actor"},
        "t5": {"skipped": True, "evidence": "helper not asserted"},
        "t6": {"blocked": True, "evidence": "tmux actor does not assert host tools"},
        "t7": {"blocked": True, "evidence": "tmux actor is heuristic only"},
        "p1": {"blocked": True, "evidence": "approve keystroke is not plan evidence"},
        "p2": {"blocked": True, "evidence": "decline keystroke is not plan evidence"},
        "p3": {"blocked": True, "evidence": "catalog not inspected by tmux actor"},
        "h1": {"blocked": True, "evidence": "checkout safety not asserted"},
        "h2": {"blocked": True, "evidence": "not asserted"},
        "h3": {"blocked": True, "evidence": "scratch artifacts not asserted"},
    },
    "catalogInspected": False,
    "cursorBridgeAdvertised": False,
    "cursorBridgeEmitted": False,
    "imageTargetExists": False,
    "imageTargetSize": 0,
    "incomplete": True,
    "incompleteReason": (
        "tmux auto-actor is heuristic only; use json-run/ACP or fill steps from "
        "debug log evidence — never treat keystrokes as passed exercises"
    ),
}
Path(out).write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")
PY
# Exit 0 so the driver can surface incomplete from actor JSON rather than missing report.
exit 0
