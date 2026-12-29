#!/usr/bin/env bash
# ==============================================================================
# scripts/murray-info.sh — Ficha completa 100% read-only de lo instalado
# - Reconstruye accesos, puertos, estado de contenedores, hardware, backups y
#   credenciales directamente desde el estado vivo del servidor y .env
# - Nunca modifica nada ni escribe secretos en /var/log/murray-bootstrap.log
# - Funciona con o sin sudo (algunos datos como UFW/backup.env requieren sudo)
#
# Uso:
#   murray-info                 # Ficha completa (muestra MEDIA_USER/MEDIA_PASS)
#   murray-info --no-secrets    # Oculta contraseñas y API keys (seguro para pegar)
#   murray-info --show-api-keys # Muestra además las API keys *arr completas
# ==============================================================================
set -euo pipefail
IFS=$'\n\t'

SOURCE_PATH="${BASH_SOURCE[0]}"
if command -v readlink >/dev/null 2>&1; then
  SOURCE_PATH="$(readlink -f "${SOURCE_PATH}" 2>/dev/null || printf '%s' "${SOURCE_PATH}")"
fi
SCRIPT_DIR="$(cd "$(dirname "${SOURCE_PATH}")" && pwd)"

if [[ -f "${SCRIPT_DIR}/../lib/murray-ui.sh" ]]; then
  # shellcheck source=../lib/murray-ui.sh
  source "${SCRIPT_DIR}/../lib/murray-ui.sh"
elif [[ -f "${SCRIPT_DIR}/lib/murray-ui.sh" ]]; then
  # shellcheck source=/dev/null
  source "${SCRIPT_DIR}/lib/murray-ui.sh"
else
  read_env_var() {
    local env_file="$1" key="$2" def="${3:-}"
    [[ -r "${env_file}" ]] || { printf '%s\n' "${def}"; return 0; }
    awk -F= -v k="${key}" '
      $0 ~ /^[[:space:]]*#/ || $0 ~ /^[[:space:]]*$/ { next }
      {
        lhs=$1; gsub(/^[[:space:]]+|[[:space:]]+$/, "", lhs)
        if (lhs==k) {
          rhs=substr($0, index($0, "=")+1)
          gsub(/^[[:space:]]+|[[:space:]]+$/, "", rhs)
          gsub(/^["'\'']|["'\'']$/, "", rhs)
          v=rhs
        }
      }
      END { print (v=="" ? "'"${def}"'" : v) }
    ' "${env_file}" 2>/dev/null
  }
  detect_lan_ip() {
    local ip
    ip="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") {print $(i+1); exit}}' || true)"
    [[ -z "${ip}" ]] && ip="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"
    printf '%s\n' "${ip:-127.0.0.1}"
  }
  detect_wifi_iface() {
    if command -v iw >/dev/null 2>&1; then
      iw dev 2>/dev/null | awk '$1=="Interface" {print $2; exit}' || true
    fi
  }
fi

# Colores ligados a stdout (fd 1) para salida limpia si se redirige a archivo/pipe
if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
  I_RESET=$'\033[0m'
  I_BOLD=$'\033[1m'
  I_DIM=$'\033[2m'
  I_RED=$'\033[31m'
  I_GREEN=$'\033[32m'
  I_YELLOW=$'\033[33m'
  I_MAGENTA=$'\033[35m'
  I_CYAN=$'\033[36m'
else
  I_RESET="" I_BOLD="" I_DIM="" I_RED="" I_GREEN="" I_YELLOW="" I_MAGENTA="" I_CYAN=""
fi

STACK_DIR="${STACK_DIR:-/opt/stacks/media}"
ENV_FILE="${STACK_DIR}/.env"
BACKUP_ENV="/etc/media-backup.env"
BACKUP_STATE="/var/lib/murray-bootstrap/last-backup.status"

NO_SECRETS=0
SHOW_API_KEYS=0

usage() {
  cat <<'EOF'
Uso: murray-info [opciones]

Reconstruye en modo solo lectura la ficha completa de tu servidor Murray:
accesos web, puertos activos, estado de contenedores, credenciales (.env),
cableado *arr, hardware y backups.

Opciones:
  --no-secrets, --hide-secrets  Oculta contraseñas y API keys (seguro para compartir)
  --show-api-keys               Muestra las API keys *arr completas
  -h, --help                    Muestra esta ayuda
EOF
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --no-secrets|--hide-secrets)
        NO_SECRETS=1
        ;;
      --show-api-keys)
        SHOW_API_KEYS=1
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        printf 'Opción desconocida: %s (usá --help)\n' "$1" >&2
        exit 1
        ;;
    esac
    shift
  done
}

section_hdr() {
  printf '\n%s-- %s --%s\n' "${I_BOLD}${I_CYAN}" "$1" "${I_RESET}"
}

kv() {
  local label="$1:"
  local val="$2"
  local pad=$(( 23 - ${#label} ))
  if [[ "${pad}" -lt 1 ]]; then
    pad=1
  fi
  printf '  %s%*s%s\n' "${label}" "${pad}" "" "${val}"
}

extract_xml_key() {
  local xml_file="$1"
  [[ -r "${xml_file}" ]] || return 0
  sed -n 's:.*<ApiKey>\([^<]*\)</ApiKey>.*:\1:p' "${xml_file}" 2>/dev/null | head -n 1 | tr -d '[:space:]'
}

find_bazarr_config() {
  local p
  for p in \
    "${CONFIG_ROOT}/bazarr/config/config.yaml" \
    "${CONFIG_ROOT}/bazarr/config.yaml" \
    "${CONFIG_ROOT}/bazarr/config/config.ini" \
    "${CONFIG_ROOT}/bazarr/config.ini"; do
    if [[ -e "${p}" ]]; then
      printf '%s\n' "${p}"
      return 0
    fi
  done
  printf '%s\n' "${CONFIG_ROOT}/bazarr/config/config.yaml"
}

extract_bazarr_key() {
  local cfg_file="$1"
  [[ -r "${cfg_file}" ]] || return 0
  if [[ "${cfg_file}" == *.yaml || "${cfg_file}" == *.yml ]]; then
    awk '
      /^auth:/ { in_auth=1; next }
      /^[^[:space:]]/ { in_auth=0 }
      in_auth && /^[[:space:]]+apikey:/ {
        sub(/^[[:space:]]+apikey:[[:space:]]*/, "")
        gsub(/["'\''[:space:]]/, "")
        print
        exit
      }
    ' "${cfg_file}" 2>/dev/null
  else
    awk -F= '
      /^\[auth\]/ { in_auth=1; next }
      /^\[/ { in_auth=0 }
      in_auth && $1 ~ /^[[:space:]]*apikey[[:space:]]*$/ {
        gsub(/[[:space:]]/, "", $2)
        print $2
        exit
      }
    ' "${cfg_file}" 2>/dev/null
  fi
}

unit_state() {
  local st
  st="$(systemctl is-active "$1" 2>/dev/null || true)"
  printf '%s' "${st:-inactivo}"
}

format_key_value() {
  local val="$1"
  local filepath="$2"
  if [[ "${NO_SECRETS}" -eq 1 ]]; then
    if [[ -n "${val}" ]]; then
      printf '%s<oculto (--no-secrets)>%s' "${I_DIM}" "${I_RESET}"
    elif [[ -e "${filepath}" && ! -r "${filepath}" ]]; then
      printf '%s(requiere sudo para leer)%s' "${I_YELLOW}" "${I_RESET}"
    else
      printf '%s(no generada)%s' "${I_YELLOW}" "${I_RESET}"
    fi
    return 0
  fi

  if [[ -n "${val}" ]]; then
    if [[ "${SHOW_API_KEYS}" -eq 1 ]]; then
      printf '%s' "${val}"
    else
      local tail4="${val}"
      if [[ "${#val}" -ge 4 ]]; then
        tail4="${val: -4}"
      fi
      printf '%sOK%s %s(...%s)%s' "${I_GREEN}" "${I_RESET}" "${I_DIM}" "${tail4}" "${I_RESET}"
    fi
  elif [[ -e "${filepath}" && ! -r "${filepath}" ]]; then
    printf '%s(sin permiso — ejecutá: sudo murray-info)%s' "${I_YELLOW}" "${I_RESET}"
  else
    printf '%s(no generada aún)%s' "${I_YELLOW}" "${I_RESET}"
  fi
}

docker_can_talk() {
  command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1
}

container_status_pair() {
  local name="$1"
  if [[ "${DOCKER_OK}" -ne 1 ]]; then
    printf '%s|[sin docker]' "${I_YELLOW}"
    return 0
  fi
  local state health
  state="$(docker inspect -f '{{.State.Status}}' "${name}" 2>/dev/null || printf 'missing')"
  health="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "${name}" 2>/dev/null || printf 'none')"

  if [[ "${state}" == "running" && "${health}" == "healthy" ]]; then
    printf '%s|[UP healthy]' "${I_GREEN}${I_BOLD}"
  elif [[ "${state}" == "running" && "${health}" == "none" ]]; then
    printf '%s|[UP]' "${I_GREEN}${I_BOLD}"
  elif [[ "${state}" == "running" ]]; then
    printf '%s|[UP %s]' "${I_YELLOW}${I_BOLD}" "${health}"
  elif [[ "${state}" == "missing" ]]; then
    printf '%s|[NO CREADO]' "${I_DIM}"
  else
    printf '%s|[%s]' "${I_RED}${I_BOLD}" "${state}"
  fi
}

published_port() {
  local container="$1"
  local internal_port="$2"
  local fallback="$3"
  if [[ "${DOCKER_OK}" -eq 1 ]]; then
    local mapped
    mapped="$(docker port "${container}" "${internal_port}" 2>/dev/null | head -n 1 | awk -F: '{print $NF}' || true)"
    if [[ -n "${mapped}" ]]; then
      printf '%s' "${mapped}"
      return 0
    fi
  fi
  printf '%s' "${fallback}"
}

print_service_row() {
  local label="$1"
  local status_pair="$2"
  local primary_url="$3"
  local alt_url="${4:-}"
  local status_color="${status_pair%%|*}"
  local status_text="${status_pair#*|}"
  printf '  %-13s %s%-16s%s %-34s' "${label}" "${status_color}" "${status_text}" "${I_RESET}" "${primary_url}"
  if [[ -n "${alt_url}" ]]; then
    printf ' %s(%s)%s' "${I_DIM}" "${alt_url}" "${I_RESET}"
  fi
  printf '\n'
}

load_env_config() {
  ENV_STATUS="ausente"
  COMPOSE_FILE="docker-compose.yml"
  COMPOSE_PROFILES=""
  BIND_ADDR="0.0.0.0"
  TZ_VAL="America/Montevideo"
  PUID="1000"
  PGID="1000"
  RENDER_GID=""
  VIDEO_GID=""
  MEDIA_ROOT="/srv/media"
  CONFIG_ROOT="${STACK_DIR}/config"
  TORRENTING_PORT="6881"
  MEDIA_USER=""
  MEDIA_PASS=""

  if [[ -r "${ENV_FILE}" ]]; then
    ENV_STATUS="ok"
    COMPOSE_FILE="$(read_env_var "${ENV_FILE}" "COMPOSE_FILE" "docker-compose.yml")"
    COMPOSE_PROFILES="$(read_env_var "${ENV_FILE}" "COMPOSE_PROFILES" "")"
    BIND_ADDR="$(read_env_var "${ENV_FILE}" "BIND_ADDR" "0.0.0.0")"
    TZ_VAL="$(read_env_var "${ENV_FILE}" "TZ" "America/Montevideo")"
    PUID="$(read_env_var "${ENV_FILE}" "PUID" "1000")"
    PGID="$(read_env_var "${ENV_FILE}" "PGID" "1000")"
    RENDER_GID="$(read_env_var "${ENV_FILE}" "RENDER_GID" "")"
    VIDEO_GID="$(read_env_var "${ENV_FILE}" "VIDEO_GID" "")"
    MEDIA_ROOT="$(read_env_var "${ENV_FILE}" "MEDIA_ROOT" "/srv/media")"
    CONFIG_ROOT="$(read_env_var "${ENV_FILE}" "CONFIG_ROOT" "${STACK_DIR}/config")"
    TORRENTING_PORT="$(read_env_var "${ENV_FILE}" "TORRENTING_PORT" "6881")"
    MEDIA_USER="$(read_env_var "${ENV_FILE}" "MEDIA_USER" "")"
    MEDIA_PASS="$(read_env_var "${ENV_FILE}" "MEDIA_PASS" "")"
  elif [[ -e "${ENV_FILE}" ]]; then
    ENV_STATUS="sin_permiso"
  fi

  if [[ "${BIND_ADDR}" == "0.0.0.0" || -z "${BIND_ADDR}" ]]; then
    API_HOST="127.0.0.1"
    DISPLAY_HOST="${HOST_SHORT}.local"
    DISPLAY_ALT="${LAN_IP}"
  else
    API_HOST="${BIND_ADDR}"
    DISPLAY_HOST="${BIND_ADDR}"
    DISPLAY_ALT="solo local / túnel SSH"
  fi
}

print_host_section() {
  section_hdr "Host, Red & Hardware"
  local os_name="Ubuntu"
  if [[ -r /etc/os-release ]]; then
    os_name="$(awk -F= '$1=="PRETTY_NAME" {gsub(/^"|"$/,"",$2); print $2; exit}' /etc/os-release 2>/dev/null || printf 'Ubuntu')"
  fi

  local ram_str shm_str root_str up_str
  ram_str="$(free -h 2>/dev/null | awk '/^Mem:/ {print $3 "/" $2}' || true)"
  shm_str="$(df -h /dev/shm 2>/dev/null | awk 'NR==2 {print $3 "/" $2}' || true)"
  root_str="$(df -h / 2>/dev/null | awk 'NR==2 {print $3 "/" $2 " (" $5 " usado, " $4 " libres)"}' || true)"
  up_str="$(uptime -p 2>/dev/null || uptime 2>/dev/null | sed 's/^[[:space:]]*//' || true)"

  kv "Host / mDNS" "${HOST_FQDN}  (${HOST_SHORT}.local)"
  kv "IP LAN" "${LAN_IP}"
  kv "Sistema" "${os_name} | Kernel $(uname -r) | ${up_str:-n/a}"
  kv "RAM / /dev/shm" "RAM ${ram_str:-n/a} | /dev/shm ${shm_str:-n/a}"
  kv "Disco raíz (/)" "${root_str:-n/a}"

  # Hardware QuickSync + Wi-Fi
  if [[ -e /dev/dri/renderD128 ]]; then
    local dri_info
    dri_info="$(stat -c '%A %G(%g)' /dev/dri/renderD128 2>/dev/null || printf 'presente')"
    kv "Intel QuickSync" "/dev/dri/renderD128 (${dri_info})"
  else
    kv "Intel QuickSync" "no detectado (perfil sin iGPU / VPS)"
  fi

  local wifi_iface wifi_ps ideapad_state
  wifi_iface="$(detect_wifi_iface || true)"
  if [[ -n "${wifi_iface}" ]]; then
    wifi_ps="$(iw dev "${wifi_iface}" get power_save 2>/dev/null | awk '{print $NF}' || printf 'n/a')"
    if lsmod 2>/dev/null | awk '$1=="ideapad_laptop" {found=1} END {exit found ? 0 : 1}'; then
      ideapad_state="ideapad_laptop=CARGADO (requiere reboot)"
    elif [[ -f /etc/modprobe.d/blacklist-ideapad.conf ]]; then
      ideapad_state="ideapad_laptop=blacklisted"
    else
      ideapad_state="sin blacklist"
    fi
    kv "Wi-Fi" "${wifi_iface} (power_save=${wifi_ps}, ${ideapad_state})"
  fi

  local avahi_st cockpit_st ufw_st
  avahi_st="$(unit_state avahi-daemon.service)"
  cockpit_st="$(unit_state cockpit.socket)"
  if [[ "${EUID}" -eq 0 ]] && command -v ufw >/dev/null 2>&1; then
    ufw_st="$(ufw status 2>/dev/null | head -n 1 | sed 's/^Status: //' || printf 'desconocido')"
  elif command -v ufw >/dev/null 2>&1; then
    ufw_st="(ejecutá con sudo para consultar)"
  else
    ufw_st="no instalado"
  fi
  kv "Servicios host" "Avahi=${avahi_st} | Cockpit=${cockpit_st} | UFW=${ufw_st}"
}

print_stack_config_section() {
  section_hdr "Configuración del Stack (${ENV_FILE})"
  if [[ "${ENV_STATUS}" == "ausente" ]]; then
    printf '  %sNo existe %s todavía.%s\n' "${I_YELLOW}" "${ENV_FILE}" "${I_RESET}"
    return 0
  elif [[ "${ENV_STATUS}" == "sin_permiso" ]]; then
    printf '  %sSin permisos para leer %s — ejecutá: sudo murray-info%s\n' "${I_YELLOW}" "${ENV_FILE}" "${I_RESET}"
    return 0
  fi

  local profile_label="Portable Cloud (sin /dev/dri)"
  if [[ "${COMPOSE_FILE}" == *"lenovo"* ]]; then
    profile_label="Bare-Metal Lenovo (QuickSync + /dev/shm)"
  fi
  kv "Perfil Compose" "${COMPOSE_FILE}  [${profile_label}]"
  kv "Bind / Zona horaria" "BIND_ADDR=${BIND_ADDR} | TZ=${TZ_VAL}"
  kv "Identidad (UID:GID)" "PUID=${PUID} | PGID=${PGID}${RENDER_GID:+ | RENDER_GID=${RENDER_GID}}${VIDEO_GID:+ | VIDEO_GID=${VIDEO_GID}}"
  kv "Rutas" "MEDIA_ROOT=${MEDIA_ROOT} | CONFIG_ROOT=${CONFIG_ROOT}"
  kv "Puerto Torrent" "${TORRENTING_PORT}/tcp + ${TORRENTING_PORT}/udp"
}

print_services_section() {
  section_hdr "Servicios, Puertos & Accesos"

  local cockpit_pair
  if systemctl is-active --quiet cockpit.socket 2>/dev/null; then
    cockpit_pair="${I_GREEN}${I_BOLD}|[SOCKET ACTIVO]"
  else
    cockpit_pair="${I_YELLOW}${I_BOLD}|[INACTIVO]"
  fi

  local p_portainer p_jellyfin p_qbit p_prowlarr p_sonarr p_radarr p_lidarr p_bazarr p_smb
  p_portainer="$(published_port portainer 9443/tcp 9443)"
  p_jellyfin="$(published_port jellyfin 8096/tcp 8096)"
  p_qbit="$(published_port qbittorrent 8080/tcp 8080)"
  p_prowlarr="$(published_port prowlarr 9696/tcp 9696)"
  p_sonarr="$(published_port sonarr 8989/tcp 8989)"
  p_radarr="$(published_port radarr 7878/tcp 7878)"
  p_lidarr="$(published_port lidarr 8686/tcp 8686)"
  p_bazarr="$(published_port bazarr 6767/tcp 6767)"
  p_smb="$(published_port samba 445/tcp 445)"

  local alt_https_prefix alt_http_prefix alt_smb
  if [[ "${BIND_ADDR}" == "0.0.0.0" || -z "${BIND_ADDR}" ]]; then
    alt_https_prefix="https://${LAN_IP}"
    alt_http_prefix="http://${LAN_IP}"
    alt_smb="smb://${LAN_IP}/media"
  else
    alt_https_prefix=""
    alt_http_prefix=""
    alt_smb="${DISPLAY_ALT}"
  fi

  local p80 p443
  p80="$(published_port scumm-portal 80/tcp 80)"
  p443="$(published_port scumm-portal 443/tcp 443)"
  print_service_row "scumm-portal" "$(container_status_pair scumm-portal)" \
    "http://fandango3.local:${p80}" \
    "http://murray.local:${p80} → :${p443}"

  print_service_row "Cockpit"     "${cockpit_pair}"                       "https://${HOST_SHORT}.local:9090"           "https://${LAN_IP}:9090"
  print_service_row "Portainer"   "$(container_status_pair portainer)"    "https://${DISPLAY_HOST}:${p_portainer}"     "${alt_https_prefix:+${alt_https_prefix}:${p_portainer}}"
  print_service_row "Jellyfin"    "$(container_status_pair jellyfin)"     "http://${DISPLAY_HOST}:${p_jellyfin}"       "${alt_http_prefix:+${alt_http_prefix}:${p_jellyfin}}"

  # Mostrar Plex solo si está creado o activado en COMPOSE_PROFILES
  if [[ "${COMPOSE_PROFILES}" == *"plex"* ]] || ( [[ "${DOCKER_OK}" -eq 1 ]] && docker inspect plex >/dev/null 2>&1 ); then
    local p_plex
    p_plex="$(published_port plex 32400/tcp 32400)"
    print_service_row "Plex"      "$(container_status_pair plex)"         "http://${DISPLAY_HOST}:${p_plex}/web"       "${alt_http_prefix:+${alt_http_prefix}:${p_plex}/web}"
  fi

  print_service_row "qBittorrent" "$(container_status_pair qbittorrent)"  "http://${DISPLAY_HOST}:${p_qbit}"          "${alt_http_prefix:+${alt_http_prefix}:${p_qbit}}"
  print_service_row "Prowlarr"    "$(container_status_pair prowlarr)"     "http://${DISPLAY_HOST}:${p_prowlarr}"      "${alt_http_prefix:+${alt_http_prefix}:${p_prowlarr}}"
  print_service_row "Sonarr"      "$(container_status_pair sonarr)"       "http://${DISPLAY_HOST}:${p_sonarr}"        "${alt_http_prefix:+${alt_http_prefix}:${p_sonarr}}"
  print_service_row "Radarr"      "$(container_status_pair radarr)"       "http://${DISPLAY_HOST}:${p_radarr}"        "${alt_http_prefix:+${alt_http_prefix}:${p_radarr}}"
  print_service_row "Lidarr"      "$(container_status_pair lidarr)"       "http://${DISPLAY_HOST}:${p_lidarr}"        "${alt_http_prefix:+${alt_http_prefix}:${p_lidarr}}"
  print_service_row "Bazarr"      "$(container_status_pair bazarr)"       "http://${DISPLAY_HOST}:${p_bazarr}"        "${alt_http_prefix:+${alt_http_prefix}:${p_bazarr}}"
  print_service_row "Byparr"      "$(container_status_pair byparr)"       "http://byparr:8191"                        "interno en media_net"
  print_service_row "Samba (SMB)" "$(container_status_pair samba)"        "smb://${DISPLAY_HOST}/media"               "${alt_smb}${p_smb:+ | puerto ${p_smb}}"

  if [[ "${DOCKER_OK}" -ne 1 ]]; then
    printf '  %sNota: tu sesión actual no tiene acceso al socket Docker (ejecutá "newgrp docker" o "sudo murray-info").%s\n' "${I_YELLOW}" "${I_RESET}"
  fi
}

print_credentials_section() {
  section_hdr "Credenciales & API Keys (solo pantalla, nunca en log)"
  if [[ "${ENV_STATUS}" == "ok" ]]; then
    kv "Usuario Apps & SMB" "${MEDIA_USER:-<vacío>}  ${I_DIM}(dedicado sin sudo: Jellyfin, Portainer, qBit, *arr, Bazarr y SMB)${I_RESET}"
    if [[ "${NO_SECRETS}" -eq 1 ]]; then
      kv "Contraseña" "${I_DIM}<oculto (--no-secrets)>${I_RESET}"
    else
      kv "Contraseña" "${I_YELLOW}${I_BOLD}${MEDIA_PASS:-<vacía>}${I_RESET}"
    fi
  elif [[ "${ENV_STATUS}" == "sin_permiso" ]]; then
    kv "Usuario Apps & SMB" "${I_YELLOW}(requiere sudo para leer ${ENV_FILE})${I_RESET}"
  else
    kv "Usuario Apps & SMB" "${I_YELLOW}(${ENV_FILE} ausente)${I_RESET}"
  fi
  kv "SSH & Cockpit (:9090)" "tu usuario Linux del host (con sudo — separado de las apps)"

  local samba_env="${CONFIG_ROOT}/samba/samba.env"
  if [[ -r "${samba_env}" ]]; then
    kv "Samba samba.env" "${I_GREEN}sincronizado${I_RESET} (${samba_env})"
  elif [[ -e "${samba_env}" ]]; then
    kv "Samba samba.env" "presente (${samba_env})"
  else
    kv "Samba samba.env" "${I_YELLOW}ausente${I_RESET}"
  fi

  local bazarr_cfg
  bazarr_cfg="$(find_bazarr_config)"

  PROWLARR_KEY="$(extract_xml_key "${CONFIG_ROOT}/prowlarr/config.xml")"
  SONARR_KEY="$(extract_xml_key "${CONFIG_ROOT}/sonarr/config.xml")"
  RADARR_KEY="$(extract_xml_key "${CONFIG_ROOT}/radarr/config.xml")"
  LIDARR_KEY="$(extract_xml_key "${CONFIG_ROOT}/lidarr/config.xml")"
  BAZARR_KEY="$(extract_bazarr_key "${bazarr_cfg}")"

  kv "API Key Prowlarr" "$(format_key_value "${PROWLARR_KEY}" "${CONFIG_ROOT}/prowlarr/config.xml")"
  kv "API Key Sonarr"   "$(format_key_value "${SONARR_KEY}"   "${CONFIG_ROOT}/sonarr/config.xml")"
  kv "API Key Radarr"   "$(format_key_value "${RADARR_KEY}"   "${CONFIG_ROOT}/radarr/config.xml")"
  kv "API Key Lidarr"   "$(format_key_value "${LIDARR_KEY}"   "${CONFIG_ROOT}/lidarr/config.xml")"
  kv "API Key Bazarr"   "$(format_key_value "${BAZARR_KEY}"   "${bazarr_cfg}")"

  if [[ "${NO_SECRETS}" -eq 0 && "${SHOW_API_KEYS}" -eq 0 ]]; then
    printf '  %sTip: usá "murray-info --show-api-keys" para ver API keys completas o "--no-secrets" para ocultar contraseñas.%s\n' "${I_DIM}" "${I_RESET}"
  fi
}

print_wiring_and_backups_section() {
  section_hdr "Cableado *arr & Backups (BigWhoop)"

  if command -v curl >/dev/null 2>&1; then
    local port_code jf_wiz
    port_code="$(curl -ksS --max-time 3 -o /dev/null -w '%{http_code}' "https://${API_HOST}:9443/api/users/admin/check" 2>/dev/null || true)"
    port_code="${port_code:-000}"
    case "${port_code}" in
      204) kv "Portainer Admin" "${I_GREEN}inicializado${I_RESET} (usá usuario/clave de .env)" ;;
      404) kv "Portainer Admin" "${I_YELLOW}sin inicializar${I_RESET} (corré: sudo ${STACK_DIR}/wire-arr-stack.sh)" ;;
      000) kv "Portainer Admin" "(sin respuesta en :9443)" ;;
      *)   kv "Portainer Admin" "${I_YELLOW}timeout/pendiente (HTTP ${port_code})${I_RESET} — corré: sudo ${STACK_DIR}/wire-arr-stack.sh" ;;
    esac

    if command -v jq >/dev/null 2>&1; then
      jf_wiz="$(curl -fsS --max-time 3 "http://${API_HOST}:8096/System/Info/Public" 2>/dev/null | jq -r '.StartupWizardCompleted // "err"' 2>/dev/null || printf 'err')"
      case "${jf_wiz}" in
        true)  kv "Jellyfin Wizard" "${I_GREEN}completado${I_RESET} (usuario: ${MEDIA_USER:-.env})" ;;
        false) kv "Jellyfin Wizard" "${I_YELLOW}pendiente${I_RESET} (corré: sudo ${STACK_DIR}/wire-arr-stack.sh)" ;;
        *)     kv "Jellyfin Wizard" "(sin respuesta en :8096)" ;;
      esac
    fi
  fi

  if command -v curl >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
    if [[ -n "${PROWLARR_KEY:-}" ]]; then
      local p_proxies p_apps p_idx
      p_proxies="$(curl -fsS --max-time 3 -H "X-Api-Key: ${PROWLARR_KEY}" "http://${API_HOST}:9696/api/v1/indexerproxy" 2>/dev/null | jq 'length' || printf 'err')"
      p_apps="$(curl -fsS --max-time 3 -H "X-Api-Key: ${PROWLARR_KEY}" "http://${API_HOST}:9696/api/v1/applications" 2>/dev/null | jq 'length' || printf 'err')"
      p_idx="$(curl -fsS --max-time 3 -H "X-Api-Key: ${PROWLARR_KEY}" "http://${API_HOST}:9696/api/v1/indexer" 2>/dev/null | jq 'length' || printf 'err')"
      kv "Prowlarr API" "proxies=${p_proxies} (Byparr) | apps=${p_apps} | trackers=${p_idx}"
    else
      kv "Prowlarr API" "(sin ApiKey legible)"
    fi

    _inspect_arr() {
      local name="$1" port="$2" ver="$3" key="$4"
      if [[ -z "${key}" ]]; then
        kv "${name} API" "(sin ApiKey legible)"
        return 0
      fi
      local dc rf_paths hl
      dc="$(curl -fsS --max-time 3 -H "X-Api-Key: ${key}" "http://${API_HOST}:${port}/api/${ver}/downloadclient" 2>/dev/null | jq 'length' || printf 'err')"
      rf_paths="$(curl -fsS --max-time 3 -H "X-Api-Key: ${key}" "http://${API_HOST}:${port}/api/${ver}/rootfolder" 2>/dev/null | jq -r 'map(.path) | join(", ")' || printf 'err')"
      hl="$(curl -fsS --max-time 3 -H "X-Api-Key: ${key}" "http://${API_HOST}:${port}/api/${ver}/config/mediamanagement" 2>/dev/null | jq -r '.copyUsingHardlinks' || printf 'err')"
      kv "${name} API" "clients=${dc} | hardlinks=${hl} | roots=${rf_paths:-ninguno}"
    }

    _inspect_arr "Sonarr" "8989" "v3" "${SONARR_KEY:-}"
    _inspect_arr "Radarr" "7878" "v3" "${RADARR_KEY:-}"
    _inspect_arr "Lidarr" "8686" "v1" "${LIDARR_KEY:-}"
  else
    kv "APIs *arr" "(requiere curl + jq para consulta viva)"
  fi

  # Timer de backups
  local timer_st next_run
  timer_st="$(unit_state media-config-backup.timer)"
  next_run="$(systemctl show -p NextElapseUSecRealtime --value media-config-backup.timer 2>/dev/null || true)"
  kv "Timer backups" "${timer_st}${next_run:+ (próximo: ${next_run})}"

  if [[ -r "${BACKUP_STATE}" ]]; then
    local last_utc last_size last_remote
    last_utc="$(read_env_var "${BACKUP_STATE}" "LAST_BACKUP_UTC" "n/a")"
    last_size="$(read_env_var "${BACKUP_STATE}" "SIZE" "n/a")"
    last_remote="$(read_env_var "${BACKUP_STATE}" "REMOTE_STATUS" "disabled")"
    kv "Último backup" "${last_utc} | tamaño=${last_size} | remote=${last_remote}"
  else
    kv "Último backup" "aún no ejecutado (probá: sudo systemctl start media-config-backup.service)"
  fi

  if [[ -r "${BACKUP_ENV}" ]]; then
    local rclone_remote
    rclone_remote="$(read_env_var "${BACKUP_ENV}" "RCLONE_REMOTE" "")"
    if [[ -n "${rclone_remote}" ]]; then
      kv "Google Drive (rclone)" "${I_GREEN}configurado${I_RESET} (${rclone_remote})"
    else
      kv "Google Drive (rclone)" "${I_YELLOW}pendiente${I_RESET} (editá RCLONE_REMOTE en ${BACKUP_ENV})"
    fi
  elif [[ -e "${BACKUP_ENV}" ]]; then
    kv "Google Drive (rclone)" "(ejecutá con sudo para inspeccionar ${BACKUP_ENV})"
  else
    kv "Google Drive (rclone)" "no configurado (${BACKUP_ENV} ausente)"
  fi
}

print_local_ai_section() {
  section_hdr "Local AI (murray-ask)"

  local ai_root ask_bin profile_file profile_label manifest bundle_id schema chunks ask_state llm_state
  ai_root="/srv/ai-kb"
  if [[ -r "${ENV_FILE}" ]]; then
    ai_root="$(read_env_var "${ENV_FILE}" "AI_ROOT" "/srv/ai-kb")"
  fi
  ask_bin="/usr/local/bin/murray-ask"
  if [[ -x "${ask_bin}" ]]; then
    ask_state="${I_GREEN}instalado${I_RESET} (${ask_bin})"
  else
    ask_state="${I_YELLOW}ausente${I_RESET} (correr modulo 07)"
  fi
  kv "murray-ask" "${ask_state}"

  profile_file="/run/murray-llm/active-profile"
  profile_label="idle (0 MB)"
  llm_state=""
  if [[ "${DOCKER_OK}" -eq 1 ]]; then
    llm_state="$(docker inspect -f '{{.State.Status}}' murray-llm 2>/dev/null || true)"
  fi
  if [[ "${llm_state}" == "running" ]]; then
    if [[ -r "${profile_file}" ]]; then
      profile_label="activo profile=$(tr -d '[:space:]' < "${profile_file}")"
    else
      profile_label="activo (profile desconocido)"
    fi
  fi
  kv "Dual-Profile" "${profile_label}"

  manifest="${ai_root}/db/manuals-manifest.json"
  if [[ -r "${manifest}" ]]; then
    bundle_id="$(awk -F'"' '/"bundle_id"/ {print $4; exit}' "${manifest}")"
    schema="$(awk -F'"' '/"schema_version"/ {print $4; exit}' "${manifest}")"
    chunks="$(awk -F'[:,]' '/"total_chunks"/ {gsub(/[^0-9]/,"",$2); print $2; exit}' "${manifest}")"
    kv "KB manifest" "bundle=${bundle_id:-?} schema=${schema:-?} chunks=${chunks:-?}"
  else
    kv "KB manifest" "${I_YELLOW}aun no sincronizado${I_RESET} (${manifest})"
  fi
}

print_quick_commands() {
  section_hdr "Comandos Rápidos"
  printf '  • Ver esta ficha sin contraseñas:  murray-info --no-secrets\n'
  printf '  • Auditoría completa read-only:    sudo %s/audit.sh\n' "${STACK_DIR}"
  printf '  • Re-cablear stack *arr:           sudo %s/wire-arr-stack.sh\n' "${STACK_DIR}"
  printf '  • Sincronizar perfiles Recyclarr:  cd %s && docker compose --profile tools run --rm recyclarr sync\n' "${STACK_DIR}"
  printf '  • Backup manual inmediato:         sudo systemctl start media-config-backup.service\n'
  printf '  • Preguntarle a Murray (Option A):  murray-ask -c fandango3,status \"tu pregunta\"\n'
  printf '\n'
}

main() {
  parse_args "$@"

  HOST_SHORT="$(hostname -s 2>/dev/null || hostname)"
  HOST_FQDN="$(hostname -f 2>/dev/null || hostname)"
  LAN_IP="$(detect_lan_ip)"
  if docker_can_talk; then
    DOCKER_OK=1
  else
    DOCKER_OK=0
  fi

  load_env_config

  printf '\n%s==============================================================================%s\n' "${I_MAGENTA}${I_BOLD}" "${I_RESET}"
  printf '%s  MURRAY INFO — Ficha Reconstruida en Vivo (%s)%s\n' "${I_CYAN}${I_BOLD}" "${HOST_FQDN}" "${I_RESET}"
  printf '%s  Solo lectura | %s%s\n' "${I_DIM}" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${I_RESET}"
  printf '%s==============================================================================%s\n' "${I_MAGENTA}${I_BOLD}" "${I_RESET}"

  print_host_section
  print_stack_config_section
  print_services_section
  print_credentials_section
  print_wiring_and_backups_section
  print_local_ai_section
  print_quick_commands
}

main "$@"
