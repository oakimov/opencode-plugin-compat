#!/usr/bin/env bash
# Shared helpers for OCP host self-verify drivers.
# shellcheck shell=bash

HOSTS="mimo kilo pi omp dsh"
PROVIDERS="cursor devin"

self_verify_die() {
  echo "self-verify-eval: $*" >&2
  exit 2
}

self_verify_require_host() {
  local host="$1"
  case "$host" in
    mimo|kilo|pi|omp|dsh) ;;
    opencode|opencode1|opencode2)
      self_verify_die "OpenCode is out of the OCP self-verify host matrix (use mimo|kilo|pi|omp|dsh)"
      ;;
    *)
      self_verify_die "unsupported host '$host' (allowed: $HOSTS)"
      ;;
  esac
}

self_verify_require_provider() {
  case "$1" in
    cursor|devin) ;;
    *) self_verify_die "unsupported provider '$1' (allowed: $PROVIDERS)" ;;
  esac
}

self_verify_family() {
  case "$1" in
    mimo|kilo) echo clone ;;
    pi|omp) echo pi-family ;;
    dsh) echo dsh ;;
    *) self_verify_die "no family for host $1" ;;
  esac
}

# Resolve stock host binaries that live outside the default non-login PATH.
self_verify_resolve_bin() {
  local host="$1"
  if command -v "$host" >/dev/null 2>&1; then
    command -v "$host"
    return 0
  fi
  local candidate
  for candidate in \
    "$HOME/.$host/bin/$host" \
    "$HOME/.local/bin/$host" \
    "/opt/homebrew/bin/$host" \
    "/usr/local/bin/$host"
  do
    if [[ -x "$candidate" ]]; then
      echo "$candidate"
      return 0
    fi
  done
  return 1
}

self_verify_debug_env() {
  local provider="$1" logfile="$2"
  if [[ "$provider" == "cursor" ]]; then
    export CURSOR_PROVIDER_DEBUG=1
    export CURSOR_PROVIDER_DEBUG_FILE="$logfile"
  else
    export DEVIN_PROVIDER_DEBUG=1
    export DEVIN_PROVIDER_DEBUG_FILE="$logfile"
  fi
}

self_verify_credential_ok() {
  local provider="$1"
  if [[ "$provider" == "cursor" ]]; then
    [[ -n "${CURSOR_API_KEY:-}" ]]
  else
    [[ -n "${DEVIN_API_KEY:-}" ]]
  fi
}

self_verify_write_incomplete() {
  local report="$1" reason="$2" host="$3" provider="$4"
  python3 - "$report" "$reason" "$host" "$provider" <<'PY'
import json, sys
path, reason, host, provider = sys.argv[1:5]
payload = {
    "host": host,
    "provider": provider,
    "incomplete": True,
    "incompleteReason": reason,
    "capabilities": {},
    "steps": {},
    "actor": {"ask": [], "plan": []},
}
with open(path, "w", encoding="utf-8") as fh:
    json.dump(payload, fh, indent=2)
    fh.write("\n")
PY
}

self_verify_score_run() {
  local provider="$1" host="$2" run_dir="$3"
  python3 "$ROOT/scripts/self-verify-score.py" \
    --provider "$provider" \
    --host "$host" \
    --log "$run_dir/debug.log" \
    --report "$run_dir/report.json" \
    --out "$run_dir/score.json"
}
