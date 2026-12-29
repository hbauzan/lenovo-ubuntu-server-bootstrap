#!/usr/bin/env bash
# ==============================================================================
# murrayplagaimortal.sh — Orquestador Re-entrante & Auto-Reparable (Zero-to-One)
#
# Lenovo Ideapad 320-15IKB <-> Cloud VPS (Ubuntu Server LTS minimized)
# "Caiga un temporal de Santa Rosa o se corte el SSH a mitad de apt: volvés a
#  correr murrayplagaimortal.sh, te dice dónde estamos y deja el barco a flote."
#
# Uso remoto (todo en uno, idempotente y auto-reparable):
#   curl -fsSL https://raw.githubusercontent.com/hbauzan/lenovo-ubuntu-server-bootstrap/main/murrayplagaimortal.sh | sudo bash
#
# Uso con flags vía pipe:
#   curl -fsSL .../murrayplagaimortal.sh | sudo bash -s -- --dry-run
#   curl -fsSL .../murrayplagaimortal.sh | sudo bash -s -- --fresh-configs
#   curl -fsSL .../murrayplagaimortal.sh | sudo bash -s -- --audit-only
# ==============================================================================
set -euo pipefail
IFS=$'\n\t'

REPO_OWNER="${REPO_OWNER:-hbauzan}"
REPO_NAME="${REPO_NAME:-lenovo-ubuntu-server-bootstrap}"
REPO_BRANCH="${REPO_BRANCH:-main}"
REPO_URL="${REPO_URL:-https://github.com/${REPO_OWNER}/${REPO_NAME}.git}"

export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a
export MURRAY_LOG_FILE="${MURRAY_LOG_FILE:-/var/log/murray-bootstrap.log}"

readonly LOCK_FILE="/var/lock/murray-bootstrap.lock"
readonly STATE_DIR="/var/lib/murray-bootstrap"
readonly STACK_DIR="/opt/stacks/media"
readonly LEGACY_STACK_DIR="/opt/stacks/media-base"
readonly GENERATED_ENV_MARKER="/run/murray-generated-env"

# Paquetes base mínimos (--no-install-recommends; sin Postfix/MTA ni NetworkManager)
readonly BASE_PACKAGES=(
  git
  curl
  ca-certificates
  gnupg
  jq
  sqlite3
  iw
  avahi-daemon
  avahi-utils
  rclone
  ntfs-3g
  exfatprogs
  openssl
  smartmontools
  ufw
  htop
  iotop
  sysstat
  ncdu
  lvm2
  # Red, diagnóstico L1-L7 y reparación SSH sin NetworkManager ni X11
  net-tools
  iproute2
  bind9-dnsutils
  traceroute
  mtr-tiny
  iputils-arping
  netcat-openbsd
  socat
  tcpdump
  ethtool
  lsof
  iftop
  nethogs
  iperf3
  nmap
  whois
  pciutils
  usbutils
  tmux
)

readonly MODULES=(
  "00-storage-lvm.sh:Auto-expansión de volumen LVM raíz (+100%FREE)"
  "01-remove-snaps.sh:Exterminio total y bloqueo APT de Snap / snapd"
  "02-disable-bloat.sh:Desactivación/mask de cloud-init, multipathd y apport"
  "03-tune-memory-io.sh:Tuning RAM/HDD sysctl, /dev/shm dinámico y S.M.A.R.T."
  "04-setup-docker.sh:Docker CE oficial, hardlinks, stack multimedia y MOTD"
  "05-hardware-cockpit.sh:Wi-Fi Ideapad, tapa headless, Avahi, Cockpit modular y UFW"
  "06-config-backups.sh:Timer diario SQLite online + sync Google Drive (rclone)"
  "07-local-ai.sh:Host AI local (dirs, murray-llm-ctl, watchdog idle, boot-restore; 0 MB idle)"
)

DRY_RUN="${DRY_RUN:-0}"
MURRAY_REINSTALL_MODE="${MURRAY_REINSTALL_MODE:-}"
MURRAY_WIPE_CONFIRMED="${MURRAY_WIPE_CONFIRMED:-}"
FORCE_UPDATE_CREDENTIALS="${FORCE_UPDATE_CREDENTIALS:-0}"
NON_INTERACTIVE="${NON_INTERACTIVE:-0}"
SKIP_STACK="${SKIP_STACK:-0}"
SKIP_WIRE="${SKIP_WIRE:-0}"
AUDIT_ONLY=0
INFO_ONLY=0
PACKAGES_ONLY=0
declare -a INFO_ARGS=()
PREFLIGHT_ALL_DONE=0
ONLY_MODULE=""
FROM_MODULE=""
TMP_WORKDIR=""

# Logging mínimo antes de clonar/cargar lib/murray-ui.sh
_boot_log() {
  printf '[%s] [MURRAY:%s] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" "$2" >&2
}

cleanup() {
  if [[ -n "${TMP_WORKDIR}" && -d "${TMP_WORKDIR}" ]]; then
    rm -rf "${TMP_WORKDIR}"
  fi
}
trap cleanup EXIT

usage() {
  cat <<'EOF'
Uso: murrayplagaimortal.sh [opciones]

Modos de reinstalación:
  --preserve                 Reinstalar/reparar conservando pelis, configs y .env (default seguro)
  --fresh-configs            Wipear contenedores, configs y .env; CONSERVA pelis/series en /srv/media
  --wipe-all                 Wipear TODO (configs + /srv/media); exige --confirm-bigwhoop
  --confirm-bigwhoop         Confirmación obligatoria para --wipe-all

Control de ejecución:
  --info, --status           Reconstruye y muestra la ficha completa de accesos, puertos y credenciales (read-only)
  --no-secrets               Usado con --info: oculta contraseñas y API keys (seguro para compartir)
  --show-api-keys            Usado con --info: muestra las API keys *arr completas
  --set-credentials          Abre el wizard para cambiar el usuario/contraseña único de apps y SMB
  --dry-run                  Simula cambios sin mutar el sistema
  --only <NN>                Ejecuta únicamente el módulo que empieza con NN (ej: --only 05)
  --from <NN>                Reanuda desde el módulo NN en adelante (ej: --from 04)
  --skip-stack               No ejecuta 'docker compose up -d' ni cableado API
  --skip-wire                Levanta contenedores pero omite scripts/wire-arr-stack.sh
  --packages-only            Solo instala/sincroniza BASE_PACKAGES faltantes y sale (sin tocar Docker/configs)
  --audit-only               Solo corre la auditoría read-only y sale
  --non-interactive          No pregunta en /dev/tty (usa modo preserve por defecto)
  -h, --help                 Muestra esta ayuda
EOF
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --preserve)
        MURRAY_REINSTALL_MODE="preserve"
        ;;
      --fresh-configs)
        MURRAY_REINSTALL_MODE="fresh-configs"
        ;;
      --wipe-all)
        MURRAY_REINSTALL_MODE="wipe-all"
        ;;
      --confirm-bigwhoop)
        MURRAY_WIPE_CONFIRMED="BIGWHOOP"
        ;;
      --dry-run)
        DRY_RUN=1
        ;;
      --only)
        [[ $# -ge 2 ]] || { _boot_log "ERROR" "Falta argumento para --only"; exit 1; }
        ONLY_MODULE="$2"
        shift
        ;;
      --from)
        [[ $# -ge 2 ]] || { _boot_log "ERROR" "Falta argumento para --from"; exit 1; }
        FROM_MODULE="$2"
        shift
        ;;
      --skip-stack)
        SKIP_STACK=1
        ;;
      --skip-wire)
        SKIP_WIRE=1
        ;;
      --audit-only)
        AUDIT_ONLY=1
        ;;
      --packages-only)
        PACKAGES_ONLY=1
        ;;
      --info|--status)
        INFO_ONLY=1
        ;;
      --no-secrets|--hide-secrets)
        INFO_ARGS+=("--no-secrets")
        ;;
      --show-api-keys)
        INFO_ARGS+=("--show-api-keys")
        ;;
      --set-credentials)
        FORCE_UPDATE_CREDENTIALS=1
        ;;
      --non-interactive)
        NON_INTERACTIVE=1
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        _boot_log "ERROR" "Opción desconocida: '$1' (usá --help)."
        exit 1
        ;;
    esac
    shift
  done

  if [[ "${PACKAGES_ONLY}" -eq 1 ]]; then
    if [[ "${INFO_ONLY}" -eq 1 || "${AUDIT_ONLY}" -eq 1 || -n "${ONLY_MODULE}" || -n "${FROM_MODULE}" ]]; then
      _boot_log "ERROR" "--packages-only no puede combinarse con --info, --audit-only, --only ni --from."
      exit 1
    fi
    if [[ "${MURRAY_REINSTALL_MODE}" == "fresh-configs" || "${MURRAY_REINSTALL_MODE}" == "wipe-all" ]]; then
      _boot_log "ERROR" "--packages-only no puede combinarse con --fresh-configs ni --wipe-all."
      exit 1
    fi
  fi
}

pre_require_root_and_ubuntu() {
  if [[ "${EUID}" -ne 0 ]]; then
    _boot_log "ERROR" "Este script debe ejecutarse como root (ej: curl ... | sudo bash)."
    exit 1
  fi
  if [[ ! -r /etc/os-release ]]; then
    _boot_log "ERROR" "No se pudo leer /etc/os-release."
    exit 1
  fi
  # shellcheck source=/dev/null
  source /etc/os-release
  if [[ "${ID:-}" != "ubuntu" ]]; then
    _boot_log "ERROR" "Sistema detectado: '${ID:-desconocido}'. Este bootstrap apunta a Ubuntu Server LTS."
    exit 1
  fi
}

acquire_lock() {
  if [[ "${DRY_RUN}" == "1" || "${INFO_ONLY}" == "1" || "${AUDIT_ONLY}" == "1" ]]; then
    return 0
  fi
  install -d -m 0755 /var/lock "${STATE_DIR}"
  exec 9>"${LOCK_FILE}"
  if ! flock -n 9; then
    _boot_log "ERROR" "Ya hay otra instancia de murrayplagaimortal.sh corriendo (${LOCK_FILE})."
    exit 1
  fi
}

bootstrap_git_and_repo() {
  local script_path="${BASH_SOURCE[0]:-}"
  if [[ -n "${script_path}" && -f "${script_path}" ]]; then
    local candidate_dir
    candidate_dir="$(cd "$(dirname "${script_path}")" && pwd)"
    if [[ -d "${candidate_dir}/modules" && -f "${candidate_dir}/lib/murray-ui.sh" ]]; then
      BOOTSTRAP_ROOT="${candidate_dir}"
      return 0
    fi
  fi

  # Ejecución vía pipe (curl | sudo bash): asegurar dpkg sano (solo si vamos a mutar) y git+ca-certificates para clonar
  if [[ "${DRY_RUN}" != "1" && "${INFO_ONLY}" != "1" && "${AUDIT_ONLY}" != "1" ]]; then
    if dpkg --audit 2>/dev/null | grep -q .; then
      _boot_log "WARN" "Reparando estado dpkg pendiente tras corte previo..."
      dpkg --configure -a
      apt-get install -f -y --no-install-recommends
    fi
    if ! command -v git >/dev/null 2>&1 || ! command -v curl >/dev/null 2>&1; then
      _boot_log "INFO" "Instalando git/curl mínimos para clonar el repositorio..."
      apt-get update -qq
      apt-get install -y --no-install-recommends git curl ca-certificates
    fi
  elif ! command -v git >/dev/null 2>&1; then
    _boot_log "ERROR" "Se requiere 'git' instalado para ejecutar --info/--audit-only/--dry-run vía pipe."
    exit 1
  fi

  TMP_WORKDIR="$(mktemp -d /tmp/murray-plaga.XXXXXX)"
  _boot_log "INFO" "Ejecución remota detectada; clonando ${REPO_URL} (${REPO_BRANCH})..."
  git clone --quiet --depth 1 --branch "${REPO_BRANCH}" "${REPO_URL}" "${TMP_WORKDIR}/repo"
  BOOTSTRAP_ROOT="${TMP_WORKDIR}/repo"
}

missing_base_packages() {
  local pkg
  for pkg in "${BASE_PACKAGES[@]}"; do
    if ! is_pkg_installed "${pkg}"; then
      printf '%s\n' "${pkg}"
    fi
  done
}

install_base_packages() {
  local -a missing=()
  local pkg
  while IFS= read -r pkg; do
    [[ -n "${pkg}" ]] && missing+=("${pkg}")
  done < <(missing_base_packages)

  if [[ "${#missing[@]}" -eq 0 ]]; then
    log_ok "Todos los paquetes base mínimos ya están instalados (${#BASE_PACKAGES[@]}/${#BASE_PACKAGES[@]})."
    return 0
  fi

  if is_dry_run; then
    log_dry "Instalaría paquetes base faltantes (--no-install-recommends): $(join_spaces "${missing[@]}")"
    return 0
  fi

  ensure_apt_healthy
  log_info "Instalando paquetes base faltantes (--no-install-recommends): $(join_spaces "${missing[@]}")"
  apt-get update -qq
  apt-get install -y --no-install-recommends \
    -o Dpkg::Options::="--force-confdef" \
    -o Dpkg::Options::="--force-confold" \
    "${missing[@]}"
  log_ok "Paquetes base listos."
}

# Diagnóstico rápido "Dónde estamos" antes de tocar el sistema
probe_status() {
  local tag="$1"
  case "${tag}" in
    base)
      local -a missing_pkgs=()
      local pkg
      while IFS= read -r pkg; do
        [[ -n "${pkg}" ]] && missing_pkgs+=("${pkg}")
      done < <(missing_base_packages)
      if [[ "${#missing_pkgs[@]}" -eq 0 ]]; then
        printf 'HECHO|%s/%s paquetes base instalados' "${#BASE_PACKAGES[@]}" "${#BASE_PACKAGES[@]}"
      else
        local preview
        preview="$(join_spaces "${missing_pkgs[@]:0:5}")"
        if [[ "${#missing_pkgs[@]}" -gt 5 ]]; then
          preview+=" (+$(( ${#missing_pkgs[@]} - 5 )) más)"
        fi
        printf 'PENDIENTE|faltan %s/%s (%s)' "${#missing_pkgs[@]}" "${#BASE_PACKAGES[@]}" "${preview}"
      fi
      ;;
    00)
      if command -v vgs >/dev/null 2>&1; then
        local free_ext
        free_ext="$(vgs --noheadings -o vg_free_count 2>/dev/null | awk '{s+=$1} END{print s+0}')"
        [[ "${free_ext}" -eq 0 ]] && printf 'HECHO|VG 100%% asignado' || printf 'PENDIENTE|%s extents libres por expandir' "${free_ext}"
      else
        printf 'HECHO|Sin LVM (partición directa)'
      fi
      ;;
    01)
      if ! is_pkg_installed "snapd" && [[ -f /etc/apt/preferences.d/nosnap.pref ]]; then
        printf 'HECHO|snapd purgado + pin -10'
      else
        printf 'PENDIENTE|snapd presente o falta nosnap.pref'
      fi
      ;;
    02)
      local failed
      failed="$(systemctl --failed --no-legend 2>/dev/null | grep -c . || true)"
      if [[ -f /etc/cloud/cloud-init.disabled && "${failed}" -eq 0 ]]; then
        printf 'HECHO|cloud-init bloqueado, 0 units failed'
      else
        printf 'REPARAR|cloud-init activo o %s unit(s) failed' "${failed}"
      fi
      ;;
    03)
      if [[ -f /etc/sysctl.d/99-homeserver.conf ]] && grep -Eq '^[^#].*[[:space:]]/dev/shm[[:space:]]' /etc/fstab 2>/dev/null; then
        printf 'HECHO|sysctl + /dev/shm (%s)' "$(df -h /dev/shm | awk 'NR==2 {print $2}')"
      else
        printf 'PENDIENTE|falta sysctl o /dev/shm en fstab'
      fi
      ;;
    04)
      if [[ -d "${LEGACY_STACK_DIR}" && ! -f "${STACK_DIR}/docker-compose.yml" ]]; then
        printf 'LEGACY|detectado media-base viejo -> migrar a media'
      elif command -v docker >/dev/null 2>&1 && [[ -f "${STACK_DIR}/docker-compose.yml" && -f "${STACK_DIR}/.env" ]]; then
        printf 'HECHO|Docker + stacks/media desplegado'
      else
        printf 'PENDIENTE|falta Docker o plantilla stacks/media'
      fi
      ;;
    05)
      if [[ -f /etc/modprobe.d/blacklist-ideapad.conf ]] && systemctl is-active --quiet cockpit.socket 2>/dev/null && ufw status 2>/dev/null | grep -q 'Status: active'; then
        printf 'HECHO|Wi-Fi + Cockpit :9090 + UFW activos'
      else
        printf 'PENDIENTE|falta hardware hardening, Cockpit o UFW'
      fi
      ;;
    06)
      if systemctl is-active --quiet media-config-backup.timer 2>/dev/null; then
        printf 'HECHO|timer diario BigWhoop activo'
      else
        printf 'PENDIENTE|falta script/timer de backups'
      fi
      ;;
    07)
      if command -v docker >/dev/null 2>&1; then
        local running
        running="$(docker ps --format '{{.Names}}' 2>/dev/null | grep -Ec '^(portainer|jellyfin|qbittorrent|byparr|prowlarr|sonarr|radarr|lidarr|bazarr|samba)$' || true)"
        if [[ "${running}" -ge 10 ]]; then
          printf 'HECHO|%s/10 contenedores corriendo' "${running}"
        elif [[ "${running}" -gt 0 ]]; then
          printf 'REPARAR|solo %s/10 contenedores arriba' "${running}"
        else
          printf 'PENDIENTE|stack detenido (0/10)'
        fi
      else
        printf 'PENDIENTE|Docker aún no instalado'
      fi
      ;;
    ai)
      if [[ -x /usr/local/bin/murray-llm-ctl ]] && systemctl is-enabled --quiet murray-llm-idle-watchdog.timer 2>/dev/null && [[ -d /srv/ai-kb/models ]]; then
        printf 'HECHO|ctl + watchdog idle; murray-llm permanece 0 MB hasta ensure-up'
      else
        printf 'PENDIENTE|falta modulo 07-local-ai (dirs/ctl/timer)'
      fi
      ;;
  esac
}

print_preflight_dashboard() {
  log_section "TABLERO PRE-FLIGHT — DÓNDE ESTAMOS AHORA" \
    "Host: $(hostname -f 2>/dev/null || hostname) | RAM: $(free -h | awk '/^Mem:/ {print $2}') | /: $(df -h / | awk 'NR==2 {print $2 " (" $5 " usado)"}') | Usuario: ${TARGET_USER:-root}"

  local -a rows=(
    "base:base-packages      "
    "00:00-storage-lvm     "
    "01:01-remove-snaps    "
    "02:02-disable-bloat   "
    "03:03-tune-memory-io  "
    "04:04-setup-docker    "
    "05:05-hardware-cockpit"
    "06:06-config-backups  "
    "ai:07-local-ai        "
    "07:07-media-stack-up  "
  )

  PREFLIGHT_ALL_DONE=1
  local row code label res state detail color
  for row in "${rows[@]}"; do
    code="${row%%:*}"
    label="${row#*:}"
    res="$(probe_status "${code}")"
    state="${res%%|*}"
    detail="${res#*|}"
    if [[ "${state}" != "HECHO" ]]; then
      PREFLIGHT_ALL_DONE=0
    fi
    case "${state}" in
      HECHO)     color="${C_GREEN}" ;;
      PENDIENTE) color="${C_CYAN}" ;;
      LEGACY|REPARAR) color="${C_YELLOW}" ;;
      *)         color="${C_RESET}" ;;
    esac
    printf '  %s[%-9s]%s %s  %s\n' "${color}${C_BOLD}" "${state}" "${C_RESET}" "${label}" "${detail}" >&2
  done
  printf '\n' >&2
}

choose_reinstall_mode() {
  # Si el usuario ya pasó un flag explícito, respetarlo
  if [[ -n "${MURRAY_REINSTALL_MODE}" ]]; then
    if [[ "${MURRAY_REINSTALL_MODE}" == "wipe-all" && "${MURRAY_WIPE_CONFIRMED}" != "BIGWHOOP" ]]; then
      die "Para --wipe-all tenés que pasar también --confirm-bigwhoop. Nada de volar el barco por accidente."
    fi
    return 0
  fi

  local has_existing=0
  if [[ -d "${LEGACY_STACK_DIR}" || -d "${STACK_DIR}" || -d /srv/media/movies || -d /srv/media/library ]]; then
    has_existing=1
  fi

  # Si es instalación 100% limpia o modo no-interactivo o sin /dev/tty -> preserve seguro
  if [[ "${has_existing}" -eq 0 || "${NON_INTERACTIVE}" == "1" || "${DRY_RUN}" == "1" || ! -r /dev/tty || ! -w /dev/tty ]]; then
    MURRAY_REINSTALL_MODE="preserve"
    return 0
  fi

  local default_choice="1"
  local tag_0="" tag_1=" (Recomendado)"
  if [[ "${PREFLIGHT_ALL_DONE}" -eq 1 ]]; then
    default_choice="0"
    tag_0=" (Recomendado — todo 10/10 HECHO)"
    tag_1=""
    log_section "SISTEMA OPERATIVO (10/10 HECHO) — ELEGÍ QUÉ QUERÉS HACER" \
      "Todo figura instalado y corriendo. Enter muestra la ficha completa sin modificar nada:"
  else
    log_section "INSTALACIÓN PREVIA DETECTADA — ELEGÍ TU DESTINO" \
      "Se hallaron rastros previos en /opt/stacks y/o /srv/media. Elegí cómo querés proceder:"
  fi

  cat <<EOF >&2
  ${C_CYAN}${C_BOLD}[0] Modo Catalejo — Ver ficha completa (Solo lectura)${tag_0}${C_RESET}
      Reconstruye y muestra en vivo todos los accesos, puertos, credenciales (.env),
      estado del cableado *arr, hardware y backups ${C_BOLD}sin modificar nada${C_RESET}.

  ${C_GREEN}${C_BOLD}[1] Modo Plaga Inmortal${tag_1}${C_RESET}
      Repara/actualiza lo que falte o se haya colgado, retira el viejo media-base,
      migra pelis/series viejas si quedaron sueltas y ${C_BOLD}CONSERVA tu .env y configs${C_RESET}.

  ${C_YELLOW}${C_BOLD}[2] Modo Caldero Vudú (Configs de cero, pelis a salvo)${C_RESET}
      Wipea contenedores, configs y .env viejos para re-armar y re-cablear todo de cero.
      ${C_BOLD}Tus pelis/series/música en /srv/media NO se borran.${C_RESET}

  ${C_RED}${C_BOLD}[3] Modo Pollo Diablo (Wipe TOTAL de cero)${C_RESET}
      Borra stacks, configs Y TODO /srv/media. Exige tipear 'BIGWHOOP' para confirmar.

EOF

  local choice=""
  printf '%sElegí opción [0/1/2/3] (Enter = %s): %s' "${C_BOLD}${C_CYAN}" "${default_choice}" "${C_RESET}" >/dev/tty
  read -r choice </dev/tty || choice="${default_choice}"
  choice="${choice:-${default_choice}}"

  case "${choice}" in
    0)
      MURRAY_REINSTALL_MODE="info"
      log_ok "Elegido [0] Modo Catalejo (solo lectura)."
      ;;
    1)
      MURRAY_REINSTALL_MODE="preserve"
      log_ok "Elegido [1] Modo Plaga Inmortal (preserve)."
      ;;
    2)
      MURRAY_REINSTALL_MODE="fresh-configs"
      log_warn "Elegido [2] Modo Caldero Vudú (fresh-configs — pelis intactas)."
      ;;
    3)
      local confirm=""
      printf '%sATENCIÓN: esto BORRA /srv/media entero. Escribí BIGWHOOP para confirmar (cualquier otra cosa vuelve a modo 1): %s' \
        "${C_RED}${C_BOLD}" "${C_RESET}" >/dev/tty
      read -r confirm </dev/tty || confirm=""
      if [[ "${confirm}" == "BIGWHOOP" ]]; then
        MURRAY_REINSTALL_MODE="wipe-all"
        MURRAY_WIPE_CONFIRMED="BIGWHOOP"
        log_warn "Confirmación recibida. Elegido [3] Modo Pollo Diablo (wipe-all)."
      else
        MURRAY_REINSTALL_MODE="preserve"
        log_info "Confirmación cancelada; volviendo de forma segura a [1] Modo Plaga Inmortal."
      fi
      ;;
    *)
      MURRAY_REINSTALL_MODE="preserve"
      log_warn "Opción inválida '${choice}'; aplicando [1] Modo Plaga Inmortal por seguridad."
      ;;
  esac
}

prompt_media_credentials() {
  # ¿Necesitamos pedir/definir credenciales nuevas?
  local need_creds=0
  if [[ "${FORCE_UPDATE_CREDENTIALS}" == "1" ]]; then
    need_creds=1
  elif [[ "${MURRAY_REINSTALL_MODE}" == "fresh-configs" || "${MURRAY_REINSTALL_MODE}" == "wipe-all" ]]; then
    need_creds=1
  elif [[ ! -f "${STACK_DIR}/.env" ]]; then
    need_creds=1
  fi

  if [[ "${need_creds}" -eq 0 ]]; then
    return 0
  fi

  # Si el usuario ya exportó MEDIA_USER y MEDIA_PASS por entorno, o no hay TTY, no preguntar
  if [[ -n "${MEDIA_USER:-}" && -n "${MEDIA_PASS:-}" ]]; then
    log_info "Credenciales provistas por variables de entorno (MEDIA_USER=${MEDIA_USER})."
    export MEDIA_USER MEDIA_PASS FORCE_UPDATE_CREDENTIALS
    return 0
  fi

  if [[ "${NON_INTERACTIVE}" == "1" || "${DRY_RUN}" == "1" || ! -r /dev/tty || ! -w /dev/tty ]]; then
    export MEDIA_USER="${MEDIA_USER:-murray}"
    export FORCE_UPDATE_CREDENTIALS
    return 0
  fi

  log_section "WIZARD DE CREDENCIALES ÚNICAS (APPS & SAMBA SMB)" \
    "Usuario dedicado SIN permisos sudo ni SSH — separado de tu cuenta Linux '${TARGET_USER:-root}'."

  cat <<EOF >&2
  Estas credenciales se configuran automáticamente en TODAS las apps del stack:
    • Jellyfin, Portainer, qBittorrent, Samba (Finder macOS)
    • Prowlarr, Sonarr, Radarr, Lidarr y Bazarr
  Tu usuario Linux (${C_BOLD}${TARGET_USER:-root}${C_RESET}) queda reservado solo para SSH y Cockpit (:9090).

EOF

  local chosen_user=""
  local default_user="${MEDIA_USER:-murray}"
  while true; do
    printf '%sUsuario dedicado para apps y SMB (Enter = %s): %s' \
      "${C_BOLD}${C_CYAN}" "${default_user}" "${C_RESET}" >/dev/tty
    read -r chosen_user </dev/tty || chosen_user=""
    chosen_user="${chosen_user:-${default_user}}"

    if [[ ! "${chosen_user}" =~ ^[a-z_][a-z0-9_-]*$ ]]; then
      printf '%s  Usuario inválido: usá solo minúsculas, números, "-" o "_" (empezando por letra).%s\n' \
        "${C_YELLOW}" "${C_RESET}" >/dev/tty
      continue
    fi

    if [[ -n "${TARGET_USER:-}" && "${chosen_user}" == "${TARGET_USER}" ]]; then
      local confirm_same=""
      printf '%s  Aviso: "%s" coincide con tu usuario Linux con sudo. Conviene usar uno separado (ej: murray). ¿Usarlo igual? [s/N]: %s' \
        "${C_YELLOW}" "${chosen_user}" "${C_RESET}" >/dev/tty
      read -r confirm_same </dev/tty || confirm_same=""
      if [[ "${confirm_same}" != "s" && "${confirm_same}" != "S" ]]; then
        continue
      fi
    fi
    break
  done

  local chosen_pass="" chosen_pass2=""
  while true; do
    printf '%sContraseña única (mín. 12 caracteres, Enter = generar aleatoria segura): %s' \
      "${C_BOLD}${C_CYAN}" "${C_RESET}" >/dev/tty
    read -rs chosen_pass </dev/tty || chosen_pass=""
    printf '\n' >/dev/tty

    if [[ -z "${chosen_pass}" ]]; then
      log_info "Se generará una contraseña aleatoria fuerte de 20 caracteres y se mostrará al finalizar."
      break
    fi

    if [[ "${#chosen_pass}" -lt 12 ]]; then
      printf '%s  Muy corta (%d chars): Portainer exige al menos 12 caracteres.%s\n' \
        "${C_YELLOW}" "${#chosen_pass}" "${C_RESET}" >/dev/tty
      continue
    fi

    if [[ "${chosen_pass}" =~ [[:space:]\"\'\`] ]]; then
      printf '%s  Evitá espacios o comillas en la contraseña para máxima compatibilidad con SMB/env.%s\n' \
        "${C_YELLOW}" "${C_RESET}" >/dev/tty
      continue
    fi

    printf '%sRepetí la contraseña para confirmar: %s' \
      "${C_BOLD}${C_CYAN}" "${C_RESET}" >/dev/tty
    read -rs chosen_pass2 </dev/tty || chosen_pass2=""
    printf '\n' >/dev/tty

    if [[ "${chosen_pass}" != "${chosen_pass2}" ]]; then
      printf '%s  Las contraseñas no coinciden; intentá de nuevo.%s\n' \
        "${C_YELLOW}" "${C_RESET}" >/dev/tty
      continue
    fi
    log_ok "Contraseña personalizada confirmada para '${chosen_user}'."
    break
  done

  export MEDIA_USER="${chosen_user}"
  if [[ -n "${chosen_pass}" ]]; then
    export MEDIA_PASS="${chosen_pass}"
  fi
  export FORCE_UPDATE_CREDENTIALS
}

should_run_module() {
  local mod_file="$1"
  local mod_num="${mod_file%%-*}"
  if [[ -n "${ONLY_MODULE}" ]]; then
    [[ "${mod_num}" == "${ONLY_MODULE}" || "${mod_file}" == "${ONLY_MODULE}" ]]
    return $?
  fi
  if [[ -n "${FROM_MODULE}" ]]; then
    [[ "${mod_num}" -ge "${FROM_MODULE}" ]]
    return $?
  fi
  return 0
}

pull_compose_service_with_retry() {
  local svc="$1"
  local max_attempts="${2:-5}"
  local attempt=1
  local delay=3

  while [[ "${attempt}" -le "${max_attempts}" ]]; do
    if docker compose pull "${svc}"; then
      return 0
    fi
    if [[ "${attempt}" -lt "${max_attempts}" ]]; then
      log_warn "Pull de '${svc}' falló (intento ${attempt}/${max_attempts}, posible rate-limit de lscr.io/ghcr.io); reintentando en ${delay}s..."
      sleep "${delay}"
      delay=$(( delay * 2 ))
    fi
    attempt=$(( attempt + 1 ))
  done

  return 1
}

bring_up_media_stack() {
  if [[ "${SKIP_STACK}" == "1" || -n "${ONLY_MODULE}" ]]; then
    log_info "Omitiendo arranque del stack Docker (--skip-stack o --only activo)."
    return 0
  fi

  log_step "8" "9" "Despliegue Docker Compose" "Descargando imágenes (secuencial con reintentos) y levantando ${STACK_DIR}"
  if is_dry_run; then
    log_dry "Ejecutaría en ${STACK_DIR}: pull secuencial con backoff por servicio + docker compose up -d --remove-orphans"
    return 0
  fi

  if [[ ! -f "${STACK_DIR}/docker-compose.yml" ]]; then
    die "No existe ${STACK_DIR}/docker-compose.yml; el módulo 04 no terminó correctamente."
  fi

  (
    cd "${STACK_DIR}"
    docker compose config --quiet

    local -a services=()
    local svc svc_image
    while IFS= read -r svc; do
      [[ -n "${svc}" ]] && services+=("${svc}")
    done < <(docker compose config --services)

    local total="${#services[@]}"
    local idx=1
    log_info "Pre-descargando ${total} imágenes de a una (evita rate-limit de ráfaga en lscr.io/ghcr.io y protege I/O HDD)..."
    for svc in "${services[@]}"; do
      log_info "[${idx}/${total}] Verificando/descargando imagen: ${svc}"
      if ! pull_compose_service_with_retry "${svc}" 5; then
        svc_image="$(docker compose config --format json 2>/dev/null | jq -r --arg s "${svc}" '.services[$s].image // empty' 2>/dev/null || true)"
        if [[ -n "${svc_image}" ]] && docker image inspect "${svc_image}" >/dev/null 2>&1; then
          log_warn "No se pudo consultar el registry para '${svc}' tras 5 intentos, pero la imagen local '${svc_image}' existe; continuando con caché local."
        else
          die "No se pudo descargar la imagen del servicio '${svc}' tras 5 intentos."
        fi
      fi
      idx=$(( idx + 1 ))
    done

    docker compose up -d --remove-orphans
  )
  log_ok "Contenedores del media stack arriba en ${STACK_DIR}."
}

run_arr_wiring() {
  if [[ "${SKIP_STACK}" == "1" || "${SKIP_WIRE}" == "1" || -n "${ONLY_MODULE}" ]]; then
    log_info "Omitiendo cableado automático *arr (--skip-stack / --skip-wire / --only)."
    return 0
  fi

  log_step "9" "9" "Cableado Automático *arr + Recyclarr v8" "Configurando qBittorrent v5, Prowlarr, Byparr, Sonarr, Radarr, Lidarr, Bazarr y Recyclarr"
  if is_dry_run; then
    log_dry "Ejecutaría: bash ${STACK_DIR}/wire-arr-stack.sh"
    return 0
  fi

  if bash "${STACK_DIR}/wire-arr-stack.sh"; then
    log_ok "Cableado API completado."
  else
    log_warn "El cableado API reportó algún aviso; podés re-ejecutarlo en cualquier momento con: sudo bash ${STACK_DIR}/wire-arr-stack.sh"
  fi
}

print_final_summary() {
  local host_short lan_ip
  host_short="$(hostname -s 2>/dev/null || hostname)"
  lan_ip="$(detect_lan_ip)"

  log_section "RESUMEN FINAL — TU FORTALEZA ESTÁ OPERATIVA" \
    "Log completo guardado en ${MURRAY_LOG_FILE}"

  local portal_block
  portal_block="    • Portal Workbench:       http://${host_short}.local   (301 → https)"
  if systemctl is-active --quiet scumm-mdns-alias.service 2>/dev/null; then
    portal_block+=$'\n'"    • Portal (alias mDNS):    http://fandango3.local   (301 → https)"
  fi

  cat <<EOF >&2
  ${C_BOLD}Accesos Web (mDNS o IP LAN ${lan_ip}):${C_RESET}
${portal_block}
    • Jellyfin (Streaming):   http://${host_short}.local:8096
    • Cockpit (Host/Discos):  https://${host_short}.local:9090
    • Portainer (Docker):     https://${host_short}.local:9443
    • qBittorrent:            http://${host_short}.local:8080
    • Prowlarr (Indexers):    http://${host_short}.local:9696
    • Sonarr (Series):        http://${host_short}.local:8989
    • Radarr (Películas):     http://${host_short}.local:7878
    • Lidarr (Música):        http://${host_short}.local:8686
    • Bazarr (Subtítulos):    http://${host_short}.local:6767
    • macOS Finder (Samba):   Cmd + K -> smb://${host_short}.local/media

EOF

  if [[ -r "${GENERATED_ENV_MARKER}" ]]; then
    local gen_user gen_pass
    gen_user="$(read_env_var "${GENERATED_ENV_MARKER}" "MEDIA_USER" "murray")"
    gen_pass="$(read_env_var "${GENERATED_ENV_MARKER}" "MEDIA_PASS" "")"
    cat <<EOF >&2
  ${C_YELLOW}${C_BOLD}Credenciales únicas del stack (Jellyfin, Portainer, qBit, *arr, Bazarr y Samba SMB):${C_RESET}
    • Usuario:    ${gen_user}  (dedicado, sin acceso SSH ni sudo)
    • Contraseña: ${gen_pass}
    • Archivo:    ${STACK_DIR}/.env (preservado en futuras corridas)
    • Nota:       Para SSH y Cockpit (:9090) seguís usando tu usuario Linux (${TARGET_USER:-root}).

EOF
    rm -f "${GENERATED_ENV_MARKER}"
  else
    printf '  %sCredenciales:%s Preservadas en %s/.env (ver con: murray-info)\n\n' "${C_BOLD}" "${C_RESET}" "${STACK_DIR}" >&2
  fi

  cat <<EOF >&2
  ${C_BOLD}Comandos útiles post-instalación:${C_RESET}
    • Ver puertos y credenciales: murray-info  (o murray-info --no-secrets)
    • Operar docker sin sudo:     newgrp docker  (o reconectar SSH)
    • Auditar salud del sistema:  sudo ${STACK_DIR}/audit.sh
    • Re-cablear stack *arr:      sudo ${STACK_DIR}/wire-arr-stack.sh
    • Backup manual inmediato:    sudo systemctl start media-config-backup.service
    • Re-correr / auto-reparar:   curl -fsSL https://raw.githubusercontent.com/${REPO_OWNER}/${REPO_NAME}/${REPO_BRANCH}/murrayplagaimortal.sh | sudo bash

  ${C_MAGENTA}${C_BOLD}¡MWAHAHAHAHA! Que los hardlinks sean atómicos y el uptime eterno. ¡Tiembla ante Murray!${C_RESET}
EOF
}

main() {
  parse_args "$@"
  pre_require_root_and_ubuntu
  acquire_lock
  bootstrap_git_and_repo

  export BOOTSTRAP_ROOT
  export DRY_RUN
  # shellcheck source=lib/murray-ui.sh
  source "${BOOTSTRAP_ROOT}/lib/murray-ui.sh"

  export TARGET_USER
  TARGET_USER="$(detect_target_user)"

  print_murray_banner

  if [[ "${INFO_ONLY}" -eq 1 ]]; then
    bash "${BOOTSTRAP_ROOT}/scripts/murray-info.sh" ${INFO_ARGS[@]+"${INFO_ARGS[@]}"}
    exit $?
  fi

  if [[ "${AUDIT_ONLY}" -eq 1 ]]; then
    bash "${BOOTSTRAP_ROOT}/scripts/audit.sh"
    exit $?
  fi

  if [[ "${PACKAGES_ONLY}" -eq 1 ]]; then
    log_section "SINCRONIZACIÓN DE PAQUETES BASE (--packages-only)" \
      "Instalando únicamente paquetes base faltantes sin tocar Docker, configs ni firewall (dry_run=${DRY_RUN})"
    install_base_packages
    exit $?
  fi

  print_preflight_dashboard
  choose_reinstall_mode

  if [[ "${MURRAY_REINSTALL_MODE}" == "info" ]]; then
    bash "${BOOTSTRAP_ROOT}/scripts/murray-info.sh" ${INFO_ARGS[@]+"${INFO_ARGS[@]}"}
    exit $?
  fi

  prompt_media_credentials

  export MURRAY_REINSTALL_MODE
  export MURRAY_WIPE_CONFIRMED
  export FORCE_UPDATE_CREDENTIALS

  log_info "Plan confirmado: modo='${MURRAY_REINSTALL_MODE}' | usuario='${TARGET_USER:-root}' | dry_run=${DRY_RUN}"
  install_base_packages

  local total_steps=10
  local idx=1
  local entry mod_file mod_desc mod_path
  for entry in "${MODULES[@]}"; do
    mod_file="${entry%%:*}"
    mod_desc="${entry#*:}"
    if should_run_module "${mod_file}"; then
      mod_path="${BOOTSTRAP_ROOT}/modules/${mod_file}"
      if [[ ! -f "${mod_path}" ]]; then
        die "Falta módulo requerido: ${mod_path}"
      fi
      log_step "${idx}" "${total_steps}" "${mod_file}" "${mod_desc}"
      bash "${mod_path}"
      if ! is_dry_run; then
        printf '%s=%s\n' "${mod_file}" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >> "${STATE_DIR}/history.log"
      fi
    else
      log_info "Módulo omitido por filtro (--only/--from): ${mod_file}"
    fi
    idx=$(( idx + 1 ))
  done

  bring_up_media_stack
  run_arr_wiring

  if ! is_dry_run && [[ -z "${ONLY_MODULE}" ]]; then
    log_section "AUDITORÍA POST-INSTALACIÓN (READ-ONLY)" "Verificando cada señal real antes de cantar victoria"
    bash "${BOOTSTRAP_ROOT}/scripts/audit.sh" || log_warn "audit.sh marcó algún WARN/FAIL (revisá el detalle arriba; algunos servicios pueden tardar unos segundos extra en completar healthcheck)."
  fi

  print_final_summary
}

main "$@"

