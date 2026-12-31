#!/usr/bin/env bash
# ==============================================================================
# scripts/murray-diag-broker.sh — Allowlisted Unix-socket diagnostic broker
# Reads ONE JSON line (<= 512 bytes). Allowlist only. Zero secrets.
# Drains the trailing newline so Linux AF_UNIX does not RST on long lines.
# ==============================================================================
set -euo pipefail

DIAG_BIN="${MURRAY_DIAG_BIN:-/usr/local/bin/murray-diag}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ ! -x "${DIAG_BIN}" && -f "${SCRIPT_DIR}/murray-diag.py" ]]; then
  DIAG_BIN="${SCRIPT_DIR}/murray-diag.py"
fi

emit_json() {
  printf '%s\n' "$1"
}

raw_line=""
IFS= read -r -t 5 -n 1024 raw_line || true

if [[ "${#raw_line}" -gt 512 ]]; then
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

DOMAINS = {"summary", "os", "net", "storage", "docker", "arr", "media", "portal", "all"}
SERVICE_RE = re.compile(r"^[a-z0-9._-]{1,40}$")
ALLOWED = {"domain", "service", "tail", "include_stats"}

def fail() -> None:
    sys.stdout.write("ERR\n")
    raise SystemExit(1)

raw = sys.stdin.read()
try:
    payload = json.loads(raw)
except json.JSONDecodeError:
    fail()
if not isinstance(payload, dict):
    fail()
if any(key not in ALLOWED for key in payload):
    fail()
domain = payload.get("domain", "summary")
if not isinstance(domain, str) or domain not in DOMAINS:
    fail()
service = payload.get("service", None)
if service in (None, ""):
    service_out = "-"
elif isinstance(service, str) and SERVICE_RE.fullmatch(service):
    service_out = service
else:
    fail()
tail = payload.get("tail", 40)
if isinstance(tail, bool) or not isinstance(tail, int):
    fail()
if tail < 0:
    tail = 0
elif tail > 200:
    tail = 200
include_stats = payload.get("include_stats", False)
if not isinstance(include_stats, bool):
    fail()
sys.stdout.write("OK\n")
sys.stdout.write(domain + "\n")
sys.stdout.write(service_out + "\n")
sys.stdout.write(str(tail) + "\n")
sys.stdout.write("1\n" if include_stats else "0\n")
')"; then
  emit_json '{"ok":false,"error":"forbidden_request"}'
  exit 1
fi

status=""
domain=""
service=""
tail=""
include_stats=""
{
  IFS= read -r status
  IFS= read -r domain
  IFS= read -r service
  IFS= read -r tail
  IFS= read -r include_stats
} <<< "${parsed}"

if [[ "${status}" != "OK" ]]; then
  emit_json '{"ok":false,"error":"forbidden_request"}'
  exit 1
fi

args=(--domain "${domain}" --tail "${tail}" --json)
if [[ "${service}" != "-" ]]; then
  args+=(--service "${service}")
fi
if [[ "${include_stats}" == "1" ]]; then
  args+=(--include-stats)
fi

if [[ -x "${DIAG_BIN}" ]]; then
  exec "${DIAG_BIN}" "${args[@]}"
fi
if [[ -f "${DIAG_BIN}" ]]; then
  exec python3 -B "${DIAG_BIN}" "${args[@]}"
fi
emit_json '{"ok":false,"error":"diag_unavailable"}'
exit 1
