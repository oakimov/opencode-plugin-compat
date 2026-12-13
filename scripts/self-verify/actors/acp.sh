#!/usr/bin/env bash
# Clone-host ACP auto-actor stub: exits non-zero unless SELF_VERIFY_ACP_BIN is set
# to a working ACP client wrapper. Keeps the harness non-interactive (no TTY wait).
set -euo pipefail

OUT=""
# Keep the original flags. The loop only discovers --out; the client must
# still see host, work, prompt, log, and bin.
ARGS=("$@")
while [[ $# -gt 0 ]]; do
  case "$1" in
    --out) OUT="$2"; shift 2 ;;
    --host|--provider|--work|--prompt-file|--log|--bin) shift 2 ;;
    *) shift ;;
  esac
done

if [[ -z "${SELF_VERIFY_ACP_BIN:-}" ]]; then
  echo "acp actor: SELF_VERIFY_ACP_BIN unset; clone ACP client not configured" >&2
  exit 1
fi

# Operator-supplied ACP client must write actor JSON to --out semantics via env.
export SELF_VERIFY_ACTOR_OUT="$OUT"
exec "$SELF_VERIFY_ACP_BIN" "${ARGS[@]}"
