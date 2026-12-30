#!/usr/bin/env bash
# ==============================================================================
# scripts/murray-llm-wake.sh — Allowlisted Unix-socket wake handler
# Reads ONE line (<= 64 bytes). Exact match only. Zero eval. Zero secrets.
# "Una sola palabra, como el troll del puente: si no es la clave, no pasas."
# ==============================================================================
set -euo pipefail

CTL_BIN="${MURRAY_CTL_BIN:-/usr/local/bin/murray-llm-ctl}"
SNAPSHOT_BIN="${MURRAY_SNAPSHOT_BIN:-/usr/local/bin/murray-daily-snapshot}"
ENV_FILE="${ENV_FILE:-/opt/stacks/media/.env}"

read_env_var() {
  local env_file="$1"
  local key="$2"
  local default_val="${3:-}"
  if [[ ! -r "${env_file}" ]]; then
    printf '%s\n' "${default_val}"
    return 0
  fi
  local val
  val="$(awk -F= -v k="${key}" '
    $0 ~ /^[[:space:]]*#/ || $0 ~ /^[[:space:]]*$/ { next }
    {
      lhs = $1
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", lhs)
      if (lhs == k) {
        rhs = substr($0, index($0, "=") + 1)
        gsub(/^[[:space:]]+|[[:space:]]+$/, "", rhs)
        gsub(/^["'\'']|["'\'']$/, "", rhs)
        v = rhs
      }
    }
    END { print v }
  ' "${env_file}")"
  if [[ -n "${val}" ]]; then
    printf '%s\n' "${val}"
  else
    printf '%s\n' "${default_val}"
  fi
}

emit_json() {
  printf '%s\n' "$1"
}

raw_cmd=""
IFS= read -r -t 5 -n 256 raw_cmd || true

if [[ "${#raw_cmd}" -gt 64 ]]; then
  emit_json '{"ok":false,"error":"command_too_long"}'
  exit 1
fi

cmd="${raw_cmd%$'\r'}"

case "${cmd}" in
  STATUS_FAST)
    exec "${CTL_BIN}" status --fast --json
    ;;
  STATUS)
    exec "${CTL_BIN}" status --json
    ;;
  ENSURE_UP_NORMAL)
    exec "${CTL_BIN}" ensure-up --profile normal --progress-json
    ;;
  ENSURE_UP_SOLO)
    keep_portal="$(read_env_var "${ENV_FILE}" "LLM_SOLO_KEEP_PORTAL" "1")"
    if [[ "${keep_portal}" != "1" ]]; then
      emit_json '{"event":"error","ok":false,"error":"solo_disabled_for_web"}'
      exit 1
    fi
    exec "${CTL_BIN}" ensure-up --profile solo --progress-json
    ;;
  TOUCH)
    "${CTL_BIN}" touch >/dev/null
    emit_json '{"ok":true,"action":"touch"}'
    ;;
  STOP)
    "${CTL_BIN}" stop >/dev/null
    emit_json '{"ok":true,"action":"stop"}'
    ;;
  REFRESH_SNAPSHOT)
    rc=0
    "${SNAPSHOT_BIN}" --now >/dev/null 2>&1 || rc=$?
    if [[ "${rc}" -eq 0 ]]; then
      emit_json '{"ok":true,"action":"refresh_snapshot","rc":0}'
    else
      emit_json "{\"ok\":false,\"action\":\"refresh_snapshot\",\"rc\":${rc}}"
    fi
    ;;
  *)
    emit_json '{"ok":false,"error":"forbidden_command"}'
    exit 1
    ;;
esac
