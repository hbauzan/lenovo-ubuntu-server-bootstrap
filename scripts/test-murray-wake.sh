#!/usr/bin/env bash
# ==============================================================================
# scripts/test-murray-wake.sh — Offline allowlist, protocol, and progress-json tests
# Mocks MURRAY_CTL_BIN / MURRAY_SNAPSHOT_BIN / docker / curl / flock.
# Never talks to a live daemon. Never prints secrets.
# ==============================================================================
set -euo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WAKE_SH="${SCRIPT_DIR}/murray-llm-wake.sh"
CTL_SH="${SCRIPT_DIR}/murray-llm-ctl.sh"

PASS=0
FAIL=0
WORKDIR=""

# cleanup is invoked via trap EXIT
# shellcheck disable=SC2329
cleanup() {
  if [[ -n "${WORKDIR}" && -d "${WORKDIR}" ]]; then
    rm -rf "${WORKDIR}"
  fi
}
trap cleanup EXIT

ok() {
  PASS=$(( PASS + 1 ))
  printf 'PASS  %s\n' "$1"
}

bad() {
  FAIL=$(( FAIL + 1 ))
  printf 'FAIL  %s\n' "$1"
  if [[ $# -gt 1 ]]; then
    printf '      %s\n' "$2"
  fi
}

assert_eq() {
  local name="$1" got="$2" want="$3"
  if [[ "${got}" == "${want}" ]]; then
    ok "${name}"
  else
    bad "${name}" "got=$(printf '%q' "${got}") want=$(printf '%q' "${want}")"
  fi
}

assert_contains() {
  local name="$1" haystack="$2" needle="$3"
  if [[ "${haystack}" == *"${needle}"* ]]; then
    ok "${name}"
  else
    bad "${name}" "missing $(printf '%q' "${needle}") in $(printf '%q' "${haystack}")"
  fi
}

assert_not_contains() {
  local name="$1" haystack="$2" needle="$3"
  if [[ "${haystack}" != *"${needle}"* ]]; then
    ok "${name}"
  else
    bad "${name}" "unexpected $(printf '%q' "${needle}")"
  fi
}

WORKDIR="$(mktemp -d "${TMPDIR:-/tmp}/murray-wake-test.XXXXXX")"
MOCK_BIN="${WORKDIR}/mock-bin"
STACK_DIR="${WORKDIR}/stack"
AI_ROOT="${WORKDIR}/ai-kb"
RUN_DIR="${WORKDIR}/run"
STATE_DIR="${WORKDIR}/state"
ENV_FILE="${STACK_DIR}/.env"
MOCK_LOG="${WORKDIR}/mock-ctl.log"
SNAP_LOG="${WORKDIR}/mock-snap.log"
DOCKER_LOG="${WORKDIR}/mock-docker.log"
mkdir -p "${MOCK_BIN}" "${STACK_DIR}" "${AI_ROOT}/models" "${RUN_DIR}" "${STATE_DIR}"

cat > "${STACK_DIR}/docker-compose.yml" <<'EOF'
services:
  murray-llm:
    image: murray-llm-mock:test
EOF

cat > "${ENV_FILE}" <<EOF
AI_ROOT=${AI_ROOT}
AI_BIND_ADDR=127.0.0.1
AI_PORT=11435
LLM_MODEL_NORMAL=Qwen3-4B-Instruct-2507-Q4_K_M.gguf
LLM_MODEL_SOLO=Qwen3-30B-A3B-Instruct-2507-Q3_K_M.gguf
LLM_MEM_NORMAL=6g
LLM_MEM_SOLO=15872m
LLM_IDLE_TIMEOUT_MIN=10
LLM_SOLO_KEEP_PORTAL=1
LLM_EVIDENCE_MAX=1000
MEDIA_PASS=super-secret-password-do-not-leak
MEDIA_USER=secret-user
EOF

: > "${AI_ROOT}/models/Qwen3-4B-Instruct-2507-Q4_K_M.gguf"
: > "${AI_ROOT}/models/Qwen3-30B-A3B-Instruct-2507-Q3_K_M.gguf"

cat > "${MOCK_BIN}/murray-llm-ctl" <<EOF
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "\$*" >> "${MOCK_LOG}"
case "\${1:-}" in
  status)
    if [[ " \$* " == *" --fast "* ]]; then
      printf '%s\n' '{"state":"exited","health_http":"000","profile":"stopped","model":"","rss":"skipped","idle_age_sec":-1,"idle_timeout_remaining_sec":-1,"paused_containers":"","health_url":"http://127.0.0.1:11435/health"}'
    else
      printf '%s\n' '{"state":"exited","health_http":"000","profile":"stopped","model":"","rss":"n/a","idle_age_sec":-1,"idle_timeout_remaining_sec":-1,"paused_containers":"","health_url":"http://127.0.0.1:11435/health"}'
    fi
    ;;
  ensure-up)
    printf '%s\n' '{"event":"done","ok":true,"profile":"normal","already_running":false,"elapsed_sec":0,"remaining_steps":0,"est_remaining_sec":0}'
    ;;
  touch|stop)
    printf 'ctl-%s-stdout-noise\n' "\$1"
    ;;
  *)
    printf 'unexpected ctl args: %s\n' "\$*" >&2
    exit 2
    ;;
esac
EOF

cat > "${MOCK_BIN}/murray-daily-snapshot" <<EOF
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "\$*" >> "${SNAP_LOG}"
if [[ "\${MURRAY_SNAPSHOT_RC:-0}" != "0" ]]; then
  exit "\${MURRAY_SNAPSHOT_RC}"
fi
exit 0
EOF

cat > "${MOCK_BIN}/flock" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

cat > "${MOCK_BIN}/curl" <<EOF
#!/usr/bin/env bash
set -euo pipefail
url=""
for arg in "\$@"; do
  case "\${arg}" in
    http://*|https://*) url="\${arg}" ;;
  esac
done
state_file="${WORKDIR}/llm.state"
state="exited"
if [[ -f "\${state_file}" ]]; then
  state="\$(tr -d '[:space:]' < "\${state_file}")"
fi
if [[ "\${url}" == *"/health"* ]]; then
  if [[ "\${state}" == "running" ]]; then
    printf '200'
  else
    printf '503'
  fi
  exit 0
fi
if [[ "\${url}" == *"/slots"* ]]; then
  printf '[]'
  exit 0
fi
printf '000'
exit 0
EOF

cat > "${MOCK_BIN}/docker" <<EOF
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "\$*" >> "${DOCKER_LOG}"
state_file="${WORKDIR}/llm.state"
if [[ ! -f "\${state_file}" ]]; then
  printf 'exited\n' > "\${state_file}"
fi
cmd="\${1:-}"
shift || true
case "\${cmd}" in
  inspect)
    fmt=""
    name=""
    while [[ \$# -gt 0 ]]; do
      case "\$1" in
        -f) fmt="\$2"; shift ;;
        *) name="\$1" ;;
      esac
      shift || true
    done
    if [[ "\${name}" != "murray-llm" ]]; then
      printf 'missing\n'
      exit 1
    fi
    if [[ "\${fmt}" == *".State.Status"* ]]; then
      tr -d '[:space:]' < "\${state_file}"
      printf '\n'
      exit 0
    fi
    if [[ "\${fmt}" == *"--model"* || "\${fmt}" == *".Config.Cmd"* ]]; then
      printf '%s\n' '--model /models/Qwen3-4B-Instruct-2507-Q4_K_M.gguf'
      exit 0
    fi
    printf 'exited\n'
    ;;
  stats)
    printf '12.3MiB / 6GiB\n'
    ;;
  start|stop)
    exit 0
    ;;
  image)
    exit 0
    ;;
  compose)
    printf 'compose-stdout-noise %s\n' "\$*"
    if [[ " \$* " == *" up "* ]]; then
      printf 'running\n' > "\${state_file}"
    elif [[ " \$* " == *" stop "* ]]; then
      printf 'exited\n' > "\${state_file}"
    elif [[ " \$* " == *" config "* ]]; then
      printf '%s\n' '{"services":{"murray-llm":{"image":"murray-llm-mock:test"}}}'
    fi
    ;;
  *)
    printf 'unexpected docker: %s %s\n' "\${cmd}" "\$*" >&2
    exit 2
    ;;
esac
EOF

chmod 0755 \
  "${MOCK_BIN}/murray-llm-ctl" \
  "${MOCK_BIN}/murray-daily-snapshot" \
  "${MOCK_BIN}/flock" \
  "${MOCK_BIN}/curl" \
  "${MOCK_BIN}/docker" \
  "${WAKE_SH}" \
  "${CTL_SH}"

run_wake() {
  local input="$1"
  local outfile="$2"
  local errfile="$3"
  set +e
  printf '%s' "${input}" | \
    MURRAY_CTL_BIN="${MOCK_BIN}/murray-llm-ctl" \
    MURRAY_SNAPSHOT_BIN="${MOCK_BIN}/murray-daily-snapshot" \
    ENV_FILE="${ENV_FILE}" \
    bash "${WAKE_SH}" > "${outfile}" 2> "${errfile}"
  local rc=$?
  set -e
  printf '%s\n' "${rc}"
}

# --- Allowlist rejects -------------------------------------------------------
reject_cases=(
  $'EXEC rm -rf /\n'
  $'STATUS; id\n'
  $'ENSURE_UP_NORMAL --force\n'
  $'../foo\n'
  $'\n'
)
for payload in "${reject_cases[@]}"; do
  : > "${MOCK_LOG}"
  rc="$(run_wake "${payload}" "${WORKDIR}/out.json" "${WORKDIR}/err.txt")"
  out="$(cat "${WORKDIR}/out.json")"
  label="$(printf '%q' "${payload}")"
  if [[ "${rc}" != "0" ]] && [[ "${out}" == *'"error":"forbidden_command"'* ]]; then
    ok "reject ${label}"
  else
    bad "reject ${label}" "rc=${rc} out=${out}"
  fi
  if [[ -s "${MOCK_LOG}" ]]; then
    bad "reject ${label} did not invoke ctl" "$(cat "${MOCK_LOG}")"
  else
    ok "reject ${label} did not invoke ctl"
  fi
done

long_cmd="$(python3 -c 'print("A"*65)')"
rc="$(run_wake "${long_cmd}"$'\n' "${WORKDIR}/out.json" "${WORKDIR}/err.txt")"
out="$(cat "${WORKDIR}/out.json")"
if [[ "${rc}" != "0" ]] && [[ "${out}" == *'"error":"command_too_long"'* ]]; then
  ok "reject >64-byte line"
else
  bad "reject >64-byte line" "rc=${rc} out=${out}"
fi

# --- Phase 5a.1: AF_UNIX SOCK_STREAM must deliver command_too_long JSON -------
# A 65-byte command plus trailing newline used to leave '\n' unread when the
# handler stopped at -n 65; unix_release_sock() then RST the peer before JSON.
sock_py="${WORKDIR}/sock-too-long.py"
cat > "${sock_py}" <<'PY'
import os
import socket
import subprocess
import sys

wake = sys.argv[1]
parent, child = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
proc = subprocess.Popen(
    ["bash", wake],
    stdin=child,
    stdout=child,
    stderr=subprocess.PIPE,
    env=os.environ.copy(),
    close_fds=True,
)
child.close()
reset = False
chunks = []
try:
    parent.sendall(b"A" * 65 + b"\n")
    while True:
        try:
            buf = parent.recv(4096)
        except ConnectionResetError:
            reset = True
            break
        if not buf:
            break
        chunks.append(buf)
except ConnectionResetError:
    reset = True
finally:
    parent.close()

try:
    rc = proc.wait(timeout=10)
except subprocess.TimeoutExpired:
    proc.kill()
    proc.wait()
    sys.stdout.write("RESET=%s\nRC=timeout\nOUT=\n" % ("1" if reset else "0"))
    sys.exit(1)

out = b"".join(chunks).decode("utf-8", "replace")
sys.stdout.write("RESET=%s\nRC=%s\nOUT=%s\n" % ("1" if reset else "0", rc, out.replace("\n", "\\n")))
if reset or rc == 0 or "command_too_long" not in out:
    sys.exit(1)
sys.exit(0)
PY

set +e
sock_capture="$(
  MURRAY_CTL_BIN="${MOCK_BIN}/murray-llm-ctl" \
  MURRAY_SNAPSHOT_BIN="${MOCK_BIN}/murray-daily-snapshot" \
  ENV_FILE="${ENV_FILE}" \
  python3 "${sock_py}" "${WAKE_SH}"
)"
sock_rc=$?
set -e
if [[ "${sock_rc}" -eq 0 ]] \
  && [[ "${sock_capture}" == *"RESET=0"* ]] \
  && [[ "${sock_capture}" == *"command_too_long"* ]] \
  && [[ "${sock_capture}" != *"RC=0"* ]]; then
  ok "AF_UNIX SOCK_STREAM 65-byte command_too_long without ConnectionResetError"
else
  bad "AF_UNIX SOCK_STREAM 65-byte command_too_long without ConnectionResetError" "rc=${sock_rc} capture=${sock_capture}"
fi

# --- Allowlist accepts -------------------------------------------------------
: > "${MOCK_LOG}"
rc="$(run_wake $'STATUS_FAST\n' "${WORKDIR}/out.json" "${WORKDIR}/err.txt")"
out="$(cat "${WORKDIR}/out.json")"
assert_eq "STATUS_FAST exit 0" "${rc}" "0"
assert_contains "STATUS_FAST json" "${out}" '"rss":"skipped"'
assert_contains "STATUS_FAST invoked ctl" "$(cat "${MOCK_LOG}")" "status --fast --json"

: > "${MOCK_LOG}"
rc="$(run_wake $'STATUS\n' "${WORKDIR}/out.json" "${WORKDIR}/err.txt")"
out="$(cat "${WORKDIR}/out.json")"
assert_eq "STATUS exit 0" "${rc}" "0"
assert_contains "STATUS invoked ctl" "$(cat "${MOCK_LOG}")" "status --json"

: > "${MOCK_LOG}"
rc="$(run_wake $'ENSURE_UP_NORMAL\n' "${WORKDIR}/out.json" "${WORKDIR}/err.txt")"
assert_eq "ENSURE_UP_NORMAL exit 0" "${rc}" "0"
assert_contains "ENSURE_UP_NORMAL invoked ctl" "$(cat "${MOCK_LOG}")" "ensure-up --profile normal --progress-json"

: > "${MOCK_LOG}"
rc="$(run_wake $'TOUCH\n' "${WORKDIR}/out.json" "${WORKDIR}/err.txt")"
out="$(cat "${WORKDIR}/out.json")"
assert_eq "TOUCH exit 0" "${rc}" "0"
assert_eq "TOUCH json" "${out}" '{"ok":true,"action":"touch"}'
assert_contains "TOUCH invoked ctl" "$(cat "${MOCK_LOG}")" "touch"

: > "${MOCK_LOG}"
rc="$(run_wake $'STOP\n' "${WORKDIR}/out.json" "${WORKDIR}/err.txt")"
out="$(cat "${WORKDIR}/out.json")"
assert_eq "STOP exit 0" "${rc}" "0"
assert_eq "STOP json" "${out}" '{"ok":true,"action":"stop"}'

: > "${SNAP_LOG}"
rc="$(run_wake $'REFRESH_SNAPSHOT\n' "${WORKDIR}/out.json" "${WORKDIR}/err.txt")"
out="$(cat "${WORKDIR}/out.json")"
assert_eq "REFRESH_SNAPSHOT exit 0" "${rc}" "0"
assert_eq "REFRESH_SNAPSHOT json" "${out}" '{"ok":true,"action":"refresh_snapshot","rc":0}'
assert_contains "REFRESH_SNAPSHOT invoked snapshot" "$(cat "${SNAP_LOG}")" "--now"

# CRLF accepted after stripping CR only
: > "${MOCK_LOG}"
rc="$(run_wake $'STATUS_FAST\r\n' "${WORKDIR}/out.json" "${WORKDIR}/err.txt")"
assert_eq "STATUS_FAST CRLF exit 0" "${rc}" "0"

# --- ENSURE_UP_SOLO portal gate ---------------------------------------------
printf 'LLM_SOLO_KEEP_PORTAL=0\n' >> "${ENV_FILE}"
: > "${MOCK_LOG}"
rc="$(run_wake $'ENSURE_UP_SOLO\n' "${WORKDIR}/out.json" "${WORKDIR}/err.txt")"
out="$(cat "${WORKDIR}/out.json")"
if [[ "${rc}" != "0" ]] && [[ "${out}" == *'solo_disabled_for_web'* ]]; then
  ok "ENSURE_UP_SOLO rejected when LLM_SOLO_KEEP_PORTAL=0"
else
  bad "ENSURE_UP_SOLO rejected when LLM_SOLO_KEEP_PORTAL=0" "rc=${rc} out=${out}"
fi
if [[ -s "${MOCK_LOG}" ]]; then
  bad "ENSURE_UP_SOLO=0 did not invoke ctl" "$(cat "${MOCK_LOG}")"
else
  ok "ENSURE_UP_SOLO=0 did not invoke ctl"
fi

# restore portal=1 (last assignment wins in read_env_var)
printf 'LLM_SOLO_KEEP_PORTAL=1\n' >> "${ENV_FILE}"
: > "${MOCK_LOG}"
rc="$(run_wake $'ENSURE_UP_SOLO\n' "${WORKDIR}/out.json" "${WORKDIR}/err.txt")"
assert_eq "ENSURE_UP_SOLO allowed when LLM_SOLO_KEEP_PORTAL=1" "${rc}" "0"
assert_contains "ENSURE_UP_SOLO invoked ctl" "$(cat "${MOCK_LOG}")" "ensure-up --profile solo --progress-json"

# --- ctl --progress-json mock run -------------------------------------------
export PATH="${MOCK_BIN}:${PATH}"
export STACK_DIR
export MURRAY_RUN_DIR="${RUN_DIR}"
export MURRAY_STATE_DIR="${STATE_DIR}"
printf 'exited\n' > "${WORKDIR}/llm.state"
: > "${DOCKER_LOG}"

set +e
progress_out="${WORKDIR}/progress.ndjson"
progress_err="${WORKDIR}/progress.err"
bash "${CTL_SH}" ensure-up --profile normal --progress-json --force > "${progress_out}" 2> "${progress_err}"
progress_rc=$?
set -e
assert_eq "progress-json cold start exit 0" "${progress_rc}" "0"

if [[ ! -s "${progress_out}" ]]; then
  bad "progress-json emitted stdout" "empty stdout; stderr=$(cat "${progress_err}")"
else
  ok "progress-json emitted stdout"
fi

line_no=0
ndjson_ok=1
while IFS= read -r line || [[ -n "${line}" ]]; do
  line_no=$(( line_no + 1 ))
  if ! printf '%s\n' "${line}" | jq -e . >/dev/null 2>&1; then
    ndjson_ok=0
    bad "progress-json line ${line_no} is JSON" "${line}"
  fi
  remaining="$(printf '%s\n' "${line}" | jq -r '.est_remaining_sec // 0')"
  if [[ "${remaining}" =~ ^- ]]; then
    ndjson_ok=0
    bad "progress-json non-negative est_remaining_sec" "${line}"
  fi
done < "${progress_out}"
if [[ "${ndjson_ok}" -eq 1 && "${line_no}" -gt 0 ]]; then
  ok "progress-json stdout is single-line NDJSON (${line_no} lines)"
fi

if grep -q 'compose-stdout-noise' "${progress_out}"; then
  bad "progress-json stdout has no compose noise" "$(cat "${progress_out}")"
else
  ok "progress-json stdout has no compose noise"
fi

if jq -e 'select(.event=="done" and .ok==true)' "${progress_out}" >/dev/null; then
  ok "progress-json ends with done"
else
  bad "progress-json ends with done" "$(cat "${progress_out}")"
fi

timing_file="${STATE_DIR}/last-startup-timing.json"
if [[ -f "${timing_file}" ]] && jq -e '.normal.total_sec >= 0 and .normal.load_sec >= 0' "${timing_file}" >/dev/null; then
  ok "cold start wrote last-startup-timing.json"
else
  bad "cold start wrote last-startup-timing.json" "$(cat "${timing_file}" 2>/dev/null || printf 'missing')"
fi

# overtime: clamp estimate to 0 so elapsed >= est_total_sec
jq -n '{normal:{total_sec:0,load_sec:0},solo:{total_sec:0,pause_sec:0,load_sec:0}}' > "${timing_file}"
printf 'exited\n' > "${WORKDIR}/llm.state"
rm -f "${RUN_DIR}/active-profile"
set +e
bash "${CTL_SH}" ensure-up --profile normal --progress-json --force > "${WORKDIR}/overtime.ndjson" 2> "${WORKDIR}/overtime.err"
overtime_rc=$?
set -e
assert_eq "overtime run exit 0" "${overtime_rc}" "0"
if jq -e 'select(.overtime==true)' "${WORKDIR}/overtime.ndjson" >/dev/null; then
  ok "overtime true when elapsed exceeds estimate"
else
  bad "overtime true when elapsed exceeds estimate" "$(cat "${WORKDIR}/overtime.ndjson")"
fi
if jq -e 'select(.est_remaining_sec < 0)' "${WORKDIR}/overtime.ndjson" >/dev/null; then
  bad "overtime remaining stays non-negative" "$(cat "${WORKDIR}/overtime.ndjson")"
else
  ok "overtime remaining stays non-negative"
fi

# already-healthy shortcut must not rewrite timing
printf 'running\n' > "${WORKDIR}/llm.state"
printf 'normal\n' > "${RUN_DIR}/active-profile"
printf '%s\n' '{"normal":{"total_sec":30,"load_sec":22},"solo":{"total_sec":170,"pause_sec":18,"load_sec":150},"sentinel":true}' > "${timing_file}"
set +e
bash "${CTL_SH}" ensure-up --profile normal --progress-json --force > "${WORKDIR}/already.ndjson" 2> "${WORKDIR}/already.err"
already_rc=$?
set -e
assert_eq "already-healthy exit 0" "${already_rc}" "0"
if jq -e 'select(.event=="done" and .already_running==true)' "${WORKDIR}/already.ndjson" >/dev/null; then
  ok "already-healthy emits done already_running=true"
else
  bad "already-healthy emits done already_running=true" "$(cat "${WORKDIR}/already.ndjson")"
fi
if jq -e '.sentinel==true' "${timing_file}" >/dev/null; then
  ok "already-healthy does not rewrite timing file"
else
  bad "already-healthy does not rewrite timing file" "$(cat "${timing_file}")"
fi

# default ensure-up without --progress-json still works
printf 'exited\n' > "${WORKDIR}/llm.state"
rm -f "${RUN_DIR}/active-profile"
set +e
bash "${CTL_SH}" ensure-up --profile normal --force > "${WORKDIR}/plain.out" 2> "${WORKDIR}/plain.err"
plain_rc=$?
set -e
assert_eq "default ensure-up exit 0" "${plain_rc}" "0"

# status --fast --json skips docker stats and leaks no secrets
: > "${DOCKER_LOG}"
set +e
fast_json="$(bash "${CTL_SH}" status --fast --json 2> "${WORKDIR}/fast.err")"
fast_rc=$?
set -e
assert_eq "status --fast --json exit 0" "${fast_rc}" "0"
if printf '%s\n' "${fast_json}" | jq -e '.rss=="skipped" and .llm_evidence_max==1000 and .llm_solo_keep_portal==true and .timing_estimates.normal.total_sec>=0' >/dev/null; then
  ok "status --fast --json metadata"
else
  bad "status --fast --json metadata" "${fast_json}"
fi
if grep -q 'stats --no-stream' "${DOCKER_LOG}"; then
  bad "status --fast skipped docker stats" "$(cat "${DOCKER_LOG}")"
else
  ok "status --fast skipped docker stats"
fi
assert_not_contains "status --fast --json hides MEDIA_PASS" "${fast_json}" "super-secret-password-do-not-leak"
assert_not_contains "status --fast --json hides MEDIA_USER" "${fast_json}" "secret-user"
assert_not_contains "status --fast --json hides MEDIA_PASS key" "${fast_json}" "MEDIA_PASS"

set +e
fast_json_rev="$(bash "${CTL_SH}" status --json --fast 2>/dev/null)"
set -e
if printf '%s\n' "${fast_json_rev}" | jq -e '.rss=="skipped"' >/dev/null; then
  ok "status --json --fast accepted"
else
  bad "status --json --fast accepted" "${fast_json_rev}"
fi

: > "${DOCKER_LOG}"
set +e
plain_json="$(bash "${CTL_SH}" status --json 2>/dev/null)"
set -e
if printf '%s\n' "${plain_json}" | jq -e '.rss != "skipped"' >/dev/null && grep -q 'stats --no-stream' "${DOCKER_LOG}"; then
  ok "status --json still collects docker stats"
else
  bad "status --json still collects docker stats" "${plain_json} log=$(cat "${DOCKER_LOG}")"
fi

# --- Static negative scan ----------------------------------------------------
wake_src="$(cat "${WAKE_SH}")"
ctl_src="$(cat "${CTL_SH}")"
for needle in MEDIA_PASS MEDIA_USER "printenv" "/var/run/docker.sock"; do
  assert_not_contains "wake.sh negative scan ${needle}" "${wake_src}" "${needle}"
done
assert_not_contains "wake.sh does not dump .env via cat ENV_FILE" "${wake_src}" "cat \"\${ENV_FILE}\""
assert_not_contains "wake.sh does not dump .env via cat \$ENV_FILE" "${wake_src}" "cat \$ENV_FILE"
if grep -Eq 'eval |bash -c|sh -c' "${WAKE_SH}"; then
  bad "wake.sh has no eval/shell interpolation" "found eval or nested shell"
else
  ok "wake.sh has no eval/shell interpolation"
fi
assert_contains "wake.sh exact STATUS_FAST case" "${wake_src}" "STATUS_FAST)"
assert_not_contains "ctl.sh does not print MEDIA_PASS" "${ctl_src}" "MEDIA_PASS"

# --- Phase 5a.1 static regressions ------------------------------------------
audit_src="$(cat "${SCRIPT_DIR}/audit.sh")"
wake_unit_block="$(awk '
  $0 ~ /cat <<EOF > "\$\{tmp_wake_svc\}"/ { in_unit=1; next }
  in_unit && $0 == "EOF" { exit }
  in_unit { print }
' "${SCRIPT_DIR}/../modules/07-local-ai.sh")"
if [[ "${wake_unit_block}" == *"[Unit]"* ]] \
  && [[ "${wake_unit_block}" == *"CollectMode=inactive-or-failed"* ]]; then
  ok "07-local-ai.sh defines CollectMode=inactive-or-failed for murray-llm-wake@.service"
else
  bad "07-local-ai.sh defines CollectMode=inactive-or-failed for murray-llm-wake@.service" "unit block=${wake_unit_block}"
fi
assert_contains "audit.sh systemctl --failed --plain" "${audit_src}" "systemctl --failed --no-legend --plain"

printf '\n%s PASS / %s FAIL\n' "${PASS}" "${FAIL}"
if [[ "${FAIL}" -ne 0 ]]; then
  exit 1
fi
exit 0
