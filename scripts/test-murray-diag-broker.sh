#!/usr/bin/env bash
# ==============================================================================
# scripts/test-murray-diag-broker.sh — Offline allowlist and AF_UNIX tests
# ==============================================================================
set -euo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BROKER_SH="${SCRIPT_DIR}/murray-diag-broker.sh"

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
  local label="$1" got="$2" want="$3"
  if [[ "${got}" == "${want}" ]]; then
    ok "${label}"
  else
    bad "${label}" "got=${got} want=${want}"
  fi
}

WORKDIR="$(mktemp -d "${TMPDIR:-/tmp}/murray-diag-broker.XXXXXX")"
MOCK_BIN="${WORKDIR}/bin"
MOCK_LOG="${WORKDIR}/diag-args.log"
export MOCK_LOG
mkdir -p "${MOCK_BIN}"
cat > "${MOCK_BIN}/murray-diag" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "${MOCK_LOG}"
printf '{"ok":true,"domain":"mock","argv":"%s"}\n' "$*"
EOF
chmod 0755 "${MOCK_BIN}/murray-diag" "${BROKER_SH}"

bash -n "${BROKER_SH}"
bash -n "$0"

run_broker() {
  local payload="$1"
  local out_file="$2"
  local err_file="$3"
  : > "${MOCK_LOG}"
  set +e
  printf '%s' "${payload}" | \
    MURRAY_DIAG_BIN="${MOCK_BIN}/murray-diag" \
    MOCK_LOG="${MOCK_LOG}" \
    bash "${BROKER_SH}" > "${out_file}" 2> "${err_file}"
  local rc=$?
  set -e
  printf '%s\n' "${rc}"
}

reject_case() {
  local label="$1"
  local payload="$2"
  local want_error="$3"
  local rc out
  rc="$(run_broker "${payload}" "${WORKDIR}/out.json" "${WORKDIR}/err.txt")"
  out="$(cat "${WORKDIR}/out.json")"
  if [[ "${rc}" != "0" ]] && [[ "${out}" == *"\"error\":\"${want_error}\""* ]]; then
    ok "reject ${label}"
  else
    bad "reject ${label}" "rc=${rc} out=${out}"
  fi
  if [[ -s "${MOCK_LOG}" ]]; then
    bad "reject ${label} did not invoke diag" "$(cat "${MOCK_LOG}")"
  else
    ok "reject ${label} did not invoke diag"
  fi
}

reject_case "shell injection domain" $'{"domain":"os; id"}\n' "forbidden_request"
reject_case "unknown domain" $'{"domain":"nope"}\n' "forbidden_request"
reject_case "path traversal service" $'{"domain":"arr","service":"../etc/passwd"}\n' "forbidden_request"
reject_case "broken json" $'{domain:summary\n' "forbidden_request"
reject_case "empty line" $'\n' "forbidden_request"
reject_case "extra cmd field" $'{"domain":"summary","cmd":"id"}\n' "forbidden_request"
reject_case "include_stats string" $'{"domain":"docker","include_stats":"true"}\n' "forbidden_request"

long_payload="$(python3 -c 'print("{\"domain\":\"summary\",\"pad\":\"" + ("A"*520) + "\"}")')"
rc="$(run_broker "${long_payload}"$'\n' "${WORKDIR}/out.json" "${WORKDIR}/err.txt")"
out="$(cat "${WORKDIR}/out.json")"
if [[ "${rc}" != "0" ]] && [[ "${out}" == *'"error":"request_too_long"'* ]]; then
  ok "reject >512-byte line"
else
  bad "reject >512-byte line" "rc=${rc} out=${out}"
fi

sock_py="${WORKDIR}/sock-too-long.py"
cat > "${sock_py}" <<'PY'
import os
import socket
import subprocess
import sys

broker = sys.argv[1]
parent, child = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
proc = subprocess.Popen(
    ["bash", broker],
    stdin=child,
    stdout=child,
    stderr=subprocess.PIPE,
    env=os.environ.copy(),
    close_fds=True,
)
child.close()
reset = False
chunks = []
payload = b'{"domain":"summary","pad":"' + (b"A" * 520) + b'"}\n'
try:
    parent.sendall(payload)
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
if reset or rc == 0 or "request_too_long" not in out:
    sys.exit(1)
sys.exit(0)
PY

set +e
sock_capture="$(
  MURRAY_DIAG_BIN="${MOCK_BIN}/murray-diag" \
  MOCK_LOG="${MOCK_LOG}" \
  python3 "${sock_py}" "${BROKER_SH}"
)"
sock_rc=$?
set -e
if [[ "${sock_rc}" -eq 0 ]] \
  && [[ "${sock_capture}" == *"RESET=0"* ]] \
  && [[ "${sock_capture}" == *"request_too_long"* ]] \
  && [[ "${sock_capture}" != *"RC=0"* ]]; then
  ok "AF_UNIX SOCK_STREAM >512-byte request_too_long without ConnectionResetError"
else
  bad "AF_UNIX SOCK_STREAM >512-byte request_too_long without ConnectionResetError" "rc=${sock_rc} capture=${sock_capture}"
fi

accept_case() {
  local label="$1"
  local payload="$2"
  local want_args="$3"
  local rc out logged
  rc="$(run_broker "${payload}" "${WORKDIR}/out.json" "${WORKDIR}/err.txt")"
  out="$(cat "${WORKDIR}/out.json")"
  logged="$(cat "${MOCK_LOG}" 2>/dev/null || true)"
  assert_eq "${label} exit 0" "${rc}" "0"
  if [[ "${out}" == *'"ok":true'* ]]; then
    ok "${label} json ok"
  else
    bad "${label} json ok" "${out}"
  fi
  assert_eq "${label} argv" "${logged}" "${want_args}"
}

accept_case "summary default" $'{"domain":"summary"}\n' "--domain summary --tail 40 --json"
accept_case "omitted domain defaults summary" $'{}\n' "--domain summary --tail 40 --json"
accept_case "arr service tail clamp" $'{"domain":"arr","service":"prowlarr","tail":999}\n' "--domain arr --tail 200 --json --service prowlarr"
accept_case "docker include_stats" $'{"domain":"docker","include_stats":true}\n' "--domain docker --tail 40 --json --include-stats"

src="$(cat "${BROKER_SH}")"
for needle in MEDIA_PASS "cat ENV_FILE" "/api/ask" "cat \$ENV_FILE"; do
  if [[ "${src}" == *"${needle}"* ]]; then
    bad "broker negative scan ${needle}"
  else
    ok "broker negative scan ${needle}"
  fi
done
if grep -Eq '(^|[^[:alnum:]_])eval([^[:alnum:]_]|$)' "${BROKER_SH}"; then
  bad "broker has no eval/shell interpolation"
else
  ok "broker has no eval/shell interpolation"
fi

printf '%s PASS / %s FAIL\n' "${PASS}" "${FAIL}"
if [[ "${FAIL}" -ne 0 ]]; then
  exit 1
fi
exit 0
