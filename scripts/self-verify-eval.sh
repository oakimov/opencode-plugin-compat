#!/usr/bin/env bash
# On-demand OCP host self-verify eval (non-interactive, background, scored verdict).
# Hosts: mimo|kilo|pi|omp|dsh. OpenCode is rejected.
# Exit: 0 pass, 1 fail, 2 incomplete.
set -euo pipefail
export PYTHONDONTWRITEBYTECODE=1

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/self-verify/common.sh
source "$ROOT/scripts/self-verify/common.sh"

PROVIDER=""
HOST=""
SCORE_ONLY=""

usage() {
  cat <<EOF
Usage:
  OCP_EVAL_HOME=~/.cache/ocp-eval \\
  SELF_VERIFY_I_ACCEPT_UNSANDBOXED=1 \\
    $0 --provider cursor|devin --host mimo|kilo|pi|omp|dsh

  $0 --provider … --host … --score-only <run-dir>

Environment:
  OCP_EVAL_HOME                 private artifact root (default: ~/.cache/ocp-eval)
  SELF_VERIFY_I_ACCEPT_UNSANDBOXED=1
                                required for live runs: host starts with auto-
                                approval and inherits live provider credentials;
                                confine the run (dedicated user/container) yourself
  SELF_VERIFY_MODEL             optional host model id (default per provider)
  CURSOR_API_KEY / DEVIN_API_KEY
                                required for the matching live provider

Writes <OCP_EVAL_HOME>/<run-id>/{debug.log,report.json,score.json}.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --provider) PROVIDER="${2:-}"; shift 2 ;;
    --host) HOST="${2:-}"; shift 2 ;;
    --score-only) SCORE_ONLY="${2:-}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) self_verify_die "unknown argument: $1" ;;
  esac
done

[[ -n "$PROVIDER" ]] || self_verify_die "--provider is required"
[[ -n "$HOST" ]] || self_verify_die "--host is required"
self_verify_require_provider "$PROVIDER"
self_verify_require_host "$HOST"

if [[ -n "$SCORE_ONLY" ]]; then
  [[ -d "$SCORE_ONLY" ]] || self_verify_die "score-only dir missing: $SCORE_ONLY"
  [[ -f "$SCORE_ONLY/debug.log" ]] || self_verify_die "missing $SCORE_ONLY/debug.log"
  [[ -f "$SCORE_ONLY/report.json" ]] || self_verify_die "missing $SCORE_ONLY/report.json"
  set +e
  self_verify_score_run "$PROVIDER" "$HOST" "$SCORE_ONLY"
  code=$?
  set -e
  self_verify_print_verdict "$SCORE_ONLY" "$code"
  exit "$code"
fi

HOME_ROOT="$(self_verify_eval_home)"
RUN_DIR="$(self_verify_make_run_dir "$HOME_ROOT")"
echo "SELF_VERIFY_RUN=$RUN_DIR"

if [[ "${SELF_VERIFY_I_ACCEPT_UNSANDBOXED:-}" != "1" ]]; then
  self_verify_write_incomplete \
    "$RUN_DIR/report.json" \
    "live eval refused: set SELF_VERIFY_I_ACCEPT_UNSANDBOXED=1 (host --auto with live credentials is unsandboxed; use a dedicated user/container)" \
    "$HOST" \
    "$PROVIDER"
  set +e
  self_verify_score_run "$PROVIDER" "$HOST" "$RUN_DIR"
  code=$?
  set -e
  echo "SELF_VERIFY_VERDICT=incomplete" >&2
  echo "self-verify-eval: refusing unsandboxed live run without SELF_VERIFY_I_ACCEPT_UNSANDBOXED=1" >&2
  exit "$code"
fi

if ! self_verify_credential_ok "$PROVIDER"; then
  if [[ "$PROVIDER" == "devin" ]]; then
    reason="missing DEVIN_API_KEY; live host not started"
  else
    reason="missing CURSOR_API_KEY; live host not started"
  fi
  self_verify_write_incomplete "$RUN_DIR/report.json" "$reason" "$HOST" "$PROVIDER"
  set +e
  self_verify_score_run "$PROVIDER" "$HOST" "$RUN_DIR"
  code=$?
  set -e
  echo "SELF_VERIFY_VERDICT=incomplete"
  exit "$code"
fi

FAMILY="$(self_verify_family "$HOST")"
DRIVER="$ROOT/scripts/self-verify/drivers/${FAMILY}.sh"
[[ -x "$DRIVER" || -f "$DRIVER" ]] || self_verify_die "missing driver $DRIVER"

SELF_VERIFY_TRANSIENT="$(mktemp -d "${RUN_DIR}/.work-XXXXXX")"
export SELF_VERIFY_TRANSIENT
trap 'rm -rf -- "$SELF_VERIFY_TRANSIENT"' EXIT
(umask 0077; : >"$SELF_VERIFY_TRANSIENT/debug.log")
self_verify_debug_env "$PROVIDER" "$SELF_VERIFY_TRANSIENT/debug.log"

set +e
self_verify_run_child bash "$DRIVER" \
  --provider "$PROVIDER" \
  --host "$HOST" \
  --run-dir "$RUN_DIR" \
  --root "$ROOT"
driver_code=$?
set -e

python3 "$ROOT/scripts/self-verify/retain-evidence.py" \
  "$SELF_VERIFY_TRANSIENT/debug.log" "$RUN_DIR/debug.log"
rm -rf -- "$SELF_VERIFY_TRANSIENT"
trap - EXIT

if [[ ! -f "$RUN_DIR/report.json" ]]; then
  self_verify_write_incomplete \
    "$RUN_DIR/report.json" \
    "driver exited $driver_code without report.json" \
    "$HOST" \
    "$PROVIDER"
fi

set +e
self_verify_score_run "$PROVIDER" "$HOST" "$RUN_DIR"
code=$?
set -e

self_verify_print_verdict "$RUN_DIR" "$code"
echo "SELF_VERIFY_SCORE=$RUN_DIR/score.json"
exit "$code"
