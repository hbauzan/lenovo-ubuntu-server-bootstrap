#!/usr/bin/env bash
# ==============================================================================
# scripts/murray-demonioeh-exec.sh — Allowlisted Unix-socket Demonioeh broker
# Reads ONE JSON line (<= 48 KiB). Zero eval. Zero secrets.
# Drains the trailing newline so Linux AF_UNIX does not RST on long lines.
# ==============================================================================
set -euo pipefail

code_file=""
trap 'rm -f "${code_file:-}"' EXIT

ENGINE_BIN="${MURRAY_DEMONIOEH_BIN:-/usr/local/bin/murray-demonioeh}"
ENV_FILE="${ENV_FILE:-/opt/stacks/media/.env}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ ! -x "${ENGINE_BIN}" && -f "${SCRIPT_DIR}/murray-demonioeh.py" ]]; then
  ENGINE_BIN="${SCRIPT_DIR}/murray-demonioeh.py"
fi

emit_json() {
  printf '%s\n' "$1"
}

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

run_engine() {
  if [[ -x "${ENGINE_BIN}" ]]; then
    "${ENGINE_BIN}" --json "$@"
    return $?
  fi
  if [[ -f "${ENGINE_BIN}" ]]; then
    python3 -B "${ENGINE_BIN}" --json "$@"
    return $?
  fi
  emit_json '{"ok":false,"error":"demonioeh_unavailable"}'
  return 1
}

raw_line=""
if ! raw_line="$(python3 -c '
import sys
limit = 48 * 1024
buf = bytearray()
while True:
    chunk = sys.stdin.buffer.read(1)
    if not chunk:
        break
    if chunk == b"\n":
        break
    buf.extend(chunk)
    if len(buf) > limit:
        while True:
            rest = sys.stdin.buffer.read(1)
            if not rest or rest == b"\n":
                break
        sys.stdout.write("TOO_LONG")
        raise SystemExit(2)
sys.stdout.buffer.write(bytes(buf))
')"; then
  if [[ "${raw_line}" == "TOO_LONG" ]]; then
    emit_json '{"ok":false,"error":"request_too_long"}'
    exit 1
  fi
fi

if [[ "${#raw_line}" -gt $((48 * 1024)) ]]; then
  emit_json '{"ok":false,"error":"request_too_long"}'
  exit 1
fi

line="${raw_line%$'\r'}"
if [[ -z "${line}" ]]; then
  emit_json '{"ok":false,"error":"forbidden_request"}'
  exit 1
fi

parsed=""
if ! parsed="$(printf '%s\n' "${line}" | python3 -c '
import json
import re
import sys

ALLOWED_ACTIONS = {"STATUS", "ARM", "DISARM", "PROPOSE", "APPROVE", "REJECT", "RUN", "RUNS", "ROLLBACK"}
FIELDS = {
    "STATUS": set(),
    "ARM": {"mode", "ttl_sec", "armed_by"},
    "DISARM": {"reason"},
    "PROPOSE": {"slug", "code", "summary", "backup_targets", "timeout_sec", "override_circuit_breaker"},
    "APPROVE": {"proposal_id", "approved_by", "override_circuit_breaker"},
    "REJECT": {"proposal_id", "rejected_by", "reason"},
    "RUN": {"slug", "code", "summary", "backup_targets", "timeout_sec", "override_circuit_breaker"},
    "RUNS": {"limit"},
    "ROLLBACK": {"run_id"},
}
PROPOSAL_ID_RE = re.compile(r"^p-[a-z0-9-]{4,38}$")
RUN_ID_RE = re.compile(r"^[a-z0-9-]{6,40}$")
ARM_MODES = {"supervised", "unchained"}

def fail() -> None:
    sys.stdout.write("ERR\n")
    raise SystemExit(1)

def is_int(value) -> bool:
    return isinstance(value, int) and not isinstance(value, bool)

def require_str(payload, key, default=None):
    if key not in payload:
        return default
    value = payload[key]
    if not isinstance(value, str):
        fail()
    return value

def require_int(payload, key, default=None):
    if key not in payload:
        return default
    value = payload[key]
    if not is_int(value):
        fail()
    return value

def require_bool(payload, key, default=False):
    if key not in payload:
        return default
    value = payload[key]
    if not isinstance(value, bool):
        fail()
    return value

raw = sys.stdin.read()
try:
    payload = json.loads(raw)
except json.JSONDecodeError:
    fail()
if not isinstance(payload, dict):
    fail()
action = payload.get("action")
if action not in ALLOWED_ACTIONS:
    fail()
extra = set(payload) - ({"action"} | FIELDS[action])
if extra:
    fail()

if action == "ARM":
    mode = require_str(payload, "mode")
    if mode not in ARM_MODES:
        fail()
    require_int(payload, "ttl_sec", 1800)
    require_str(payload, "armed_by", "operator")
elif action == "DISARM":
    require_str(payload, "reason", "operator")
elif action in {"PROPOSE", "RUN"}:
    require_str(payload, "slug", "script")
    require_str(payload, "code", "")
    require_str(payload, "summary", "")
    require_int(payload, "timeout_sec", 60)
    require_bool(payload, "override_circuit_breaker", False)
    if "backup_targets" in payload:
        targets = payload["backup_targets"]
        if not isinstance(targets, list) or any(not isinstance(item, str) for item in targets):
            fail()
elif action == "APPROVE":
    proposal_id = require_str(payload, "proposal_id")
    if not proposal_id or not PROPOSAL_ID_RE.fullmatch(proposal_id):
        fail()
    require_str(payload, "approved_by", "operator")
    require_bool(payload, "override_circuit_breaker", False)
elif action == "REJECT":
    proposal_id = require_str(payload, "proposal_id")
    if not proposal_id or not PROPOSAL_ID_RE.fullmatch(proposal_id):
        fail()
    require_str(payload, "rejected_by", "operator")
    require_str(payload, "reason", "")
elif action == "RUNS":
    require_int(payload, "limit", 20)
elif action == "ROLLBACK":
    run_id = require_str(payload, "run_id")
    if not run_id or run_id.startswith("-") or not RUN_ID_RE.fullmatch(run_id):
        fail()

sys.stdout.write(json.dumps(payload, ensure_ascii=True))
')"; then
  emit_json '{"ok":false,"error":"forbidden_request"}'
  exit 1
fi

action="$(printf '%s\n' "${parsed}" | python3 -c 'import json,sys; print(json.load(sys.stdin)["action"])')"
enabled="$(read_env_var "${ENV_FILE}" "LLM_DEMONIOEH_ENABLED" "0")"
if [[ "${enabled}" != "1" && "${action}" != "STATUS" && "${action}" != "DISARM" ]]; then
  emit_json '{"ok":false,"error":"demonioeh_disabled"}'
  exit 1
fi

case "${action}" in
  STATUS)
    run_engine status
    ;;
  ARM)
    mode="$(printf '%s\n' "${parsed}" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("mode") or "")')"
    ttl="$(printf '%s\n' "${parsed}" | python3 -c 'import json,sys; print(int(json.load(sys.stdin).get("ttl_sec") or 1800))')"
    armed_by="$(printf '%s\n' "${parsed}" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("armed_by") or "operator")')"
    run_engine arm --mode="${mode}" --ttl="${ttl}" --armed-by="${armed_by}"
    ;;
  DISARM)
    reason="$(printf '%s\n' "${parsed}" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("reason") or "operator")')"
    run_engine disarm --reason="${reason}"
    ;;
  PROPOSE|RUN)
    slug="$(printf '%s\n' "${parsed}" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("slug") or "script")')"
    summary="$(printf '%s\n' "${parsed}" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("summary") or "")')"
    timeout="$(printf '%s\n' "${parsed}" | python3 -c 'import json,sys; print(int(json.load(sys.stdin).get("timeout_sec") or 60))')"
    override="$(printf '%s\n' "${parsed}" | python3 -c 'import json,sys; print("1" if json.load(sys.stdin).get("override_circuit_breaker") else "0")')"
    code_file="$(mktemp "${TMPDIR:-/tmp}/murray-demonioeh-code.XXXXXX")"
    printf '%s\n' "${parsed}" | python3 -c 'import json,sys; sys.stdout.write(json.load(sys.stdin).get("code") or "")' > "${code_file}"
    args=(--slug="${slug}" --code-file="${code_file}" --summary="${summary}" --timeout="${timeout}")
    if [[ "${override}" == "1" ]]; then
      args+=(--override-circuit-breaker)
    fi
    while IFS= read -r target; do
      [[ -n "${target}" ]] || continue
      args+=(--backup-target="${target}")
    done < <(printf '%s\n' "${parsed}" | python3 -c 'import json,sys; [print(x) for x in (json.load(sys.stdin).get("backup_targets") or [])]')
    set +e
    if [[ "${action}" == "PROPOSE" ]]; then
      run_engine propose "${args[@]}"
      rc=$?
    else
      run_engine run "${args[@]}"
      rc=$?
    fi
    set -e
    rm -f "${code_file}"
    code_file=""
    exit "${rc}"
    ;;
  APPROVE)
    proposal_id="$(printf '%s\n' "${parsed}" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("proposal_id") or "")')"
    approved_by="$(printf '%s\n' "${parsed}" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("approved_by") or "operator")')"
    override="$(printf '%s\n' "${parsed}" | python3 -c 'import json,sys; print("1" if json.load(sys.stdin).get("override_circuit_breaker") else "0")')"
    if [[ "${override}" == "1" ]]; then
      run_engine approve --approved-by="${approved_by}" --override-circuit-breaker -- "${proposal_id}"
    else
      run_engine approve --approved-by="${approved_by}" -- "${proposal_id}"
    fi
    ;;
  REJECT)
    proposal_id="$(printf '%s\n' "${parsed}" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("proposal_id") or "")')"
    rejected_by="$(printf '%s\n' "${parsed}" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("rejected_by") or "operator")')"
    reason="$(printf '%s\n' "${parsed}" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("reason") or "")')"
    run_engine reject --rejected-by="${rejected_by}" --reason="${reason}" -- "${proposal_id}"
    ;;
  RUNS)
    limit="$(printf '%s\n' "${parsed}" | python3 -c 'import json,sys; print(int(json.load(sys.stdin).get("limit") or 20))')"
    run_engine runs --limit="${limit}"
    ;;
  ROLLBACK)
    run_id="$(printf '%s\n' "${parsed}" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("run_id") or "")')"
    run_engine rollback -- "${run_id}"
    ;;
  *)
    emit_json '{"ok":false,"error":"forbidden_request"}'
    exit 1
    ;;
esac
