#!/usr/bin/env bash
# ==============================================================================
# scripts/test-snapshot-redaction.sh — Negative secret-leak tests for snapshots
# Exercises the exact production redactor, post-redaction assertion, 14-day
# retention, and relative latest.md symlink. No root required.
# ==============================================================================
set -euo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SNAPSHOT_SH="${SCRIPT_DIR}/murray-daily-snapshot.sh"
PASS=0
FAIL=0

pass() {
  PASS=$((PASS + 1))
  printf 'PASS  %s\n' "$1"
}

fail() {
  FAIL=$((FAIL + 1))
  printf 'FAIL  %s\n' "$1" >&2
}

WORKDIR="$(mktemp -d "${TMPDIR:-/tmp}/murray-snapshot-test.XXXXXX")"
cleanup() {
  rm -rf "${WORKDIR}"
}
trap cleanup EXIT

export STATUS_DIR="${WORKDIR}/status"
export AI_ROOT="${WORKDIR}/ai-kb"
export LOCK_FILE="${WORKDIR}/snapshot.lock"
export SKIP_KB_SYNC=1
export COOLDOWN_SEC=0
export ENV_FILE="${WORKDIR}/missing.env"
export BACKUP_ENV="${WORKDIR}/missing-backup.env"
export CONFIG_ROOT="${WORKDIR}/config"
mkdir -p "${STATUS_DIR}" "${AI_ROOT}/db" "${CONFIG_ROOT}"

bash -n "${SNAPSHOT_SH}"
bash -n "$0"

SYNTHETIC="${WORKDIR}/synthetic.txt"
cat > "${SYNTHETIC}" <<'EOF'
MEDIA_PASS=SuperSecretTest123
PLEX_CLAIM=claim-SuperSecretTest123
BACKUP_ENCRYPTION_KEY=BackupKeyTest99
<ApiKey>deadbeef0123456789abcdef01234567</ApiKey>
<Password>XmlPasswordValue99</Password>
Authorization: Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.fake-payload.sig
Authorization: Basic bXVycmF5OlN1cGVyU2VjcmV0
https://murray:MyPass99@host/api
https://example.invalid/api?apikey=QuerySecretToken99&token=QueryTokenValue88
token=StandaloneTokenValue77
-----BEGIN PRIVATE KEY-----
MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC7FAKESECRETTESTKEYMATERIAL0123456789
-----END PRIVATE KEY-----
safe telemetry line: kernel 6.8.0 and SMART PASSED
EOF

REDACTED_OUT="${WORKDIR}/redacted.txt"
if bash "${SNAPSHOT_SH}" --redact-stdin < "${SYNTHETIC}" > "${REDACTED_OUT}"; then
  pass "redactor exited 0"
else
  fail "redactor exited non-zero"
fi

LEAK=0
for needle in \
  'SuperSecretTest123' \
  'claim-SuperSecretTest123' \
  'BackupKeyTest99' \
  'deadbeef0123456789abcdef01234567' \
  'XmlPasswordValue99' \
  'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.fake-payload.sig' \
  'bXVycmF5OlN1cGVyU2VjcmV0' \
  'MyPass99' \
  'QuerySecretToken99' \
  'QueryTokenValue88' \
  'StandaloneTokenValue77' \
  'FAKESECRETTESTKEYMATERIAL0123456789' \
  'BEGIN PRIVATE KEY'; do
  if grep -Fq "${needle}" "${REDACTED_OUT}"; then
    fail "secret leaked after redaction: ${needle}"
    LEAK=1
  fi
done
if [[ "${LEAK}" -eq 0 ]]; then
  pass "no synthetic secret strings remain after redaction"
fi

if grep -Fq '[REDACTED]' "${REDACTED_OUT}" && grep -Fq '[REDACTED PRIVATE KEY]' "${REDACTED_OUT}"; then
  pass "redaction markers are present"
else
  fail "expected [REDACTED] markers missing"
fi

if grep -Fq 'Authorization: Bearer [REDACTED]' "${REDACTED_OUT}" && grep -Fq 'Authorization: Basic [REDACTED]' "${REDACTED_OUT}"; then
  pass "Authorization Bearer/Basic markers preserved"
else
  fail "Authorization Bearer/Basic redaction form mismatch"
fi

if grep -Fq 'safe telemetry line: kernel 6.8.0 and SMART PASSED' "${REDACTED_OUT}"; then
  pass "non-secret telemetry text preserved"
else
  fail "non-secret telemetry text was lost"
fi

if bash "${SNAPSHOT_SH}" --assert-redacted-stdin < "${REDACTED_OUT}"; then
  pass "post-redaction assertion accepts redacted output"
else
  fail "post-redaction assertion rejected clean output"
fi

if bash "${SNAPSHOT_SH}" --assert-redacted-stdin < "${SYNTHETIC}"; then
  fail "post-redaction assertion accepted unredacted secrets"
else
  pass "post-redaction assertion rejects unredacted secrets"
fi

# Live-value scrub: readable fake .env / backup env / config.xml, never logged.
LIVE_ENV="${WORKDIR}/live.env"
LIVE_BACKUP="${WORKDIR}/live-backup.env"
LIVE_XML_DIR="${CONFIG_ROOT}/sonarr"
mkdir -p "${LIVE_XML_DIR}"
printf 'MEDIA_PASS=LiveMediaPassValue\nPLEX_CLAIM=LivePlexClaimValue99\n' > "${LIVE_ENV}"
printf 'BACKUP_ENCRYPTION_KEY=LiveBackupKeyValue\n' > "${LIVE_BACKUP}"
printf '<Config><ApiKey>abcdef0123456789abcdef0123456789</ApiKey></Config>\n' > "${LIVE_XML_DIR}/config.xml"

LIVE_IN="${WORKDIR}/live-in.txt"
cat > "${LIVE_IN}" <<'EOF'
note: LiveMediaPassValue appeared in a journal line
note: LivePlexClaimValue99 appeared without a key label
note: LiveBackupKeyValue appeared in backup output
note: abcdef0123456789abcdef0123456789 appeared as a bare API key
EOF

LIVE_OUT="${WORKDIR}/live-out.txt"
ENV_FILE="${LIVE_ENV}" BACKUP_ENV="${LIVE_BACKUP}" CONFIG_ROOT="${CONFIG_ROOT}" \
  bash "${SNAPSHOT_SH}" --redact-stdin < "${LIVE_IN}" > "${LIVE_OUT}"

LIVE_LEAK=0
for needle in LiveMediaPassValue LivePlexClaimValue99 LiveBackupKeyValue abcdef0123456789abcdef0123456789; do
  if grep -Fq "${needle}" "${LIVE_OUT}"; then
    fail "live-value scrub leaked ${needle}"
    LIVE_LEAK=1
  fi
done
if [[ "${LIVE_LEAK}" -eq 0 ]]; then
  pass "live-value scrub removed readable host secrets"
fi

# CONFIG_ROOT only inside ENV_FILE (not exported) + Bazarr apikey live-scrub.
ENVONLY_CFG="${WORKDIR}/envonly-config"
ENVONLY_ENV="${WORKDIR}/envonly.env"
mkdir -p "${ENVONLY_CFG}/sonarr" "${ENVONLY_CFG}/bazarr/config"
printf 'CONFIG_ROOT=%s\n' "${ENVONLY_CFG}" > "${ENVONLY_ENV}"
printf '<Config><ApiKey>sonarrEnvOnlyKey0123456789abcd</ApiKey></Config>\n' \
  > "${ENVONLY_CFG}/sonarr/config.xml"
cat > "${ENVONLY_CFG}/bazarr/config/config.yaml" <<'EOF'
auth:
  apikey: BazarrEnvOnlyApiKey99
EOF

ENVONLY_IN="${WORKDIR}/envonly-in.txt"
cat > "${ENVONLY_IN}" <<'EOF'
note: sonarrEnvOnlyKey0123456789abcd appeared as a bare *arr API key
note: BazarrEnvOnlyApiKey99 appeared as a bare Bazarr apikey
EOF

ENVONLY_OUT="${WORKDIR}/envonly-out.txt"
if (
  unset CONFIG_ROOT
  ENV_FILE="${ENVONLY_ENV}" BACKUP_ENV="${WORKDIR}/missing-backup.env" \
    bash "${SNAPSHOT_SH}" --redact-stdin < "${ENVONLY_IN}" > "${ENVONLY_OUT}"
); then
  ENVONLY_LEAK=0
  for needle in sonarrEnvOnlyKey0123456789abcd BazarrEnvOnlyApiKey99; do
    if grep -Fq "${needle}" "${ENVONLY_OUT}"; then
      fail "non-exported CONFIG_ROOT live-scrub leaked ${needle}"
      ENVONLY_LEAK=1
    fi
  done
  if [[ "${ENVONLY_LEAK}" -eq 0 ]]; then
    pass "non-exported CONFIG_ROOT from ENV_FILE live-scrubs *arr and Bazarr keys"
  fi
else
  fail "non-exported CONFIG_ROOT redactor invocation failed"
fi

# 14-day retention + relative latest.md symlink
RET_DIR="${WORKDIR}/retention-status"
mkdir -p "${RET_DIR}"
day=1
while [[ "${day}" -le 20 ]]; do
  stamp="$(printf '2026-12-%02d' "${day}")"
  printf '# snapshot %s\n\n## Ubuntu OS, Kernel & Pending Updates\nfixture %s\n' "${stamp}" "${stamp}" > "${RET_DIR}/${stamp}.md"
  day=$((day + 1))
done
ln -sfn "${RET_DIR}/2026-12-20.md" "${RET_DIR}/latest.md"

STATUS_DIR="${RET_DIR}" LOCK_FILE="${WORKDIR}/retention.lock" \
  bash "${SNAPSHOT_SH}" --retention-only

remain_count="$(find "${RET_DIR}" -maxdepth 1 -type f -name '20*.md' | wc -l | tr -d ' ')"
if [[ "${remain_count}" -eq 14 ]]; then
  pass "retention kept exactly 14 newest snapshots"
else
  fail "retention kept ${remain_count} files, expected 14"
fi

if [[ -f "${RET_DIR}/2026-12-07.md" && -f "${RET_DIR}/2026-12-20.md" && ! -e "${RET_DIR}/2026-12-06.md" && ! -e "${RET_DIR}/2026-12-01.md" ]]; then
  pass "retention dropped the 6 oldest snapshots"
else
  fail "retention kept/dropped the wrong snapshot files"
fi

latest_target="$(readlink "${RET_DIR}/latest.md" || true)"
if [[ "${latest_target}" == "2026-12-20.md" ]]; then
  pass "latest.md is a relative symlink to the newest snapshot"
else
  fail "latest.md target is '${latest_target}', expected relative 2026-12-20.md"
fi

# Collector smoke: missing optional binaries must not crash; headings must exist.
SMOKE_STATUS="${WORKDIR}/smoke-status"
mkdir -p "${SMOKE_STATUS}"
if STATUS_DIR="${SMOKE_STATUS}" LOCK_FILE="${WORKDIR}/smoke.lock" \
  bash "${SNAPSHOT_SH}" --now; then
  pass "unprivileged --now collector completed"
else
  fail "unprivileged --now collector failed"
fi

TODAY="$(date +%Y-%m-%d)"
if [[ -s "${SMOKE_STATUS}/${TODAY}.md" ]]; then
  pass "collector wrote a non-empty dated snapshot"
else
  fail "collector did not write ${TODAY}.md"
fi

smoke_link="$(readlink "${SMOKE_STATUS}/latest.md" || true)"
if [[ "${smoke_link}" == "${TODAY}.md" ]]; then
  pass "collector latest.md is a relative symlink"
else
  fail "collector latest.md target is '${smoke_link}'"
fi

HEADING_MISS=0
while IFS= read -r heading; do
  if ! grep -Fq "${heading}" "${SMOKE_STATUS}/${TODAY}.md"; then
    fail "missing heading: ${heading}"
    HEADING_MISS=1
  fi
done <<'EOF'
## Ubuntu OS, Kernel & Pending Updates
## Systemd Units & Recent Journal Errors (24h, Sanitized)
## Hardware, RAM, Swap & Disk Health (SMART)
## Network, Wi-Fi, Firewall & mDNS
## Docker Containers & Live Resource Usage
## Backups & Stack Summary (`murray-info --no-secrets`)
EOF
if [[ "${HEADING_MISS}" -eq 0 ]]; then
  pass "all six stable Markdown headings are present"
fi

if bash "${SNAPSHOT_SH}" --assert-redacted-stdin < "${SMOKE_STATUS}/${TODAY}.md"; then
  pass "collector output passes the post-redaction assertion"
else
  fail "collector output failed the post-redaction assertion"
fi

if grep -Eq 'apt-get update|docker inspect|docker logs' "${SNAPSHOT_SH}"; then
  fail "collector script contains a forbidden mutating/secret-dumping command"
else
  pass "collector script omits apt-get update, docker inspect, and docker logs"
fi

printf '\nRedaction tests: %d PASS | %d FAIL\n' "${PASS}" "${FAIL}"
if [[ "${FAIL}" -gt 0 ]]; then
  exit 1
fi
