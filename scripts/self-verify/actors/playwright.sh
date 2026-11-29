#!/usr/bin/env bash
# DSH Web auto-actor via Playwright when SELF_VERIFY_PLAYWRIGHT=1 and a runner
# script is provided. Otherwise exits non-zero so the dsh driver records incomplete.
set -euo pipefail

OUT="" BIN="" PROVIDER="" WORK=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --out) OUT="$2"; shift 2 ;;
    --bin) BIN="$2"; shift 2 ;;
    --provider) PROVIDER="$2"; shift 2 ;;
    --work) WORK="$2"; shift 2 ;;
    --host|--prompt-file|--log) shift 2 ;;
    *) shift ;;
  esac
done

if [[ "${SELF_VERIFY_PLAYWRIGHT:-}" != "1" ]]; then
  # Optional headless profile path without Playwright.
  if [[ -n "${SELF_VERIFY_DSH_HEADLESS:-}" ]]; then
    exec bash "$SELF_VERIFY_DSH_HEADLESS" --bin "$BIN" --provider "$PROVIDER" --work "$WORK" --out "$OUT"
  fi
  echo "playwright actor: set SELF_VERIFY_PLAYWRIGHT=1 and SELF_VERIFY_PLAYWRIGHT_BIN, or SELF_VERIFY_DSH_HEADLESS" >&2
  exit 1
fi

if [[ -z "${SELF_VERIFY_PLAYWRIGHT_BIN:-}" ]]; then
  echo "playwright actor: SELF_VERIFY_PLAYWRIGHT_BIN unset" >&2
  exit 1
fi

export SELF_VERIFY_ACTOR_OUT="$OUT"
export SELF_VERIFY_DSH_BIN="$BIN"
export SELF_VERIFY_PROVIDER="$PROVIDER"
export SELF_VERIFY_WORK="$WORK"
exec "$SELF_VERIFY_PLAYWRIGHT_BIN"
