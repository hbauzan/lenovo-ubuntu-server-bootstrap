#!/usr/bin/env bash
# ==============================================================================
# scripts/murray-daily-snapshot.sh — Read-only daily host telemetry snapshot
# Collects sanitized Ubuntu/Docker/SMART/backup facts into /srv/ai-kb/status/.
# Never mutates packages, containers, configs, or network state.
# Never refreshes APT indexes, never dumps container env, never dumps container logs.
# ==============================================================================
set -euo pipefail
IFS=$'\n\t'

SOURCE_PATH="${BASH_SOURCE[0]}"
if command -v readlink >/dev/null 2>&1; then
  SOURCE_PATH="$(readlink -f "${SOURCE_PATH}" 2>/dev/null || printf '%s' "${SOURCE_PATH}")"
fi
SCRIPT_DIR="$(cd "$(dirname "${SOURCE_PATH}")" && pwd)"

STACK_DIR="${STACK_DIR:-/opt/stacks/media}"
ENV_FILE="${ENV_FILE:-${STACK_DIR}/.env}"
BACKUP_ENV="${BACKUP_ENV:-/etc/media-backup.env}"
RETENTION_KEEP="${RETENTION_KEEP:-14}"
COOLDOWN_SEC="${COOLDOWN_SEC:-60}"
SKIP_KB_SYNC="${SKIP_KB_SYNC:-0}"
KB_SYNC_BIN="${KB_SYNC_BIN:-/usr/local/bin/murray-kb-sync}"

ACTION="collect"
MODE="on-demand"
LOCK_HELD=0
LOCK_DIR=""
LOCK_FD_OPEN=0

log() { printf '[murray-daily-snapshot] %s\n' "$*" >&2; }
die() { printf '[murray-daily-snapshot] ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
Usage: murray-daily-snapshot.sh [options]

Read-only daily host telemetry collector with secret redaction.

Options:
  --mode daily-timer|on-demand   Capture mode label (default: on-demand)
  --now, --fresh                 On-demand refresh (Phase 4 murray-ask --fresh)
  --redact-stdin                 Redact stdin with the production redactor
  --assert-redacted-stdin        Exit 0 only if stdin passes the secret assertion
  --retention-only               Apply 14-day retention + relative latest.md
  -h, --help                     Show this help

Environment overrides (tests / non-standard roots):
  AI_ROOT STATUS_DIR LOCK_FILE SKIP_KB_SYNC=1 COOLDOWN_SEC RETENTION_KEEP
  ENV_FILE BACKUP_ENV CONFIG_ROOT TARGET_USER PUID PGID
EOF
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
  ' "${env_file}" 2>/dev/null || true)"
  if [[ -z "${val}" ]]; then
    printf '%s\n' "${default_val}"
  else
    printf '%s\n' "${val}"
  fi
}

# Honor explicit caller overrides; otherwise read AI_ROOT from ENV_FILE.
if [[ -z "${AI_ROOT+x}" ]]; then
  AI_ROOT="$(read_env_var "${ENV_FILE}" "AI_ROOT" "/srv/ai-kb")"
fi
if [[ -z "${STATUS_DIR+x}" ]]; then
  STATUS_DIR="${AI_ROOT}/status"
fi

have_cmd() {
  command -v "$1" >/dev/null 2>&1
}

is_root() {
  [[ "${EUID}" -eq 0 ]]
}

resolve_identity() {
  local detected=""
  if [[ -n "${TARGET_USER:-}" && "${TARGET_USER}" != "root" ]] && id "${TARGET_USER}" >/dev/null 2>&1; then
    detected="${TARGET_USER}"
  elif [[ -n "${SUDO_USER:-}" && "${SUDO_USER}" != "root" ]] && id "${SUDO_USER}" >/dev/null 2>&1; then
    detected="${SUDO_USER}"
  elif ! is_root; then
    detected="$(id -un 2>/dev/null || true)"
  else
    detected="$(awk -F: '$3 >= 1000 && $3 < 65000 && $7 !~ /(nologin|false)$/ {print $1; exit}' /etc/passwd 2>/dev/null || true)"
  fi
  TARGET_USER="${detected}"

  local env_puid env_pgid
  env_puid="$(read_env_var "${ENV_FILE}" "PUID" "")"
  env_pgid="$(read_env_var "${ENV_FILE}" "PGID" "")"
  if [[ -z "${PUID:-}" ]]; then
    if [[ -n "${env_puid}" ]]; then
      PUID="${env_puid}"
    elif [[ -n "${TARGET_USER}" ]]; then
      PUID="$(id -u "${TARGET_USER}" 2>/dev/null || printf '1000')"
    else
      PUID="$(id -u)"
    fi
  fi
  if [[ -z "${PGID:-}" ]]; then
    if [[ -n "${env_pgid}" ]]; then
      PGID="${env_pgid}"
    elif [[ -n "${TARGET_USER}" ]]; then
      PGID="$(id -g "${TARGET_USER}" 2>/dev/null || printf '1000')"
    else
      PGID="$(id -g)"
    fi
  fi

  if [[ -z "${CONFIG_ROOT:-}" ]]; then
    CONFIG_ROOT="$(read_env_var "${ENV_FILE}" "CONFIG_ROOT" "${STACK_DIR}/config")"
  fi
}

resolve_lock_file() {
  if [[ -n "${LOCK_FILE:-}" ]]; then
    return 0
  fi
  # Shared operator-owned status dir avoids root-vs-user EACCES on /run locks.
  LOCK_FILE="${STATUS_DIR}/.snapshot.lock"
}

python_redactor() {
  local mode="$1"
  ENV_FILE="${ENV_FILE}" BACKUP_ENV="${BACKUP_ENV}" CONFIG_ROOT="${CONFIG_ROOT}" \
    python3 -c "$(cat <<'PY'
import os
import re
import sys
from pathlib import Path

MODE = sys.argv[1] if len(sys.argv) > 1 else "redact"
TEXT = sys.stdin.read()

PEM_RE = re.compile(
    r"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----.*?-----END [A-Z0-9 ]*PRIVATE KEY-----",
    re.DOTALL,
)
AUTH_RE = re.compile(r"(?i)(Authorization:\s*)(Bearer|Basic)\s+\S+")
XML_API_RE = re.compile(r"(?i)<ApiKey>[^<]*</ApiKey>")
XML_PASS_RE = re.compile(r"(?i)<Password>[^<]*</Password>")
URL_CRED_RE = re.compile(
    r"([a-zA-Z][a-zA-Z0-9+.-]*://)([^/\s:@]+):([^/\s@]+)@"
)
QUERY_RE = re.compile(
    r"(?i)([?&](?:apikey|api[_-]?key|token|key|secret|password|pass|claim)=)[^&\s]+"
)
ASSIGN_RE = re.compile(
    r"(?i)\b(?!Authorization\b)([A-Z0-9_.-]*(?:password|passwd|pass|secret|api[_-]?key|token|auth|claim|encryption[_-]?key)[A-Z0-9_.-]*)\s*[:=]\s*\S+"
)
GENERIC_RE = re.compile(
    r"(?i)(password|passwd|pass|secret|api[_-]?key|token|auth|claim|encryption[_-]?key)\s*[:=]\s*\S+"
)

ASSERT_RES = [
    re.compile(r"BEGIN [A-Z0-9 ]*PRIVATE KEY"),
    re.compile(r"(?i)<ApiKey>(?!\[REDACTED\])[^<\s][^<]*</ApiKey>"),
    re.compile(r"(?i)<Password>(?!\[REDACTED\])[^<\s][^<]*</Password>"),
    re.compile(r"(?i)Authorization:\s*(?:Bearer|Basic)\s+(?!\[REDACTED\])\S+"),
    re.compile(
        r"[a-zA-Z][a-zA-Z0-9+.-]*://[^/\s:@]+:(?!\[REDACTED\]@)[^/\s@]+@"
    ),
    re.compile(
        r"(?i)(?:MEDIA_PASS|PLEX_CLAIM|BACKUP_ENCRYPTION_KEY)\s*[:=]\s*(?!\[REDACTED\])\S+"
    ),
]


def parse_env(path: Path) -> dict:
    values = {}
    try:
        raw = path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return values
    for line in raw.splitlines():
        stripped = line.strip()
        if not stripped or stripped.startswith("#") or "=" not in stripped:
            continue
        key, value = stripped.split("=", 1)
        key = key.strip()
        value = value.strip().strip("'").strip('"')
        values[key] = value
    return values


def collect_live_secrets() -> list:
    secrets = []
    env_file = Path(os.environ.get("ENV_FILE", "/opt/stacks/media/.env"))
    backup_env = Path(os.environ.get("BACKUP_ENV", "/etc/media-backup.env"))
    config_root = Path(
        os.environ.get("CONFIG_ROOT", "/opt/stacks/media/config")
    )

    env_vals = parse_env(env_file) if env_file.is_file() else {}
    for key in ("MEDIA_PASS", "PLEX_CLAIM"):
        value = env_vals.get(key, "")
        if len(value) >= 6:
            secrets.append(value)

    backup_vals = parse_env(backup_env) if backup_env.is_file() else {}
    backup_key = backup_vals.get("BACKUP_ENCRYPTION_KEY", "")
    if len(backup_key) >= 6:
        secrets.append(backup_key)

    xml_re = re.compile(r"<ApiKey>\s*([^<]+?)\s*</ApiKey>", re.IGNORECASE)
    if config_root.is_dir():
        for xml_path in sorted(config_root.glob("*/config.xml")):
            try:
                xml_text = xml_path.read_text(encoding="utf-8", errors="replace")
            except OSError:
                continue
            for match in xml_re.finditer(xml_text):
                value = match.group(1).strip()
                if len(value) >= 16:
                    secrets.append(value)

    def extract_bazarr_apikey(cfg_path: Path) -> str:
        try:
            raw = cfg_path.read_text(encoding="utf-8", errors="replace")
        except OSError:
            return ""
        suffix = cfg_path.suffix.lower()
        in_auth = False
        if suffix in {".yaml", ".yml"}:
            for line in raw.splitlines():
                if line.startswith("auth:"):
                    in_auth = True
                    continue
                if line and not line[:1].isspace():
                    in_auth = False
                if in_auth:
                    stripped = line.lstrip()
                    if stripped.startswith("apikey:"):
                        value = stripped.split(":", 1)[1]
                        return "".join(
                            ch for ch in value if ch not in "\"' \t"
                        )
        else:
            for line in raw.splitlines():
                stripped = line.strip()
                if stripped.lower() == "[auth]":
                    in_auth = True
                    continue
                if stripped.startswith("["):
                    in_auth = False
                if in_auth and "=" in line:
                    key, value = line.split("=", 1)
                    if key.strip().lower() == "apikey":
                        return "".join(value.split())
        return ""

    for bazarr_cfg in (
        config_root / "bazarr" / "config" / "config.yaml",
        config_root / "bazarr" / "config.yaml",
        config_root / "bazarr" / "config" / "config.ini",
        config_root / "bazarr" / "config.ini",
    ):
        if not bazarr_cfg.is_file():
            continue
        bazarr_key = extract_bazarr_apikey(bazarr_cfg)
        if len(bazarr_key) >= 16:
            secrets.append(bazarr_key)

    # Longest first so substrings cannot leave fragments behind.
    unique = []
    seen = set()
    for item in sorted(set(secrets), key=len, reverse=True):
        if item and item not in seen and item != "[REDACTED]":
            seen.add(item)
            unique.append(item)
    return unique


LIVE_SECRETS = collect_live_secrets()


def redact(text: str) -> str:
    text = PEM_RE.sub("[REDACTED PRIVATE KEY]", text)
    text = AUTH_RE.sub(r"\1\2 [REDACTED]", text)
    text = XML_API_RE.sub("<ApiKey>[REDACTED]</ApiKey>", text)
    text = XML_PASS_RE.sub("<Password>[REDACTED]</Password>", text)
    text = URL_CRED_RE.sub(r"\1\2:[REDACTED]@", text)
    text = QUERY_RE.sub(r"\1[REDACTED]", text)
    text = ASSIGN_RE.sub(r"\1=[REDACTED]", text)
    text = GENERIC_RE.sub(r"\1=[REDACTED]", text)
    for secret in LIVE_SECRETS:
        text = text.replace(secret, "[REDACTED]")
    return text


def assert_clean(text: str) -> None:
    problems = []
    for pattern in ASSERT_RES:
        if pattern.search(text):
            problems.append(pattern.pattern)
    for secret in LIVE_SECRETS:
        if secret and secret in text:
            problems.append("live-secret-literal")
            break
    if problems:
        sys.stderr.write(
            "[murray-daily-snapshot] ERROR: post-redaction secret assertion failed\n"
        )
        sys.exit(1)


if MODE == "redact":
    sys.stdout.write(redact(TEXT))
elif MODE == "assert":
    assert_clean(TEXT)
else:
    sys.stderr.write("unknown redactor mode\n")
    sys.exit(2)
PY
)" "${mode}"
}

redact_stream() {
  python_redactor redact
}

assert_redacted_stream() {
  python_redactor assert
}

ensure_status_dir() {
  mkdir -p "${STATUS_DIR}"
}

own_path() {
  local path="$1"
  [[ -e "${path}" || -L "${path}" ]] || return 0
  if [[ ! -L "${path}" ]]; then
    chmod 0644 "${path}" 2>/dev/null || true
  fi
  if is_root; then
    chown -h "${PUID}:${PGID}" "${path}" 2>/dev/null || true
  fi
}

fix_runtime_ownership() {
  is_root || return 0
  if [[ -d "${STATUS_DIR}" ]]; then
    chown "${PUID}:${PGID}" "${STATUS_DIR}" 2>/dev/null || true
    local item
    shopt -s nullglob
    for item in "${STATUS_DIR}"/20*.md "${STATUS_DIR}/latest.md" "${STATUS_DIR}"/.snapshot.lock "${STATUS_DIR}"/.snapshot.lock.stamp "${STATUS_DIR}"/.*.md.tmp.*; do
      own_path "${item}"
    done
    if [[ -e "${STATUS_DIR}/.snapshot.lock" && ! -L "${STATUS_DIR}/.snapshot.lock" ]]; then
      chmod 0664 "${STATUS_DIR}/.snapshot.lock" 2>/dev/null || true
    fi
    shopt -u nullglob
  fi
  local db_dir="${AI_ROOT}/db"
  if [[ -d "${db_dir}" ]]; then
    chown "${PUID}:${PGID}" "${db_dir}" 2>/dev/null || true
    local db_item
    shopt -s nullglob
    for db_item in "${db_dir}/local-state.sqlite" "${db_dir}/local-state.sqlite.tmp" "${db_dir}/local-state.manifest.json"; do
      if [[ -e "${db_item}" ]]; then
        chown "${PUID}:${PGID}" "${db_item}" 2>/dev/null || true
        chmod 0644 "${db_item}" 2>/dev/null || true
      fi
    done
    shopt -u nullglob
  fi
}

release_lock() {
  if [[ "${LOCK_HELD}" -ne 1 ]]; then
    return 0
  fi
  if [[ "${LOCK_FD_OPEN}" -eq 1 ]]; then
    flock -u 9 2>/dev/null || true
    exec 9>&- || true
    LOCK_FD_OPEN=0
  fi
  if [[ -n "${LOCK_DIR}" && -d "${LOCK_DIR}" ]]; then
    rm -rf "${LOCK_DIR}"
  fi
  LOCK_HELD=0
}

acquire_lock() {
  resolve_lock_file
  local lock_parent
  lock_parent="$(dirname "${LOCK_FILE}")"
  mkdir -p "${lock_parent}"

  if have_cmd flock; then
    if ! exec 9>>"${LOCK_FILE}"; then
      LOCK_FILE="${STATUS_DIR}/.snapshot.lock"
      mkdir -p "${STATUS_DIR}"
      exec 9>>"${LOCK_FILE}"
    fi
    LOCK_FD_OPEN=1
    if ! flock -n 9; then
      die "another snapshot run holds ${LOCK_FILE}"
    fi
  else
    LOCK_DIR="${LOCK_FILE}.d"
    if ! mkdir "${LOCK_DIR}" 2>/dev/null; then
      die "another snapshot run holds ${LOCK_DIR}"
    fi
  fi
  LOCK_HELD=1
  if is_root; then
    own_path "${LOCK_FILE}"
    chmod 0664 "${LOCK_FILE}" 2>/dev/null || true
    if [[ -n "${LOCK_DIR}" && -d "${LOCK_DIR}" ]]; then
      chown "${PUID}:${PGID}" "${LOCK_DIR}" 2>/dev/null || true
    fi
  fi
}

cooldown_stamp_path() {
  printf '%s.stamp\n' "${LOCK_FILE}"
}

check_cooldown() {
  [[ "${MODE}" == "on-demand" ]] || return 0
  [[ "${COOLDOWN_SEC}" -gt 0 ]] || return 0
  local stamp now last
  stamp="$(cooldown_stamp_path)"
  [[ -f "${stamp}" ]] || return 0
  now="$(date +%s)"
  last="$(tr -d '[:space:]' < "${stamp}" 2>/dev/null || printf '0')"
  [[ "${last}" =~ ^[0-9]+$ ]] || return 0
  if (( now - last < COOLDOWN_SEC )) && [[ -e "${STATUS_DIR}/latest.md" ]]; then
    log "cooldown active (${COOLDOWN_SEC}s); keeping existing ${STATUS_DIR}/latest.md"
    exit 0
  fi
}

write_cooldown_stamp() {
  local stamp
  stamp="$(cooldown_stamp_path)"
  date +%s > "${stamp}"
  if is_root; then
    chown "${PUID}:${PGID}" "${stamp}" 2>/dev/null || true
  fi
  chmod 0644 "${stamp}" 2>/dev/null || true
}

capture_cmd() {
  local fallback="$1"
  shift
  local out=""
  out="$("$@" 2>/dev/null || true)"
  if [[ -n "${out}" ]]; then
    printf '%s\n' "${out}"
  else
    printf '%s\n' "${fallback}"
  fi
}

cap_lines() {
  local max="$1"
  awk -v max="${max}" 'NR <= max { print } NR == max + 1 { print "... truncated ..." }'
}

os_pretty() {
  if have_cmd lsb_release; then
    capture_cmd "Ubuntu" lsb_release -ds
    return 0
  fi
  if [[ -r /etc/os-release ]]; then
    awk -F= '$1=="PRETTY_NAME" {gsub(/^"|"$/,"",$2); print $2; exit}' /etc/os-release 2>/dev/null || printf 'unknown\n'
    return 0
  fi
  printf 'unknown\n'
}

upgradable_packages() {
  if ! have_cmd apt; then
    printf '(apt not available)\n'
    return 0
  fi
  local listing count
  listing="$(apt list --upgradable 2>/dev/null || true)"
  if [[ -z "${listing}" ]]; then
    printf '(no upgradable package listing)\n'
    return 0
  fi
  count="$(printf '%s\n' "${listing}" | awk 'BEGIN{c=0} NR>1 && NF{c++} END{print c+0}')"
  printf 'Upgradable packages: %s\n' "${count}"
  printf '%s\n' "${listing}" | cap_lines 80
}

reboot_required_flag() {
  if [[ -f /var/run/reboot-required ]]; then
    printf 'yes'
    if [[ -r /var/run/reboot-required.pkgs ]]; then
      printf ' (%s)' "$(tr '\n' ' ' < /var/run/reboot-required.pkgs | sed 's/[[:space:]]*$//')"
    fi
    printf '\n'
  else
    printf 'no\n'
  fi
}

failed_units() {
  if ! have_cmd systemctl; then
    printf '(systemctl not available)\n'
    return 0
  fi
  capture_cmd '(no failed units)' systemctl --failed --no-pager --plain
}

journal_errors() {
  if ! have_cmd journalctl; then
    printf '(journalctl not available)\n'
    return 0
  fi
  local out
  out="$(journalctl -p err -n 40 --since "24 hours ago" --no-pager 2>/dev/null || true)"
  if [[ -z "${out}" ]]; then
    if ! is_root; then
      printf '(journal errors require root or systemd-journal membership)\n'
    else
      printf '(no journal errors in the last 24h)\n'
    fi
    return 0
  fi
  printf '%s\n' "${out}" | cap_lines 40
}

key_unit_states() {
  if ! have_cmd systemctl; then
    printf '(systemctl not available)\n'
    return 0
  fi
  local unit state
  for unit in avahi-daemon scumm-mdns-alias wifi-hardening media-config-backup.timer murray-llm-idle-watchdog.timer murray-daily-snapshot.timer; do
    state="$(systemctl is-active "${unit}" 2>/dev/null || true)"
    printf '%s: %s\n' "${unit}" "${state:-unknown}"
  done
}

network_unit_states() {
  if ! have_cmd systemctl; then
    printf '(systemctl not available)\n'
    return 0
  fi
  local unit state
  for unit in avahi-daemon scumm-mdns-alias wifi-hardening; do
    state="$(systemctl is-active "${unit}" 2>/dev/null || true)"
    printf '%s: %s\n' "${unit}" "${state:-unknown}"
  done
}

smart_summary() {
  if ! is_root; then
    printf '(requires root)\n'
    return 0
  fi
  if ! have_cmd smartctl; then
    printf '(smartctl not installed)\n'
    return 0
  fi
  if [[ ! -b /dev/sda ]]; then
    printf '(/dev/sda not present)\n'
    return 0
  fi
  local health attrs
  health="$(smartctl -H /dev/sda 2>/dev/null | awk -F: '/overall-health|SMART Health|SMART overall-health/ {gsub(/^[[:space:]]+/,"",$2); print $2; exit}' || true)"
  attrs="$(smartctl -A /dev/sda 2>/dev/null || true)"
  printf 'Health: %s\n' "${health:-unknown}"
  printf '%s\n' "${attrs}" | awk '
    /Reallocated_Sector_Ct|Current_Pending_Sector|Offline_Uncorrectable|Temperature_Celsius|Power_On_Hours|Airflow_Temperature/ {
      print $2 ": " $10
    }
  '
}

memory_disk_block() {
  if have_cmd free; then
    free -h 2>/dev/null || printf '(free unavailable)\n'
  else
    printf '(free not available)\n'
  fi
  printf '\n'
  if have_cmd swapon; then
    swapon --show 2>/dev/null || printf '(swapon unavailable)\n'
  else
    printf '(swapon not available)\n'
  fi
  printf '\n'
  local path
  for path in / /srv/media /dev/shm; do
    if [[ -e "${path}" ]]; then
      df -h "${path}" 2>/dev/null || printf '(df %s unavailable)\n' "${path}"
    else
      printf '(%s not present)\n' "${path}"
    fi
  done
}

wifi_iface() {
  if have_cmd iw; then
    iw dev 2>/dev/null | awk '$1=="Interface" {print $2; exit}'
  fi
}

network_block() {
  if have_cmd ip; then
    capture_cmd '(ip addr unavailable)' ip -4 -br addr
  else
    printf '(ip not available)\n'
  fi
  printf '\n'
  local iface
  iface="$(wifi_iface || true)"
  if [[ -z "${iface}" && -d /sys/class/net/wlp3s0 ]]; then
    iface="wlp3s0"
  fi
  if [[ -n "${iface}" ]] && have_cmd iw; then
    printf 'Wi-Fi interface: %s\n' "${iface}"
    capture_cmd '(iw link unavailable)' iw dev "${iface}" link
    capture_cmd '(iw power_save unavailable)' iw dev "${iface}" get power_save
  else
    printf '(no Wi-Fi interface detected)\n'
  fi
  printf '\n'
  if have_cmd ufw; then
    if is_root; then
      ufw status 2>/dev/null | cap_lines 20 || printf '(ufw status unavailable)\n'
    else
      printf '(requires root)\n'
    fi
  else
    printf '(ufw not installed)\n'
  fi
  printf '\n'
  network_unit_states
}

docker_block() {
  if ! have_cmd docker; then
    printf '(docker not available)\n'
    return 0
  fi
  if ! docker info >/dev/null 2>&1; then
    printf '(docker daemon not reachable from this user)\n'
    return 0
  fi
  printf 'Docker server: %s\n' "$(docker version --format '{{.Server.Version}}' 2>/dev/null || printf 'unknown')"
  printf '\n'
  docker ps -a --format 'table {{.Names}}\t{{.Image}}\t{{.Status}}\t{{.Ports}}' 2>/dev/null || printf '(docker ps unavailable)\n'
  printf '\n'
  docker stats --no-stream --format 'table {{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}\t{{.MemPerc}}' 2>/dev/null || printf '(docker stats unavailable)\n'
  printf '\n'
  local profile="idle"
  if [[ -r /run/murray-llm/active-profile ]]; then
    profile="$(tr -d '[:space:]' < /run/murray-llm/active-profile 2>/dev/null || printf 'idle')"
  fi
  printf 'AI profile: %s\n' "${profile:-idle}"
}

backup_block() {
  local state="/var/lib/murray-bootstrap/last-backup.status"
  if [[ -r "${state}" ]]; then
    printf 'LAST_BACKUP_UTC=%s\n' "$(read_env_var "${state}" "LAST_BACKUP_UTC" "n/a")"
    printf 'SIZE=%s\n' "$(read_env_var "${state}" "SIZE" "n/a")"
    printf 'REMOTE_STATUS=%s\n' "$(read_env_var "${state}" "REMOTE_STATUS" "n/a")"
  else
    printf '(last-backup.status not present)\n'
  fi
}

murray_info_summary() {
  local bin=""
  if [[ -x /usr/local/bin/murray-info ]]; then
    bin="/usr/local/bin/murray-info"
  elif [[ -x "${STACK_DIR}/murray-info.sh" ]]; then
    bin="${STACK_DIR}/murray-info.sh"
  elif [[ -f "${SCRIPT_DIR}/murray-info.sh" ]]; then
    bin="${SCRIPT_DIR}/murray-info.sh"
  fi
  if [[ -z "${bin}" ]]; then
    printf '(murray-info not installed)\n'
    return 0
  fi
  NO_COLOR=1 "${bin}" --no-secrets 2>/dev/null || printf '(murray-info --no-secrets unavailable)\n'
}

collect_dossier() {
  local today="$1"
  local captured host
  captured="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  host="$(hostname -s 2>/dev/null || hostname 2>/dev/null || printf 'unknown')"

  cat <<EOF
# fandango3 Daily Telemetry Snapshot — ${today}

- **Captured (UTC):** ${captured}
- **Hostname:** ${host}
- **Mode:** ${MODE}

## Ubuntu OS, Kernel & Pending Updates
- OS: $(os_pretty)
- Kernel: $(uname -r 2>/dev/null || printf 'unknown')
- Uptime: $(uptime -p 2>/dev/null || uptime 2>/dev/null | sed 's/^[[:space:]]*//' || printf 'unknown')
- Reboot required: $(reboot_required_flag)

$(upgradable_packages)

## Systemd Units & Recent Journal Errors (24h, Sanitized)
Failed units:
$(failed_units)

Key unit states:
$(key_unit_states)

Journal errors (last 40, 24h):
$(journal_errors)

## Hardware, RAM, Swap & Disk Health (SMART)
$(memory_disk_block)

SMART /dev/sda:
$(smart_summary)

## Network, Wi-Fi, Firewall & mDNS
$(network_block)

## Docker Containers & Live Resource Usage
$(docker_block)

## Backups & Stack Summary (\`murray-info --no-secrets\`)
$(backup_block)

$(murray_info_summary)
EOF
}

list_snapshot_files() {
  local path
  shopt -s nullglob
  for path in "${STATUS_DIR}"/20*.md; do
    [[ -L "${path}" ]] && continue
    [[ -f "${path}" ]] || continue
    printf '%s\n' "$(basename "${path}")"
  done
  shopt -u nullglob
}

newest_snapshot_name() {
  list_snapshot_files | LC_ALL=C sort | awk 'END { print }'
}

apply_retention() {
  ensure_status_dir
  local names newest
  names="$(list_snapshot_files | LC_ALL=C sort || true)"
  if [[ -z "${names}" ]]; then
    return 0
  fi
  local count
  count="$(printf '%s\n' "${names}" | awk 'NF{c++} END{print c+0}')"
  if (( count > RETENTION_KEEP )); then
    local drop=$((count - RETENTION_KEEP))
    printf '%s\n' "${names}" | awk -v drop="${drop}" 'NR <= drop { print }' | while IFS= read -r old; do
      [[ -n "${old}" ]] || continue
      rm -f "${STATUS_DIR}/${old}"
    done
  fi
  newest="$(newest_snapshot_name)"
  if [[ -n "${newest}" ]]; then
    ln -sfn "${newest}" "${STATUS_DIR}/latest.md"
    if is_root; then
      chown -h "${PUID}:${PGID}" "${STATUS_DIR}/latest.md" 2>/dev/null || true
    fi
  fi
  fix_runtime_ownership
}

refresh_local_index() {
  [[ "${SKIP_KB_SYNC}" == "1" ]] && return 0
  local sync_bin="${KB_SYNC_BIN}"
  if [[ ! -x "${sync_bin}" ]]; then
    if have_cmd murray-kb-sync; then
      sync_bin="$(command -v murray-kb-sync)"
    else
      log "murray-kb-sync not installed; skipped local-state rebuild"
      return 0
    fi
  fi

  if is_root && [[ -n "${TARGET_USER}" && "${TARGET_USER}" != "root" ]]; then
    if have_cmd runuser; then
      runuser -u "${TARGET_USER}" -- env AI_ROOT="${AI_ROOT}" STACK_DIR="${STACK_DIR}" "${sync_bin}" --local-only
    else
      local quoted_root quoted_stack quoted_bin
      quoted_root="$(printf '%q' "${AI_ROOT}")"
      quoted_stack="$(printf '%q' "${STACK_DIR}")"
      quoted_bin="$(printf '%q' "${sync_bin}")"
      su -s /bin/sh "${TARGET_USER}" -c "AI_ROOT=${quoted_root} STACK_DIR=${quoted_stack} ${quoted_bin} --local-only"
    fi
  else
    env AI_ROOT="${AI_ROOT}" STACK_DIR="${STACK_DIR}" "${sync_bin}" --local-only
  fi
  fix_runtime_ownership
}

atomic_write_snapshot() {
  local today="$1"
  local staging="${STATUS_DIR}/.${today}.md.tmp.$$"
  local final="${STATUS_DIR}/${today}.md"

  collect_dossier "${today}" | redact_stream > "${staging}"

  if [[ ! -s "${staging}" ]]; then
    rm -f "${staging}"
    die "staging snapshot is empty; latest.md left unchanged"
  fi
  if ! assert_redacted_stream < "${staging}"; then
    rm -f "${staging}"
    die "post-redaction assertion failed; latest.md left unchanged"
  fi

  chmod 0644 "${staging}"
  if is_root; then
    chown "${PUID}:${PGID}" "${staging}"
  fi
  mv -f "${staging}" "${final}"
  own_path "${final}"
  ln -sfn "${today}.md" "${STATUS_DIR}/latest.md"
  if is_root; then
    chown -h "${PUID}:${PGID}" "${STATUS_DIR}/latest.md" 2>/dev/null || true
  fi
}

run_collect() {
  have_cmd python3 || die "python3 is required for secret redaction"
  resolve_identity
  ensure_status_dir
  resolve_lock_file
  trap 'release_lock' EXIT
  acquire_lock
  check_cooldown

  local today
  today="$(date +%Y-%m-%d)"
  atomic_write_snapshot "${today}"
  apply_retention
  refresh_local_index
  write_cooldown_stamp
  fix_runtime_ownership
  log "wrote ${STATUS_DIR}/${today}.md and relative latest.md"
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --mode)
        shift
        [[ $# -gt 0 ]] || die "--mode requires daily-timer or on-demand"
        case "$1" in
          daily-timer) MODE="daily-timer" ;;
          on-demand) MODE="on-demand" ;;
          *) die "invalid --mode: $1" ;;
        esac
        ;;
      --now|--fresh)
        ACTION="collect"
        MODE="on-demand"
        ;;
      --redact-stdin)
        ACTION="redact"
        ;;
      --assert-redacted-stdin)
        ACTION="assert"
        ;;
      --retention-only)
        ACTION="retention"
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        die "unknown option: $1"
        ;;
    esac
    shift
  done
}

main() {
  parse_args "$@"
  case "${ACTION}" in
    redact)
      have_cmd python3 || die "python3 is required for secret redaction"
      resolve_identity
      redact_stream
      ;;
    assert)
      have_cmd python3 || die "python3 is required for secret redaction"
      resolve_identity
      assert_redacted_stream
      ;;
    retention)
      resolve_identity
      resolve_lock_file
      trap 'release_lock' EXIT
      acquire_lock
      apply_retention
      ;;
    collect)
      run_collect
      ;;
    *)
      die "unknown action ${ACTION}"
      ;;
  esac
}

main "$@"
