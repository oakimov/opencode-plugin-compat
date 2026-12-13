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

# Private artifact root: operator home cache by default (never world-writable /tmp).
self_verify_eval_home() {
  local home="${OCP_EVAL_HOME:-${HOME}/.cache/ocp-eval}"
  if [[ -L "$home" ]]; then
    self_verify_die "OCP_EVAL_HOME must not be a symlink: $home"
  fi
  mkdir -m 0700 -p "$home" || self_verify_die "cannot create OCP_EVAL_HOME=$home"
  if [[ ! -d "$home" || -L "$home" || ! -O "$home" ]] || ! chmod 0700 "$home"; then
    self_verify_die "OCP_EVAL_HOME is not a private directory: $home"
  fi
  (cd "$home" && pwd -P)
}

# Exclusive run directory under the private home (unpredictable suffix).
self_verify_make_run_dir() {
  local home="$1"
  local run
  run="$(mktemp -d "${home}/run-XXXXXX")" || self_verify_die "mktemp failed under $home"
  chmod 0700 "$run"
  if [[ -L "$run" ]]; then
    rm -rf "$run"
    self_verify_die "run dir resolved as symlink"
  fi
  # Refuse to clobber a pre-planted debug.log (symlink or existing file).
  if [[ -e "$run/debug.log" || -L "$run/debug.log" ]]; then
    rm -rf "$run"
    self_verify_die "refusing pre-existing debug.log in fresh run dir"
  fi
  (umask 0077; : >"$run/debug.log") || {
    rm -rf "$run"
    self_verify_die "cannot create private debug.log"
  }
  printf '%s\n' "$run"
}

# Combine prompt header + embedded checklist into a single file for the actor.
self_verify_build_prompt() {
  local provider="$1" dest="$2"
  local base="$ROOT/eval/self-verify/$provider"
  [[ -f "$base/prompt.md" ]] || self_verify_die "missing $base/prompt.md"
  [[ -f "$base/checklist.md" ]] || self_verify_die "missing $base/checklist.md"
  {
    cat "$base/prompt.md"
    printf '\n'
    cat "$base/checklist.md"
  } >"$dest"
}

self_verify_default_model() {
  local provider="$1"
  if [[ -n "${SELF_VERIFY_MODEL:-}" ]]; then
    printf '%s\n' "$SELF_VERIFY_MODEL"
    return 0
  fi
  if [[ "$provider" == "cursor" ]]; then
    printf '%s\n' "cursor/default"
  else
    printf '%s\n' "devin/swe-1-6"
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
    "catalogInspected": False,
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


# Forward cancellation across each shell layer, then wait for the actor to reap
# its host. A cancelled driver must never fall back to a different actor.
self_verify_run_child() {
  local child="" stopped="" status
  trap 'stopped=TERM; if [[ -n "$child" ]]; then kill -TERM "$child" 2>/dev/null || true; fi' TERM INT HUP
  "$@" &
  child=$!
  if [[ -n "$stopped" ]]; then kill -TERM "$child" 2>/dev/null || true; fi
  if wait "$child"; then status=0; else status=$?; fi
  while [[ -n "$stopped" ]] && kill -0 "$child" 2>/dev/null; do
    wait "$child" || true
  done
  trap - TERM INT HUP
  if [[ -n "$stopped" ]]; then exit 143; fi
  return "$status"
}

self_verify_print_verdict() {
  local verdict
  case "$2" in
    0) verdict=pass ;;
    1) verdict=fail ;;
    2) verdict=incomplete ;;
    *) return "$2" ;;
  esac
  [[ -f "$1/score.json" ]] || return 2
  printf 'SELF_VERIFY_VERDICT=%s\n' "$verdict"
}
