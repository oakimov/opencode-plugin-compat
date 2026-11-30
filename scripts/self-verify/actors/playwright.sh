#!/usr/bin/env bash
# DSH extension point — not a bundled ready-to-run actor.
#
# OCP does not ship a Playwright or headless DSH runner. Operators who need a
# live dsh eval must supply one of:
#   SELF_VERIFY_DSH_HEADLESS=<script>   # preferred headless profile runner
#   SELF_VERIFY_PLAYWRIGHT=1 and SELF_VERIFY_PLAYWRIGHT_BIN=<runner>
# Until then the dsh driver records incomplete (supported host, unsupported
# bundled automation).
set -euo pipefail

OUT="" BIN="" PROVIDER="" WORK="" PROMPT_FILE="" LOG=""
ARGS=("$@")
while [[ $# -gt 0 ]]; do
  case "$1" in
    --out) OUT="$2"; shift 2 ;;
    --bin) BIN="$2"; shift 2 ;;
    --provider) PROVIDER="$2"; shift 2 ;;
    --work) WORK="$2"; shift 2 ;;
    --prompt-file) PROMPT_FILE="$2"; shift 2 ;;
    --log) LOG="$2"; shift 2 ;;
    --host) shift 2 ;;
    *) shift ;;
  esac
done

if [[ -n "${SELF_VERIFY_DSH_HEADLESS:-}" ]]; then
  [[ -x "${SELF_VERIFY_DSH_HEADLESS}" || -f "${SELF_VERIFY_DSH_HEADLESS}" ]] || {
    echo "playwright actor: SELF_VERIFY_DSH_HEADLESS is not a runnable script" >&2
    exit 1
  }
  exec bash "$SELF_VERIFY_DSH_HEADLESS" --bin "$BIN" --provider "$PROVIDER" --work "$WORK" --out "$OUT" --prompt-file "$PROMPT_FILE" --log "$LOG"
fi

if [[ "${SELF_VERIFY_PLAYWRIGHT:-}" == "1" ]]; then
  if [[ -z "${SELF_VERIFY_PLAYWRIGHT_BIN:-}" ]]; then
    echo "playwright actor: SELF_VERIFY_PLAYWRIGHT=1 requires SELF_VERIFY_PLAYWRIGHT_BIN" >&2
    exit 1
  fi
  export SELF_VERIFY_ACTOR_OUT="$OUT"
  export SELF_VERIFY_DSH_BIN="$BIN"
  export SELF_VERIFY_PROVIDER="$PROVIDER"
  export SELF_VERIFY_WORK="$WORK"
  exec "$SELF_VERIFY_PLAYWRIGHT_BIN" "${ARGS[@]}"
fi

echo "dsh actor: extension point only — set SELF_VERIFY_DSH_HEADLESS or SELF_VERIFY_PLAYWRIGHT=1 + SELF_VERIFY_PLAYWRIGHT_BIN" >&2
exit 1
