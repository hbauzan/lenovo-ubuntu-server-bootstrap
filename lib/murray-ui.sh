#!/usr/bin/env bash
# ==============================================================================
# lib/murray-ui.sh — Biblioteca compartida de UI, logging y utilidades (Costo Cero)
# "La personalidad vive en texto plano y coreutils; jamás en dependencias."
# ==============================================================================
# shellcheck shell=bash

if [[ -n "${_MURRAY_UI_LOADED:-}" ]]; then
  return 0
fi
readonly _MURRAY_UI_LOADED=1

MURRAY_LOG_FILE="${MURRAY_LOG_FILE:-/var/log/murray-bootstrap.log}"
DRY_RUN="${DRY_RUN:-0}"

# Colores ANSI solo si stderr es TTY y NO_COLOR no está definido
if [[ -t 2 && -z "${NO_COLOR:-}" ]]; then
  readonly C_RESET=$'\033[0m'
  readonly C_BOLD=$'\033[1m'
  readonly C_DIM=$'\033[2m'
  readonly C_RED=$'\033[31m'
  readonly C_GREEN=$'\033[32m'
  readonly C_YELLOW=$'\033[33m'
  readonly C_BLUE=$'\033[34m'
  readonly C_MAGENTA=$'\033[35m'
  readonly C_CYAN=$'\033[36m'
else
  readonly C_RESET=""
  readonly C_BOLD=""
  readonly C_DIM=""
  readonly C_RED=""
  readonly C_GREEN=""
  readonly C_YELLOW=""
  readonly C_BLUE=""
  readonly C_MAGENTA=""
  readonly C_CYAN=""
fi

_murray_write_log_file() {
  local line="$1"
  if [[ -n "${MURRAY_LOG_FILE}" && "${DRY_RUN}" != "1" ]]; then
    local log_dir
    log_dir="$(dirname "${MURRAY_LOG_FILE}")"
    if [[ -w "${log_dir}" || ( -e "${MURRAY_LOG_FILE}" && -w "${MURRAY_LOG_FILE}" ) ]]; then
      printf '%s\n' "${line}" >> "${MURRAY_LOG_FILE}" 2>/dev/null || true
    fi
  fi
}

_murray_emit() {
  local IFS=' '
  local level="$1"
  local color="$2"
  shift 2
  local ts
  ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  local plain="[${ts}] [MURRAY:${level}] $*"
  printf '%s[%s]%s %s[MURRAY:%s]%s %s\n' \
    "${C_DIM}" "${ts}" "${C_RESET}" \
    "${color}${C_BOLD}" "${level}" "${C_RESET}" \
    "$*" >&2
  _murray_write_log_file "${plain}"
}

join_spaces() {
  local IFS=' '
  printf '%s' "$*"
}

log_info() {
  _murray_emit "INFO" "${C_CYAN}" "$@"
}

log_ok() {
  _murray_emit "OK" "${C_GREEN}" "$@"
}

log_warn() {
  _murray_emit "WARN" "${C_YELLOW}" "$@"
}

log_error() {
  _murray_emit "ERROR" "${C_RED}" "$@"
}

log_dry() {
  _murray_emit "DRY-RUN" "${C_MAGENTA}" "$@"
}

die() {
  log_error "$* — ¡Madre de Dios, es el Pollo Diablo! Abortando antes de incendiar la Rambla."
  exit 1
}

log_section() {
  local title="$1"
  local subtitle="${2:-}"
  printf '\n%s==============================================================================%s\n' \
    "${C_MAGENTA}${C_BOLD}" "${C_RESET}" >&2
  printf '%s  %s%s\n' "${C_BOLD}${C_CYAN}" "${title}" "${C_RESET}" >&2
  if [[ -n "${subtitle}" ]]; then
    printf '%s  %s%s\n' "${C_DIM}" "${subtitle}" "${C_RESET}" >&2
  fi
  printf '%s==============================================================================%s\n' \
    "${C_MAGENTA}${C_BOLD}" "${C_RESET}" >&2
  _murray_write_log_file "=== ${title} ${subtitle:+| ${subtitle}} ==="
}

log_step() {
  local idx="$1"
  local total="$2"
  local name="$3"
  local desc="$4"
  log_section "[Paso ${idx}/${total}] ${name}" "${desc}"
}

print_murray_banner() {
  cat <<EOF >&2
${C_MAGENTA}${C_BOLD}
       .ed"""" """\$\$\$\$be.
     -"           ^""**\$\$\$e.      ============================================
   ."                   '\$\$\$c       MURRAY — PLAGA INMORTAL (BOOTSTRAP v2)
  /                      "4\$\$b    --------------------------------------------
 d  3      \$\$\$\$          \$\$\$\$\$      "Idempotente, sin bloat y resistente a
 \$  *     \$\$\$\$\$\$   \$\$\$\$  \$\$\$\$\$       cualquier temporal de Santa Rosa."
.\$  ^c   \$\$\$\$\$\$\$  \$\$\$\$\$  \$\$\$\$\$    --------------------------------------------
d\$L  4.   "\$\$\$\$"   "\$\$"  \$\$\$\$\$      Homelab Lenovo 320-15IKB <-> Cloud VPS
\$\$\$\$b ^ceeeee.  ..  .e\$\$\$\$\$\$\$       ¡MWAHAHAHAHA! ¡Tiembla ante Murray!
\$\$\$\$P d\$\$\$\$F \$  \$\$  \$ \$\$\$\$\$\$\$     ============================================
${C_RESET}
EOF
}

is_dry_run() {
  [[ "${DRY_RUN:-0}" == "1" ]]
}

require_root() {
  if [[ "${EUID}" -ne 0 ]]; then
    die "Este conjuro exige permisos de root (usá sudo bash o curl ... | sudo bash)."
  fi
}

is_pkg_installed() {
  local pkg="$1"
  dpkg-query -W -f='${Status}' "${pkg}" 2>/dev/null | grep -Fxq "install ok installed"
}

unit_exists() {
  local unit="$1"
  systemctl list-unit-files --no-legend -- "${unit}" 2>/dev/null | awk '{print $1}' | grep -Fxq "${unit}"
}

detect_target_user() {
  if [[ -n "${TARGET_USER:-}" && "${TARGET_USER}" != "root" ]] && id "${TARGET_USER}" >/dev/null 2>&1; then
    printf '%s\n' "${TARGET_USER}"
    return 0
  fi
  if [[ -n "${SUDO_USER:-}" && "${SUDO_USER}" != "root" ]] && id "${SUDO_USER}" >/dev/null 2>&1; then
    printf '%s\n' "${SUDO_USER}"
    return 0
  fi
  # Fallback: primer usuario real con UID >= 1000 en /etc/passwd
  local fallback
  fallback="$(awk -F: '$3 >= 1000 && $3 < 65000 && $7 !~ /(nologin|false)$/ {print $1; exit}' /etc/passwd 2>/dev/null || true)"
  if [[ -n "${fallback}" ]]; then
    printf '%s\n' "${fallback}"
    return 0
  fi
  printf '\n'
}

ensure_apt_healthy() {
  if is_dry_run; then
    log_dry "Verificaría y repararía estados pendientes de dpkg/apt."
    return 0
  fi
  if command -v fuser >/dev/null 2>&1 && [[ -f /var/lib/dpkg/lock-frontend ]] && fuser /var/lib/dpkg/lock-frontend >/dev/null 2>&1; then
    log_warn "Otro proceso de apt/dpkg tiene el lock activo; esperando hasta 60s..."
    local waited=0
    while fuser /var/lib/dpkg/lock-frontend >/dev/null 2>&1 && [[ "${waited}" -lt 60 ]]; do
      sleep 3
      waited=$(( waited + 3 ))
    done
  fi
  if dpkg --audit 2>/dev/null | grep -q .; then
    log_warn "Se detectaron paquetes dpkg a medio configurar (¿corte anterior?). Reparando con dpkg --configure -a..."
    DEBIAN_FRONTEND=noninteractive dpkg --configure -a
    DEBIAN_FRONTEND=noninteractive apt-get install -f -y --no-install-recommends
    log_ok "Estado de dpkg/apt reparado."
  fi
}

# Lee una clave simple KEY=VALUE desde un archivo .env sin ejecutar shell arbitrario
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
        val = rhs
      }
    }
    END { print val }
  ' "${env_file}")"
  if [[ -n "${val}" ]]; then
    printf '%s\n' "${val}"
  else
    printf '%s\n' "${default_val}"
  fi
}

# Renderiza samba.env para ghcr.io/servercontainers/samba a partir de .env
# (Docker Compose no interpola nombres de variable a la izquierda del '=')
render_samba_env() {
  local env_file="$1"
  local out_file="$2"
  local owner_uid="${3:-1000}"
  local owner_gid="${4:-1000}"

  local media_user media_pass puid pgid
  media_user="$(read_env_var "${env_file}" "MEDIA_USER" "murray")"
  media_pass="$(read_env_var "${env_file}" "MEDIA_PASS" "")"
  puid="$(read_env_var "${env_file}" "PUID" "${owner_uid}")"
  pgid="$(read_env_var "${env_file}" "PGID" "${owner_gid}")"

  # Sanitizar usuario a identificador POSIX válido para nombre de variable
  if [[ ! "${media_user}" =~ ^[a-z_][a-z0-9_-]*$ ]]; then
    log_warn "MEDIA_USER '${media_user}' inválido para Samba; usando 'murray'."
    media_user="murray"
  fi

  if [[ -z "${media_pass}" ]]; then
    log_warn "MEDIA_PASS vacío en ${env_file}; omitiendo render de ${out_file}."
    return 0
  fi

  if is_dry_run; then
    log_dry "Generaría ${out_file} para usuario Samba '${media_user}' (UID=${puid}, GID=${pgid})."
    return 0
  fi

  local out_dir tmp_file
  out_dir="$(dirname "${out_file}")"
  install -d -m 0750 -o "${owner_uid}" -g "${owner_gid}" "${out_dir}"

  tmp_file="$(mktemp)"
  {
    printf '# Generado automaticamente desde .env por Murray — NO COMMITEAR\n'
    printf 'ACCOUNT_%s=%s\n' "${media_user}" "${media_pass}"
    printf 'UID_%s=%s\n' "${media_user}" "${puid}"
    printf 'GID_%s=%s\n' "${media_user}" "${pgid}"
  } > "${tmp_file}"

  if [[ -f "${out_file}" ]] && cmp -s "${tmp_file}" "${out_file}"; then
    rm -f "${tmp_file}"
  else
    install -m 0640 -o "${owner_uid}" -g "${owner_gid}" "${tmp_file}" "${out_file}"
    rm -f "${tmp_file}"
    log_ok "Credenciales Samba sincronizadas en ${out_file} (usuario: ${media_user})."
  fi
}

# Detecta la primera interfaz Wi-Fi presente en el host
detect_wifi_iface() {
  local iface
  if command -v iw >/dev/null 2>&1; then
    iface="$(iw dev 2>/dev/null | awk '$1 == "Interface" {print $2; exit}' || true)"
    if [[ -n "${iface}" ]]; then
      printf '%s\n' "${iface}"
      return 0
    fi
  fi
  shopt -s nullglob
  for iface in /sys/class/net/wl*; do
    basename "${iface}"
    shopt -u nullglob
    return 0
  done
  shopt -u nullglob
  printf '\n'
}

# Detecta IP LAN principal (sin hardcodear subred)
detect_lan_ip() {
  local ip
  ip="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") {print $(i+1); exit}}' || true)"
  if [[ -z "${ip}" ]]; then
    ip="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"
  fi
  printf '%s\n' "${ip:-127.0.0.1}"
}
