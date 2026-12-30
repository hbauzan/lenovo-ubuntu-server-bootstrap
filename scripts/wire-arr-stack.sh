#!/usr/bin/env bash
# ==============================================================================
# scripts/wire-arr-stack.sh — Cableado automático e idempotente del stack *arr
# - Auto-inicializa Portainer CE (y lo reinicia si venció el timeout de 5 min)
# - Configura qBittorrent v5 (PBKDF2-HMAC-SHA512 + tuning libtorrent v2 HDD + categorías)
# - Conecta Prowlarr -> Byparr (tag cloudflare) + Sonarr/Radarr/Lidarr + trackers públicos (auto-limpia huérfanos)
# - Conecta Sonarr/Radarr/Lidarr -> root folders + hardlinks obligatorios + qBittorrent + Jellyfin Connect
# - Conecta Bazarr -> Sonarr/Radarr + perfil EN+ES + proveedores gratis sin cuenta
# - Genera secrets.yml de Recyclarr v8 y corre `recyclarr sync`
# - Aislamiento por etapa: un problema en un servicio no bloquea el resto del stack
# "El hueso de la pierna conectado al hueso de la cabeza... pero sin ciclos."
# ==============================================================================
set -euo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -f "${SCRIPT_DIR}/../lib/murray-ui.sh" ]]; then
  # shellcheck source=../lib/murray-ui.sh
  source "${SCRIPT_DIR}/../lib/murray-ui.sh"
elif [[ -f "${SCRIPT_DIR}/lib/murray-ui.sh" ]]; then
  # shellcheck source=/dev/null
  source "${SCRIPT_DIR}/lib/murray-ui.sh"
else
  log_info()  { printf '[INFO]  %s\n' "$*" >&2; }
  log_ok()    { printf '[OK]    %s\n' "$*" >&2; }
  log_warn()  { printf '[WARN]  %s\n' "$*" >&2; }
  log_error() { printf '[ERROR] %s\n' "$*" >&2; }
  die()       { log_error "$*"; exit 1; }
  read_env_var() {
    awk -F= -v k="$2" '$1==k {sub(/^[^=]*=/,""); gsub(/^["'\'']|["'\'']$/,""); v=$0} END{print (v==""?"'"${3:-}"'":v)}' "$1" 2>/dev/null
  }
fi

STACK_DIR="${STACK_DIR:-/opt/stacks/media}"
ENV_FILE="${STACK_DIR}/.env"
WAIT_TIMEOUT="${WAIT_TIMEOUT:-180}"

TMP_DIR=""
WIRE_ERRORS=0
API_LAST_CODE=""
API_LAST_BODY=""
JELLYFIN_API_KEY="${JELLYFIN_API_KEY:-}"

cleanup() {
  if [[ -n "${TMP_DIR}" && -d "${TMP_DIR}" ]]; then
    rm -rf "${TMP_DIR}"
  fi
}
trap cleanup EXIT

mark_warn() {
  WIRE_ERRORS=$(( WIRE_ERRORS + 1 ))
  log_warn "$@"
}

require_deps() {
  local bin
  for bin in curl jq docker; do
    if ! command -v "${bin}" >/dev/null 2>&1; then
      die "Falta dependencia requerida para el cableado: '${bin}'."
    fi
  done
  if [[ ! -f "${ENV_FILE}" ]]; then
    die "No existe ${ENV_FILE}. Ejecutá primero murrayplagaimortal.sh o copiá .env.example."
  fi
}

load_stack_env() {
  CONFIG_ROOT="$(read_env_var "${ENV_FILE}" "CONFIG_ROOT" "${STACK_DIR}/config")"
  MEDIA_ROOT="$(read_env_var "${ENV_FILE}" "MEDIA_ROOT" "/srv/media")"
  PUID="$(read_env_var "${ENV_FILE}" "PUID" "1000")"
  PGID="$(read_env_var "${ENV_FILE}" "PGID" "1000")"
  BIND_ADDR="$(read_env_var "${ENV_FILE}" "BIND_ADDR" "0.0.0.0")"
  MEDIA_USER="$(read_env_var "${ENV_FILE}" "MEDIA_USER" "murray")"
  MEDIA_PASS="$(read_env_var "${ENV_FILE}" "MEDIA_PASS" "")"

  if [[ -z "${MEDIA_PASS}" || "${MEDIA_PASS}" == "CHANGE_ME_STRONG_PASSWORD" ]]; then
    die "MEDIA_PASS no está definido o conserva el valor placeholder en ${ENV_FILE}."
  fi

  if [[ "${BIND_ADDR}" == "0.0.0.0" || -z "${BIND_ADDR}" ]]; then
    API_HOST="127.0.0.1"
  else
    API_HOST="${BIND_ADDR}"
  fi

  if declare -F render_samba_env >/dev/null 2>&1; then
    render_samba_env "${ENV_FILE}" "${CONFIG_ROOT}/samba/samba.env" "${PUID}" "${PGID}"
  fi
}

# Helper HTTP con captura de status code y body para diagnóstico real si falla una API
api_call() {
  local resp_file="${TMP_DIR}/api_resp.txt"
  local timeout="${API_TIMEOUT:-25}"
  : > "${resp_file}"
  API_LAST_CODE="$(curl -sS --max-time "${timeout}" -o "${resp_file}" -w '%{http_code}' "$@" 2>/dev/null || true)"
  API_LAST_CODE="${API_LAST_CODE:-000}"
  API_LAST_BODY="$(head -c 300 "${resp_file}" 2>/dev/null | tr '\n\r' '  ' || true)"
  [[ "${API_LAST_CODE}" =~ ^2[0-9][0-9]$ ]]
}

wait_for_http() {
  local name="$1"
  local url="$2"
  local timeout="${3:-${WAIT_TIMEOUT}}"
  local elapsed=0
  log_info "Esperando respuesta HTTP de ${name} (${url})..."
  while ! curl -fsSL --max-time 4 "${url}" >/dev/null 2>&1; do
    if [[ "${elapsed}" -ge "${timeout}" ]]; then
      mark_warn "Timeout (${timeout}s) esperando a ${name} en ${url}."
      return 1
    fi
    sleep 3
    elapsed=$(( elapsed + 3 ))
  done
  log_ok "${name} responde correctamente."
  return 0
}

wait_for_any_file() {
  local label="$1"
  local timeout="$2"
  shift 2
  local -a candidates=("$@")
  local elapsed=0 path
  while true; do
    for path in "${candidates[@]}"; do
      if [[ -s "${path}" ]]; then
        printf '%s\n' "${path}"
        return 0
      fi
    done
    if [[ "${elapsed}" -ge "${timeout}" ]]; then
      log_warn "Timeout (${timeout}s) esperando generación de ${label}."
      return 1
    fi
    sleep 2
    elapsed=$(( elapsed + 2 ))
  done
}

wait_for_byparr() {
  local elapsed=0
  log_info "Esperando warm-up de Byparr..."
  while true; do
    local status
    status="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' byparr 2>/dev/null || printf 'missing')"
    if [[ "${status}" == "healthy" ]]; then
      log_ok "Byparr está healthy."
      return 0
    fi
    if [[ "${elapsed}" -ge 90 ]]; then
      log_warn "Byparr sigue en estado '${status}' tras 90s; continuando sin abortar."
      return 0
    fi
    sleep 3
    elapsed=$(( elapsed + 3 ))
  done
}

extract_xml_apikey() {
  local xml_file="$1"
  [[ -r "${xml_file}" ]] || return 0
  sed -n 's:.*<ApiKey>\([^<]*\)</ApiKey>.*:\1:p' "${xml_file}" | head -n 1 | tr -d '[:space:]'
}

find_bazarr_config() {
  local p
  for p in \
    "${CONFIG_ROOT}/bazarr/config/config.yaml" \
    "${CONFIG_ROOT}/bazarr/config.yaml" \
    "${CONFIG_ROOT}/bazarr/config/config.ini" \
    "${CONFIG_ROOT}/bazarr/config.ini"; do
    if [[ -s "${p}" ]]; then
      printf '%s\n' "${p}"
      return 0
    fi
  done
  return 1
}

extract_bazarr_apikey() {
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

# ==============================================================================
# 0. Portainer CE — Auto-inicialización admin (con X-Setup-Token) + entorno local
# ==============================================================================
portainer_check_code() {
  local c
  c="$(curl -ksS --max-time 4 -o /dev/null -w '%{http_code}' "https://${API_HOST}:9443/api/users/admin/check" 2>/dev/null || true)"
  printf '%s' "${c:-000}"
}

portainer_extract_setup_token() {
  docker logs portainer 2>&1 | sed -nE \
    -e 's/.*setup_token=([A-Za-z0-9._+\/=-]+).*/\1/p' \
    -e 's/.*"setup_token"[[:space:]]*:[[:space:]]*"([A-Za-z0-9._+\/=-]+)".*/\1/p' \
    -e 's/.*[Xx]-[Ss]etup-[Tt]oken[[:space:]:=]+([A-Za-z0-9._+\/=-]{8,}).*/\1/p' \
    -e 's/.*[Ss]etup[[:space:]]+[Tt]oken[[:space:]:=]+([A-Za-z0-9._+\/=-]{8,}).*/\1/p' \
    | tail -n 1 | tr -d '\r'
}

portainer_init_admin() {
  local payload="$1"
  local token=""
  local tries=0
  while [[ "${tries}" -lt 6 ]]; do
    token="$(portainer_extract_setup_token || true)"
    [[ -n "${token}" ]] && break
    sleep 1
    tries=$(( tries + 1 ))
  done

  local -a extra_hdr=()
  if [[ -n "${token}" ]]; then
    extra_hdr=(-H "X-Setup-Token: ${token}")
  fi

  api_call -k -X POST -H "Content-Type: application/json" ${extra_hdr[@]+"${extra_hdr[@]}"} -d "${payload}" "https://${API_HOST}:9443/api/users/admin/init"
}

portainer_ensure_local_endpoint() {
  local auth_payload jwt endpoints_count
  auth_payload="$(jq -n --arg u "${MEDIA_USER}" --arg p "${MEDIA_PASS}" '{Username: $u, Password: $p}')"
  if ! api_call -k -X POST -H "Content-Type: application/json" -d "${auth_payload}" "https://${API_HOST}:9443/api/auth"; then
    return 0
  fi
  jwt="$(jq -r '.jwt // empty' "${TMP_DIR}/api_resp.txt" 2>/dev/null || true)"
  [[ -n "${jwt}" ]] || return 0

  endpoints_count="$(curl -ksS --max-time 8 -H "Authorization: Bearer ${jwt}" "https://${API_HOST}:9443/api/endpoints" 2>/dev/null | jq 'length' 2>/dev/null || printf '0')"
  if [[ "${endpoints_count}" =~ ^[0-9]+$ && "${endpoints_count}" -ge 1 ]]; then
    log_info "Portainer: entorno Docker local ya conectado."
    return 0
  fi

  if api_call -k -X POST -H "Authorization: Bearer ${jwt}" \
    -F "Name=local" \
    -F "EndpointCreationType=1" \
    "https://${API_HOST}:9443/api/endpoints"; then
    log_ok "Portainer: entorno Docker 'local' conectado automáticamente."
  fi
}

configure_portainer() {
  log_info "Verificando inicialización de Portainer CE (https://${API_HOST}:9443)..."
  local elapsed=0 code="000"
  while [[ "${elapsed}" -lt 45 ]]; do
    code="$(portainer_check_code)"
    if [[ "${code}" != "000" ]]; then
      break
    fi
    sleep 2
    elapsed=$(( elapsed + 2 ))
  done

  if [[ "${code}" == "204" ]]; then
    log_ok "Portainer ya tiene usuario administrador configurado."
    portainer_ensure_local_endpoint || true
    return 0
  fi

  if [[ "${code}" == "000" ]]; then
    mark_warn "Portainer no respondió en https://${API_HOST}:9443 tras 45s; omitiendo auto-init."
    return 0
  fi

  if [[ "${#MEDIA_PASS}" -lt 12 ]]; then
    mark_warn "MEDIA_PASS tiene menos de 12 caracteres (mínimo exigido por Portainer); configurá Portainer manualmente."
    return 0
  fi

  local payload
  payload="$(jq -n --arg u "${MEDIA_USER}" --arg p "${MEDIA_PASS}" '{Username: $u, Password: $p}')"

  # Intentar inicializar directamente si responde 404 (con X-Setup-Token de docker logs)
  if [[ "${code}" == "404" ]]; then
    if portainer_init_admin "${payload}"; then
      log_ok "Portainer inicializado automáticamente (usuario: ${MEDIA_USER}, contraseña de .env)."
      portainer_ensure_local_endpoint || true
      return 0
    fi
    log_warn "Portainer devolvió HTTP ${API_LAST_CODE} al inicializar (${API_LAST_BODY}); reiniciando contenedor para renovar ventana/token..."
  else
    log_warn "Portainer en estado HTTP ${code} (posible timeout de 5 min); reiniciando contenedor para inicializar admin..."
  fi

  # Reiniciar Portainer para resetear el timeout de seguridad y generar un nuevo setup_token
  (cd "${STACK_DIR}" && docker compose restart portainer >/dev/null 2>&1) || true
  elapsed=0
  code="000"
  while [[ "${elapsed}" -lt 45 ]]; do
    code="$(portainer_check_code)"
    if [[ "${code}" == "204" || "${code}" == "404" ]]; then
      break
    fi
    sleep 2
    elapsed=$(( elapsed + 2 ))
  done

  if [[ "${code}" == "204" ]]; then
    log_ok "Portainer ya tenía usuario administrador configurado."
    portainer_ensure_local_endpoint || true
    return 0
  fi

  if [[ "${code}" == "404" ]] && portainer_init_admin "${payload}"; then
    log_ok "Portainer reiniciado e inicializado automáticamente (usuario: ${MEDIA_USER}, contraseña de .env)."
    portainer_ensure_local_endpoint || true
    return 0
  fi

  mark_warn "No se pudo auto-inicializar Portainer (HTTP ${API_LAST_CODE:-${code}}: ${API_LAST_BODY:-sin detalle}); reinicialo y creá el admin en https://${API_HOST}:9443."
}

# ==============================================================================
# 0b. Samba SMB — Asegurar que el contenedor corre con el MEDIA_USER/MEDIA_PASS actual
# ==============================================================================
ensure_samba_synced() {
  if ! docker inspect samba >/dev/null 2>&1; then
    return 0
  fi
  if docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' samba 2>/dev/null \
    | grep -Fxq "ACCOUNT_${MEDIA_USER}=${MEDIA_PASS}"; then
    log_ok "Samba SMB sincronizado con usuario '${MEDIA_USER}'."
  else
    log_info "Actualizando contenedor Samba con credenciales de '${MEDIA_USER}'..."
    if (cd "${STACK_DIR}" && docker compose up -d --force-recreate samba >/dev/null 2>&1); then
      log_ok "Samba SMB recreado con usuario '${MEDIA_USER}' (Finder: smb://$(hostname -s).local/media)."
    else
      mark_warn "No se pudo recrear el contenedor Samba con las nuevas credenciales."
    fi
  fi
}

# ==============================================================================
# 0c. Jellyfin — Auto-completado del wizard inicial + bibliotecas Películas/Series/Música
# ==============================================================================
configure_jellyfin() {
  local jf_url="http://${API_HOST}:8096"
  local auth_client='MediaBrowser Client="MurrayBootstrap", Device="Server", DeviceId="murray-bootstrap", Version="2.0"'

  log_info "Verificando wizard inicial y bibliotecas de Jellyfin (${jf_url})..."
  local elapsed=0 pub_json=""
  while [[ "${elapsed}" -lt 60 ]]; do
    if pub_json="$(curl -fsS --max-time 4 "${jf_url}/System/Info/Public" 2>/dev/null)"; then
      break
    fi
    sleep 3
    elapsed=$(( elapsed + 3 ))
  done

  if [[ -z "${pub_json}" ]]; then
    mark_warn "Jellyfin no respondió en ${jf_url}/System/Info/Public tras 60s; omitiendo auto-wizard."
    return 0
  fi

  local wizard_done
  wizard_done="$(printf '%s' "${pub_json}" | jq -r '.StartupWizardCompleted // false' 2>/dev/null || printf 'false')"

  if [[ "${wizard_done}" != "true" ]]; then
    log_info "Completando wizard inicial de Jellyfin (usuario: ${MEDIA_USER})..."
    local cfg_payload user_payload
    cfg_payload='{"UICulture":"es","MetadataCountryCode":"UY","PreferredMetadataLanguage":"es"}'
    user_payload="$(jq -n --arg u "${MEDIA_USER}" --arg p "${MEDIA_PASS}" '{Name: $u, Password: $p}')"

    api_call -X POST -H "Content-Type: application/json" -d "${cfg_payload}" "${jf_url}/Startup/Configuration" \
      || log_warn "Jellyfin /Startup/Configuration devolvió HTTP ${API_LAST_CODE}: ${API_LAST_BODY}"

    # Jellyfin requiere un GET previo a /Startup/User en algunas versiones para inicializar el usuario draft
    curl -fsS --max-time 8 "${jf_url}/Startup/User" >/dev/null 2>&1 || true

    if ! api_call -X POST -H "Content-Type: application/json" -d "${user_payload}" "${jf_url}/Startup/User"; then
      mark_warn "Jellyfin rechazó crear el usuario '${MEDIA_USER}' en /Startup/User (HTTP ${API_LAST_CODE}: ${API_LAST_BODY})."
      return 0
    fi

    api_call -X POST -H "Content-Type: application/json" \
      -d '{"EnableRemoteAccess":true,"EnableAutomaticPortMapping":false}' \
      "${jf_url}/Startup/RemoteAccess" || true

    if api_call -X POST "${jf_url}/Startup/Complete"; then
      log_ok "Wizard de Jellyfin completado automáticamente (usuario: ${MEDIA_USER})."
    else
      mark_warn "Jellyfin /Startup/Complete devolvió HTTP ${API_LAST_CODE}: ${API_LAST_BODY}"
      return 0
    fi
    sleep 2
  else
    log_info "Jellyfin ya había completado el wizard inicial."
  fi

  # Autenticar para crear automáticamente las 3 bibliotecas y la API key de Connect si no existen
  local jf_user="${JELLYFIN_USER:-${MEDIA_USER}}"
  local jf_pass="${JELLYFIN_PASS:-${MEDIA_PASS}}"
  local login_payload token
  login_payload="$(jq -n --arg u "${jf_user}" --arg p "${jf_pass}" '{Username: $u, Pw: $p}')"
  if ! api_call -X POST \
    -H "Content-Type: application/json" \
    -H "Authorization: ${auth_client}" \
    -d "${login_payload}" \
    "${jf_url}/Users/AuthenticateByName"; then
    log_info "Jellyfin ya tenía otro usuario/clave previo; bibliotecas no modificadas automáticamente (usá JELLYFIN_PASS o JELLYFIN_API_KEY para cablear Connect)."
    return 0
  fi

  token="$(jq -r '.AccessToken // empty' "${TMP_DIR}/api_resp.txt" 2>/dev/null || true)"
  [[ -n "${token}" ]] || return 0

  local existing_libs
  existing_libs="$(curl -fsS --max-time 10 -H "Authorization: ${auth_client}, Token=\"${token}\"" "${jf_url}/Library/VirtualFolders" 2>/dev/null || printf '[]')"

  _ensure_jf_library() {
    local lib_label="$1"
    local lib_url_name="$2"
    local col_type="$3"
    local lib_path="$4"

    if printf '%s' "${existing_libs}" | jq -e --arg p "${lib_path}" '.[] | select((.Locations // []) | index($p))' >/dev/null 2>&1; then
      log_info "Jellyfin: biblioteca '${lib_label}' (${lib_path}) ya existe."
      return 0
    fi

    if api_call -X POST \
      -H "Content-Type: application/json" \
      -H "Authorization: ${auth_client}, Token=\"${token}\"" \
      -d '{"LibraryOptions":{}}' \
      "${jf_url}/Library/VirtualFolders?name=${lib_url_name}&collectionType=${col_type}&paths=${lib_path}&refreshLibrary=false"; then
      log_ok "Jellyfin: biblioteca creada '${lib_label}' -> ${lib_path}"
    else
      log_warn "Jellyfin: no se pudo crear biblioteca '${lib_label}' (HTTP ${API_LAST_CODE}: ${API_LAST_BODY})."
    fi
  }

  _ensure_jf_library "Películas" "Pel%C3%ADculas" "movies"  "/data/library/movies"
  _ensure_jf_library "Series"    "Series"         "tvshows" "/data/library/tv"
  _ensure_jf_library "Música"    "M%C3%BAsica"    "music"   "/data/library/music"

  # Obtener o crear API key dedicada 'MurrayArr' para Connect (Sonarr/Radarr/Lidarr -> Jellyfin)
  local jf_keys
  jf_keys="$(curl -fsS --max-time 10 -H "Authorization: ${auth_client}, Token=\"${token}\"" "${jf_url}/Auth/Keys" 2>/dev/null || printf '{}')"
  JELLYFIN_API_KEY="$(printf '%s' "${jf_keys}" | jq -r '[.Items[]? | select(.AppName == "MurrayArr") | .AccessToken] | first // empty' 2>/dev/null || true)"
  if [[ -z "${JELLYFIN_API_KEY}" ]]; then
    if api_call -X POST -H "Authorization: ${auth_client}, Token=\"${token}\"" "${jf_url}/Auth/Keys?app=MurrayArr"; then
      jf_keys="$(curl -fsS --max-time 10 -H "Authorization: ${auth_client}, Token=\"${token}\"" "${jf_url}/Auth/Keys" 2>/dev/null || printf '{}')"
      JELLYFIN_API_KEY="$(printf '%s' "${jf_keys}" | jq -r '[.Items[]? | select(.AppName == "MurrayArr") | .AccessToken] | first // empty' 2>/dev/null || true)"
      if [[ -n "${JELLYFIN_API_KEY}" ]]; then
        log_ok "Jellyfin: API key 'MurrayArr' creada para refresh instantáneo desde *arr."
      fi
    else
      log_warn "Jellyfin: no se pudo crear API key 'MurrayArr' (HTTP ${API_LAST_CODE}: ${API_LAST_BODY})."
    fi
  else
    log_info "Jellyfin: API key 'MurrayArr' ya existe."
  fi
}

# ==============================================================================
# 0d. Autenticación única Forms en *arr (Prowlarr, Sonarr, Radarr, Lidarr)
# ==============================================================================
configure_arr_auth() {
  local app_name="$1"
  local port="$2"
  local api_ver="$3"
  local api_key="$4"

  [[ -n "${api_key}" ]] || return 0

  local base_url="http://${API_HOST}:${port}/api/${api_ver}"
  local -a auth_hdr=(-H "X-Api-Key: ${api_key}" -H "Content-Type: application/json")

  local host_json
  if ! host_json="$(curl -fsS --max-time 10 "${auth_hdr[@]}" "${base_url}/config/host" 2>/dev/null)"; then
    mark_warn "${app_name}: no se pudo consultar /config/host para configurar autenticación."
    return 1
  fi

  local cur_method cur_user host_id
  cur_method="$(printf '%s' "${host_json}" | jq -r '.authenticationMethod // "" | ascii_downcase')"
  cur_user="$(printf '%s' "${host_json}" | jq -r '.username // ""')"
  host_id="$(printf '%s' "${host_json}" | jq -r '.id // 1')"

  if [[ "${cur_method}" == "forms" && "${cur_user}" == "${MEDIA_USER}" && "${FORCE_UPDATE_CREDENTIALS:-0}" != "1" ]]; then
    log_info "${app_name}: autenticación Forms ya configurada para '${MEDIA_USER}'."
    return 0
  fi

  local updated_host
  updated_host="$(printf '%s' "${host_json}" | jq \
    --arg user "${MEDIA_USER}" \
    --arg pass "${MEDIA_PASS}" '
    .authenticationMethod = "forms"
    | .authenticationRequired = "enabled"
    | .username = $user
    | .password = $pass
    | .passwordConfirmation = $pass
  ')"

  if api_call -X PUT "${auth_hdr[@]}" -d "${updated_host}" "${base_url}/config/host/${host_id}" \
    || api_call -X PUT "${auth_hdr[@]}" -d "${updated_host}" "${base_url}/config/host"; then
    log_ok "${app_name}: login configurado automáticamente (Forms, usuario: ${MEDIA_USER})."
  else
    mark_warn "${app_name}: fallo al configurar autenticación (HTTP ${API_LAST_CODE}: ${API_LAST_BODY})."
  fi
}

# ==============================================================================
# 1. qBittorrent v5 — API oficial /api/v2/app/setPreferences (via temp password)
# ==============================================================================
QBIT_LAST_CODE=""
QBIT_LAST_BODY=""

qbit_login_as() {
  local user="$1"
  local pass="$2"
  local cookie_jar="$3"
  local resp_file="${TMP_DIR}/qbit_login.txt"
  : > "${resp_file}"
  rm -f "${cookie_jar}"
  QBIT_LAST_CODE="$(curl -sS --max-time 6 -o "${resp_file}" -w '%{http_code}' \
    -c "${cookie_jar}" \
    -H "Referer: http://${API_HOST}:8080" \
    -H "Origin: http://${API_HOST}:8080" \
    --data-urlencode "username=${user}" \
    --data-urlencode "password=${pass}" \
    "http://${API_HOST}:8080/api/v2/auth/login" 2>/dev/null || true)"
  QBIT_LAST_CODE="${QBIT_LAST_CODE:-000}"
  QBIT_LAST_BODY="$(tr -d '\r\n' < "${resp_file}" 2>/dev/null || true)"
  # qBittorrent >= 5.2 devuelve HTTP 204 No Content (+ cookie SID); <= 5.1 devuelve HTTP 200 "Ok."
  if [[ "${QBIT_LAST_CODE}" == "204" ]] && grep -q 'SID' "${cookie_jar}" 2>/dev/null; then
    return 0
  fi
  if [[ "${QBIT_LAST_CODE}" == "200" && "${QBIT_LAST_BODY}" == "Ok." ]]; then
    return 0
  fi
  return 1
}

qbit_extract_temp_pass() {
  docker logs qbittorrent 2>&1 | sed -nE \
    's/.*temporary password is provided for this session:[[:space:]]*([^[:space:]\r]+).*/\1/p' \
    | tail -n 1 | tr -d '\r'
}

qbit_reset_password_for_temp_boot() {
  local qbit_conf="$1"
  log_info "Reseteando credenciales WebUI en ${qbit_conf} para generar contraseña temporal limpia..."
  (cd "${STACK_DIR}" && docker compose stop qbittorrent >/dev/null)

  local tmp_conf
  tmp_conf="$(mktemp "${TMP_DIR}/qbit.XXXXXX")"
  awk '
    /^\[.*\]$/ { in_webui = ($0 == "[WebUI]"); print; next }
    /^WebUI\\Password_PBKDF2=/ { next }
    /^WebUI\\Password_ha1=/    { next }
    /^WebUI\\Username=/        { next }
    in_webui && /^(Password_PBKDF2|Password_ha1|Username)=/ { next }
    { print }
  ' "${qbit_conf}" > "${tmp_conf}"
  mv "${tmp_conf}" "${qbit_conf}"
  chown "${PUID}:${PGID}" "${qbit_conf}" 2>/dev/null || true
  chmod 0640 "${qbit_conf}" 2>/dev/null || true

  (cd "${STACK_DIR}" && docker compose start qbittorrent >/dev/null)
  wait_for_http "qBittorrent" "http://${API_HOST}:8080/" 90 || return 1
}

configure_qbittorrent() {
  log_info "Configurando qBittorrent v5 (credenciales '${MEDIA_USER}', tuning libtorrent v2 HDD y categorías)..."
  wait_for_http "qBittorrent" "http://${API_HOST}:8080/" 90 || return 1

  local qbit_conf=""
  if ! qbit_conf="$(wait_for_any_file "qBittorrent.conf" 90 \
    "${CONFIG_ROOT}/qbittorrent/qBittorrent/qBittorrent.conf" \
    "${CONFIG_ROOT}/qbittorrent/config/qBittorrent.conf")"; then
    WIRE_ERRORS=$(( WIRE_ERRORS + 1 ))
    return 1
  fi

  local cookie_jar="${TMP_DIR}/qbit.cookies"
  local authed_as_target=0
  local authed_session=0

  # 1. Probar login directo con las credenciales finales de .env
  if qbit_login_as "${MEDIA_USER}" "${MEDIA_PASS}" "${cookie_jar}"; then
    authed_as_target=1
    authed_session=1
    log_ok "qBittorrent: login verificado como '${MEDIA_USER}'."
  else
    # 2. Probar con la contraseña temporal impresa en docker logs qbittorrent
    local temp_pass=""
    temp_pass="$(qbit_extract_temp_pass || true)"
    if [[ -n "${temp_pass}" ]] && qbit_login_as "admin" "${temp_pass}" "${cookie_jar}"; then
      authed_session=1
      log_info "qBittorrent: autenticado con contraseña temporal de primer arranque."
    else
      # 3. Reset limpio de Password_PBKDF2/Username en qBittorrent.conf + restart para obtener temp pass nueva
      local prev_temp="${temp_pass}"
      qbit_reset_password_for_temp_boot "${qbit_conf}" || return 1

      local waited=0
      while [[ "${waited}" -lt 30 ]]; do
        temp_pass="$(qbit_extract_temp_pass || true)"
        if [[ -n "${temp_pass}" && ( "${temp_pass}" != "${prev_temp}" || -z "${prev_temp}" ) ]]; then
          if qbit_login_as "admin" "${temp_pass}" "${cookie_jar}"; then
            authed_session=1
            log_info "qBittorrent: autenticado con contraseña temporal fresca tras reset."
            break
          fi
        fi
        sleep 2
        waited=$(( waited + 2 ))
      done
    fi
  fi

  if [[ "${authed_session}" -ne 1 ]]; then
    mark_warn "No se pudo autenticar contra qBittorrent WebUI (HTTP ${QBIT_LAST_CODE}: ${QBIT_LAST_BODY:-sin detalle})."
    return 1
  fi

  # 4. Aplicar preferencias oficiales vía /api/v2/app/setPreferences
  #    (qBittorrent hashea web_ui_password en su formato nativo PBKDF2-HMAC-SHA512)
  local prefs_json
  if [[ "${authed_as_target}" -eq 1 && "${FORCE_UPDATE_CREDENTIALS:-0}" != "1" ]]; then
    prefs_json="$(jq -n '{
      save_path: "/data/torrents",
      temp_path_enabled: false,
      auto_tmm_enabled: true,
      category_changed_tmm_enabled: true,
      save_path_changed_tmm_enabled: true,
      disk_io_type: 2,
      disk_io_read_mode: 1,
      disk_io_write_mode: 1,
      async_io_threads: 4,
      file_pool_size: 40,
      max_active_downloads: 3,
      memory_working_set_limit: 2048,
      web_ui_host_header_validation_enabled: false,
      web_ui_domain_list: "*",
      alternative_webui_enabled: false
    }')"
  else
    prefs_json="$(jq -n --arg u "${MEDIA_USER}" --arg p "${MEDIA_PASS}" '{
      save_path: "/data/torrents",
      temp_path_enabled: false,
      auto_tmm_enabled: true,
      category_changed_tmm_enabled: true,
      save_path_changed_tmm_enabled: true,
      disk_io_type: 2,
      disk_io_read_mode: 1,
      disk_io_write_mode: 1,
      async_io_threads: 4,
      file_pool_size: 40,
      max_active_downloads: 3,
      memory_working_set_limit: 2048,
      web_ui_host_header_validation_enabled: false,
      web_ui_domain_list: "*",
      alternative_webui_enabled: false,
      web_ui_username: $u,
      web_ui_password: $p
    }')"
  fi

  if api_call -X POST -b "${cookie_jar}" \
    -H "Referer: http://${API_HOST}:8080" \
    -H "Origin: http://${API_HOST}:8080" \
    --data-urlencode "json=${prefs_json}" \
    "http://${API_HOST}:8080/api/v2/app/setPreferences"; then
    log_ok "qBittorrent: preferencias HDD + credenciales '${MEDIA_USER}' aplicadas vía API oficial."
  else
    mark_warn "qBittorrent rechazó /api/v2/app/setPreferences (HTTP ${API_LAST_CODE}: ${API_LAST_BODY})."
    return 1
  fi

  # Re-autenticar con el usuario/contraseña definitivos para confirmar 100% que funciona
  if [[ "${authed_as_target}" -eq 0 || "${FORCE_UPDATE_CREDENTIALS:-0}" == "1" ]]; then
    local tries=0 logged=0
    while [[ "${tries}" -lt 8 ]]; do
      if qbit_login_as "${MEDIA_USER}" "${MEDIA_PASS}" "${cookie_jar}"; then
        logged=1
        break
      fi
      sleep 1
      tries=$(( tries + 1 ))
    done
    if [[ "${logged}" -ne 1 ]]; then
      mark_warn "qBittorrent aplicó preferencias pero falló re-login como '${MEDIA_USER}' (HTTP ${QBIT_LAST_CODE}: ${QBIT_LAST_BODY})."
      return 1
    fi
    log_ok "qBittorrent: login definitivo confirmado como '${MEDIA_USER}'."
  fi

  local existing_cats
  existing_cats="$(curl -fsS -b "${cookie_jar}" \
    -H "Referer: http://${API_HOST}:8080" \
    "http://${API_HOST}:8080/api/v2/torrents/categories" 2>/dev/null || printf '{}')"

  local cat_name
  for cat_name in movies tv music; do
    if printf '%s' "${existing_cats}" | jq -e --arg c "${cat_name}" 'has($c)' >/dev/null 2>&1; then
      log_info "Categoría qBittorrent '${cat_name}' ya existe."
    else
      if api_call -b "${cookie_jar}" \
        -H "Referer: http://${API_HOST}:8080" \
        -H "Origin: http://${API_HOST}:8080" \
        --data-urlencode "category=${cat_name}" \
        --data-urlencode "savePath=/data/torrents/${cat_name}" \
        "http://${API_HOST}:8080/api/v2/torrents/createCategory"; then
        log_ok "Categoría qBittorrent creada: ${cat_name} -> /data/torrents/${cat_name}"
      else
        mark_warn "Fallo creando categoría qBittorrent '${cat_name}' (HTTP ${API_LAST_CODE}: ${API_LAST_BODY})."
      fi
    fi
  done
  return 0
}

# ==============================================================================
# 2. Prowlarr — Tag cloudflare, Byparr, *arr apps (via /schema) y trackers públicos
# ==============================================================================
wire_prowlarr() {
  if [[ -z "${PROWLARR_KEY:-}" ]]; then
    mark_warn "Sin API key de Prowlarr; omitiendo cableado de Prowlarr."
    return 1
  fi

  local prowlarr_url="http://${API_HOST}:9696/api/v1"
  local -a auth_hdr=(-H "X-Api-Key: ${PROWLARR_KEY}" -H "Content-Type: application/json")

  log_info "Cableando Prowlarr (tag cloudflare, Byparr, *arr apps y trackers públicos)..."

  # 1. Tag 'cloudflare'
  local cf_tag_id
  cf_tag_id="$(curl -fsS --max-time 10 "${auth_hdr[@]}" "${prowlarr_url}/tag" 2>/dev/null | jq -r '.[] | select(.label == "cloudflare") | .id' | head -n 1 || true)"
  if [[ -z "${cf_tag_id}" ]]; then
    if api_call -X POST "${auth_hdr[@]}" -d '{"label":"cloudflare"}' "${prowlarr_url}/tag"; then
      cf_tag_id="$(jq -r '.id // empty' "${TMP_DIR}/api_resp.txt" 2>/dev/null || true)"
      log_ok "Prowlarr: tag 'cloudflare' creado (id=${cf_tag_id})."
    else
      mark_warn "Prowlarr: no se pudo crear tag 'cloudflare' (HTTP ${API_LAST_CODE}: ${API_LAST_BODY})."
      cf_tag_id=""
    fi
  else
    log_info "Prowlarr: tag 'cloudflare' ya existe (id=${cf_tag_id})."
  fi

  # 2. Proxy Byparr (protocolo FlareSolverr clonado desde /indexerproxy/schema)
  local existing_proxies
  existing_proxies="$(curl -fsS --max-time 10 "${auth_hdr[@]}" "${prowlarr_url}/indexerproxy" 2>/dev/null || printf '[]')"
  if printf '%s' "${existing_proxies}" | jq -e '.[] | select(.implementation == "FlareSolverr")' >/dev/null 2>&1; then
    log_info "Prowlarr: proxy FlareSolverr/Byparr ya registrado."
  else
    local proxy_schema proxy_payload tags_arr="[]"
    [[ -n "${cf_tag_id}" ]] && tags_arr="[${cf_tag_id}]"
    proxy_schema="$(curl -fsS --max-time 10 "${auth_hdr[@]}" "${prowlarr_url}/indexerproxy/schema" 2>/dev/null || printf '[]')"
    proxy_payload="$(printf '%s' "${proxy_schema}" | jq --argjson tags "${tags_arr}" '
      [ .[] | select(.implementation == "FlareSolverr") ] | first // empty
      | .name = "Byparr"
      | .tags = $tags
      | .fields |= map(
          if .name == "host" then .value = "http://byparr:8191/"
          elif .name == "requestTimeout" then .value = 60
          else .
          end
        )
    ' 2>/dev/null || true)"

    if [[ -z "${proxy_payload}" ]]; then
      proxy_payload="$(jq -n --argjson tags "${tags_arr}" '{
        name: "Byparr",
        implementation: "FlareSolverr",
        configContract: "FlareSolverrSettings",
        tags: $tags,
        fields: [
          { name: "host", value: "http://byparr:8191/" },
          { name: "requestTimeout", value: 60 }
        ]
      }')"
    fi

    if api_call -X POST "${auth_hdr[@]}" -d "${proxy_payload}" "${prowlarr_url}/indexerproxy"; then
      log_ok "Prowlarr -> Byparr registrado y verificado (http://byparr:8191, tag cloudflare)."
    elif api_call -X POST "${auth_hdr[@]}" -d "${proxy_payload}" "${prowlarr_url}/indexerproxy?forceSave=true"; then
      log_warn "Prowlarr -> Byparr guardado con forceSave (Byparr podría estar terminando warm-up)."
    else
      mark_warn "No se pudo registrar Byparr en Prowlarr (HTTP ${API_LAST_CODE}: ${API_LAST_BODY})."
    fi
  fi

  # 3. Aplicaciones *arr (fullSync, clonadas desde /applications/schema)
  local existing_apps apps_schema
  existing_apps="$(curl -fsS --max-time 10 "${auth_hdr[@]}" "${prowlarr_url}/applications" 2>/dev/null || printf '[]')"
  apps_schema="$(curl -fsS --max-time 10 "${auth_hdr[@]}" "${prowlarr_url}/applications/schema" 2>/dev/null || printf '[]')"

  register_prowlarr_app() {
    local app_name="$1"
    local base_url="$2"
    local app_key="$3"
    local cats_json="$4"

    if [[ -z "${app_key}" ]]; then
      mark_warn "Prowlarr -> ${app_name} omitido (no se leyó API key de ${app_name})."
      return 0
    fi

    if printf '%s' "${existing_apps}" | jq -e --arg impl "${app_name}" '.[] | select(.implementation == $impl)' >/dev/null 2>&1; then
      log_info "Prowlarr -> ${app_name} ya conectado."
      return 0
    fi

    local payload
    payload="$(printf '%s' "${apps_schema}" | jq \
      --arg impl "${app_name}" \
      --arg base "${base_url}" \
      --arg key "${app_key}" \
      --argjson cats "${cats_json}" '
      [ .[] | select(.implementation == $impl) ] | first // empty
      | .name = $impl
      | .syncLevel = "fullSync"
      | .tags = []
      | .fields |= map(
          if .name == "prowlarrUrl" then .value = "http://prowlarr:9696"
          elif .name == "baseUrl" then .value = $base
          elif .name == "apiKey" then .value = $key
          elif .name == "syncCategories" then .value = $cats
          else .
          end
        )
    ' 2>/dev/null || true)"

    if [[ -z "${payload}" ]]; then
      payload="$(jq -n \
        --arg name "${app_name}" \
        --arg contract "${app_name}Settings" \
        --arg base "${base_url}" \
        --arg key "${app_key}" \
        --argjson cats "${cats_json}" '{
          name: $name,
          implementation: $name,
          configContract: $contract,
          syncLevel: "fullSync",
          tags: [],
          fields: [
            { name: "prowlarrUrl", value: "http://prowlarr:9696" },
            { name: "baseUrl", value: $base },
            { name: "apiKey", value: $key },
            { name: "syncCategories", value: $cats }
          ]
        }')"
    fi

    if api_call -X POST "${auth_hdr[@]}" -d "${payload}" "${prowlarr_url}/applications"; then
      log_ok "Prowlarr -> ${app_name} conectado (fullSync)."
    else
      mark_warn "Fallo al conectar Prowlarr -> ${app_name} (HTTP ${API_LAST_CODE}: ${API_LAST_BODY})."
    fi
  }

  register_prowlarr_app "Sonarr" "http://sonarr:8989" "${SONARR_KEY:-}" "[5000,5010,5020,5030,5040,5045,5050,5070]"
  register_prowlarr_app "Radarr" "http://radarr:7878" "${RADARR_KEY:-}" "[2000,2010,2020,2030,2040,2045,2050,2060,2070,2080]"
  register_prowlarr_app "Lidarr" "http://lidarr:8686" "${LIDARR_KEY:-}" "[3000,3010,3020,3030,3040,3050,3060]"

  # 4. Trackers públicos sin cuenta desde /api/v1/indexer/schema
  log_info "Consultando /api/v1/indexer/schema para provisionar trackers públicos sin cuenta..."
  local schema_file="${TMP_DIR}/prowlarr_schema.json"
  local existing_idx_file="${TMP_DIR}/prowlarr_indexers.json"
  if ! curl -fsS --max-time 25 "${auth_hdr[@]}" "${prowlarr_url}/indexer/schema" -o "${schema_file}"; then
    mark_warn "No se pudo consultar /api/v1/indexer/schema en Prowlarr."
    return 1
  fi
  curl -fsS --max-time 15 "${auth_hdr[@]}" "${prowlarr_url}/indexer" -o "${existing_idx_file}" 2>/dev/null || printf '[]' > "${existing_idx_file}"

  # 4a. Auto-limpieza de indexers huérfanos cuya definición ya no existe en el schema (ej. EZTV en Prowlarr v3.2+)
  local schema_count
  schema_count="$(jq 'if type == "array" then length else 0 end' "${schema_file}" 2>/dev/null || printf '0')"
  if [[ "${schema_count}" -ge 20 ]]; then
    local orphan_id orphan_name orphan_def removed_orphans=0
    while IFS=$'\t' read -r orphan_id orphan_name orphan_def; do
      [[ -n "${orphan_id}" ]] || continue
      if api_call -X DELETE "${auth_hdr[@]}" "${prowlarr_url}/indexer/${orphan_id}"; then
        log_ok "Prowlarr: indexer huérfano sin definición eliminado (${orphan_name} [${orphan_def}], id=${orphan_id})."
        removed_orphans=$(( removed_orphans + 1 ))
      else
        log_warn "Prowlarr: no se pudo eliminar indexer huérfano '${orphan_name}' (HTTP ${API_LAST_CODE}: ${API_LAST_BODY})."
      fi
    done < <(jq -r --slurpfile sch "${schema_file}" '
      ($sch[0] | map((.definitionName // "") | ascii_downcase) | map(select(. != "")) | unique) as $valid
      | .[]
      | select(((.definitionName // "") != "") and (((.definitionName | ascii_downcase) as $d | ($valid | index($d))) == null))
      | [(.id | tostring), (.name // "unknown"), (.definitionName // "")] | @tsv
    ' "${existing_idx_file}" 2>/dev/null || true)

    if [[ "${removed_orphans}" -gt 0 ]]; then
      curl -fsS --max-time 15 "${auth_hdr[@]}" "${prowlarr_url}/indexer" -o "${existing_idx_file}" 2>/dev/null || printf '[]' > "${existing_idx_file}"
    fi
  fi

  # Formato: "<definition_o_nombre_lowercase>:<usa_cloudflare 0|1>"
  # Trackers públicos sin cuenta validados en Prowlarr v3.2+ (tag cloudflare solo donde CF bloquea)
  local -a curated_trackers=(
    "1337x:1"
    "yts:0"
    "thepiratebay:0"
    "knaben:0"
    "limetorrents:1"
    "nyaasi:0"
    "uindex:1"
    "extratorrent-st:1"
    "torrentdownload:0"
    "torrentdownloads:1"
  )

  local entry def_id use_cf candidate_json tracker_name tag_arg="${cf_tag_id:-0}" added_trackers=0
  for entry in "${curated_trackers[@]}"; do
    def_id="${entry%%:*}"
    use_cf="${entry#*:}"

    local existing_one
    existing_one="$(jq -c --arg d "${def_id}" '
      [ .[] | select(((.definitionName // "") | ascii_downcase) == $d or ((.name // "") | ascii_downcase | gsub("[^a-z0-9]"; "")) == $d) ] | first // empty
    ' "${existing_idx_file}" 2>/dev/null || true)"
    if [[ -n "${existing_one}" ]]; then
      if [[ "${use_cf}" -eq 1 && "${tag_arg}" -gt 0 ]] && ! printf '%s' "${existing_one}" | jq -e --argjson tag "${tag_arg}" '(.tags // []) | index($tag) != null' >/dev/null 2>&1; then
        local upd_id upd_name upd_payload
        upd_id="$(printf '%s' "${existing_one}" | jq -r '.id')"
        upd_name="$(printf '%s' "${existing_one}" | jq -r '.name')"
        upd_payload="$(printf '%s' "${existing_one}" | jq --argjson tag "${tag_arg}" '.tags = (((.tags // []) + [$tag]) | unique)')"
        if API_TIMEOUT=75 api_call -X PUT "${auth_hdr[@]}" -d "${upd_payload}" "${prowlarr_url}/indexer/${upd_id}"; then
          log_ok "Tracker '${upd_name}' actualizado con [tag:cloudflare] y testeado OK."
        elif API_TIMEOUT=30 api_call -X PUT "${auth_hdr[@]}" -d "${upd_payload}" "${prowlarr_url}/indexer/${upd_id}?forceSave=true"; then
          log_warn "Tracker '${upd_name}' actualizado con [tag:cloudflare] vía forceSave (test live lento/bloqueado)."
        else
          log_warn "No se pudo actualizar tag cloudflare en '${upd_name}' (HTTP ${API_LAST_CODE}: ${API_LAST_BODY})."
        fi
      else
        log_info "Tracker público '${def_id}' ya configurado en Prowlarr."
      fi
      continue
    fi

    candidate_json="$(jq --arg d "${def_id}" --argjson cf "${use_cf}" --argjson tag "${tag_arg}" '
      [ .[] | select(
          (.privacy // "" | ascii_downcase) == "public" and
          (
            ((.definitionName // "") | ascii_downcase) == $d or
            ((.name // "") | ascii_downcase | gsub("[^a-z0-9]"; "")) == $d
          )
        ) ] | first // empty
      | .enable = true
      | .appProfileId = 1
      | .priority = 25
      | .tags = (if ($cf == 1 and $tag > 0) then [$tag] else [] end)
    ' "${schema_file}")"

    if [[ -z "${candidate_json}" ]]; then
      log_warn "Tracker '${def_id}' no encontrado en el schema actual de Prowlarr (omitido)."
      continue
    fi

    tracker_name="$(printf '%s' "${candidate_json}" | jq -r '.name')"
    if API_TIMEOUT=75 api_call -X POST "${auth_hdr[@]}" -d "${candidate_json}" "${prowlarr_url}/indexer"; then
      log_ok "Tracker público agregado y testeado OK: ${tracker_name}$([[ "${use_cf}" -eq 1 ]] && printf ' [tag:cloudflare]')"
      added_trackers=$(( added_trackers + 1 ))
    elif API_TIMEOUT=30 api_call -X POST "${auth_hdr[@]}" -d "${candidate_json}" "${prowlarr_url}/indexer?forceSave=true"; then
      log_warn "Tracker '${tracker_name}' falló el test live (bloqueo/timeout temporal), guardado con forceSave."
      added_trackers=$(( added_trackers + 1 ))
    else
      log_warn "No se pudo agregar el tracker '${tracker_name}' (HTTP ${API_LAST_CODE}: ${API_LAST_BODY}); omitido sin abortar."
    fi
  done

  # Pausa breve tras altas nuevas para evitar ráfagas 429 al sincronizar Sonarr/Radarr/Lidarr
  if [[ "${added_trackers}" -gt 0 ]]; then
    sleep 3
  fi

  # Forzar sincronización de indexers hacia Sonarr/Radarr/Lidarr y refrescar Health
  curl -fsS --max-time 10 -X POST "${auth_hdr[@]}" -d '{"name":"ApplicationIndexerSync"}' "${prowlarr_url}/command" >/dev/null 2>&1 || true
  curl -fsS --max-time 10 -X POST "${auth_hdr[@]}" -d '{"name":"CheckHealth"}' "${prowlarr_url}/command" >/dev/null 2>&1 || true
  log_ok "Sincronización de indexers y CheckHealth disparados desde Prowlarr hacia *arr."
}

# ==============================================================================
# 3. Sonarr / Radarr / Lidarr — Root folder, hardlinks y qBittorrent
# ==============================================================================
wire_arr_app() {
  local app_name="$1"
  local port="$2"
  local api_ver="$3"
  local api_key="$4"
  local category_val="$5"
  local root_folder="$6"

  if [[ -z "${api_key}" ]]; then
    mark_warn "Sin API key de ${app_name}; omitiendo cableado de ${app_name}."
    return 1
  fi

  local base_url="http://${API_HOST}:${port}/api/${api_ver}"
  local -a auth_hdr=(-H "X-Api-Key: ${api_key}" -H "Content-Type: application/json")

  log_info "Cableando ${app_name} (root '${root_folder}', hardlinks, qBittorrent categoría '${category_val}')..."

  # 1. Root folder (primero: no depende de qBittorrent)
  local existing_roots
  existing_roots="$(curl -fsS --max-time 10 "${auth_hdr[@]}" "${base_url}/rootfolder" 2>/dev/null || printf '[]')"
  if printf '%s' "${existing_roots}" | jq -e --arg p "${root_folder}" '.[] | select(.path == $p)' >/dev/null 2>&1; then
    log_info "${app_name}: root folder '${root_folder}' ya existe."
  else
    local root_payload
    if [[ "${app_name}" == "Lidarr" ]]; then
      local qp_id mp_id
      qp_id="$(curl -fsS --max-time 10 "${auth_hdr[@]}" "${base_url}/qualityprofile" 2>/dev/null | jq -r '.[0].id // 1' || printf '1')"
      mp_id="$(curl -fsS --max-time 10 "${auth_hdr[@]}" "${base_url}/metadataprofile" 2>/dev/null | jq -r '.[0].id // 1' || printf '1')"
      root_payload="$(jq -n \
        --arg p "${root_folder}" \
        --argjson qp "${qp_id:-1}" \
        --argjson mp "${mp_id:-1}" '{
          name: "Music",
          path: $p,
          defaultQualityProfileId: $qp,
          defaultMetadataProfileId: $mp,
          defaultMonitorOption: "all"
        }')"
    else
      root_payload="$(jq -n --arg p "${root_folder}" '{ path: $p }')"
    fi

    if api_call -X POST "${auth_hdr[@]}" -d "${root_payload}" "${base_url}/rootfolder"; then
      log_ok "${app_name}: root folder agregado (${root_folder})."
    else
      mark_warn "No se pudo agregar root folder '${root_folder}' en ${app_name} (HTTP ${API_LAST_CODE}: ${API_LAST_BODY})."
    fi
  fi

  # 2. Forzar atomic hardlinks (copyUsingHardlinks = true)
  local mm_json mm_id cur_hl
  if mm_json="$(curl -fsS --max-time 10 "${auth_hdr[@]}" "${base_url}/config/mediamanagement" 2>/dev/null)"; then
    mm_id="$(printf '%s' "${mm_json}" | jq -r '.id // 1')"
    cur_hl="$(printf '%s' "${mm_json}" | jq -r '.copyUsingHardlinks')"

    if [[ "${cur_hl}" == "true" ]]; then
      log_info "${app_name}: hardlinks ya habilitados (copyUsingHardlinks=true)."
    else
      local updated_mm
      updated_mm="$(printf '%s' "${mm_json}" | jq '.copyUsingHardlinks = true')"
      if api_call -X PUT "${auth_hdr[@]}" -d "${updated_mm}" "${base_url}/config/mediamanagement/${mm_id}"; then
        log_ok "${app_name}: hardlinks forzados (copyUsingHardlinks=true)."
      else
        mark_warn "No se pudo activar hardlinks en ${app_name} (HTTP ${API_LAST_CODE}: ${API_LAST_BODY})."
      fi
    fi
  else
    mark_warn "No se pudo consultar /config/mediamanagement en ${app_name}."
  fi

  # 3. Cliente de descarga qBittorrent clonado desde schema propio del servicio
  local existing_clients
  existing_clients="$(curl -fsS --max-time 10 "${auth_hdr[@]}" "${base_url}/downloadclient" 2>/dev/null || printf '[]')"
  if printf '%s' "${existing_clients}" | jq -e '.[] | select(.implementation == "QBittorrent")' >/dev/null 2>&1; then
    if [[ "${FORCE_UPDATE_CREDENTIALS:-0}" == "1" ]]; then
      local existing_dc dc_id updated_dc
      existing_dc="$(printf '%s' "${existing_clients}" | jq '[ .[] | select(.implementation == "QBittorrent") ] | first')"
      dc_id="$(printf '%s' "${existing_dc}" | jq -r '.id')"
      updated_dc="$(printf '%s' "${existing_dc}" | jq --arg user "${MEDIA_USER}" --arg pass "${MEDIA_PASS}" '
        .fields |= map(
          if .name == "username" then .value = $user
          elif .name == "password" then .value = $pass
          else .
          end
        )
      ')"
      if api_call -X PUT "${auth_hdr[@]}" -d "${updated_dc}" "${base_url}/downloadclient/${dc_id}"; then
        log_ok "${app_name} -> credenciales de qBittorrent actualizadas (${MEDIA_USER})."
      else
        mark_warn "${app_name}: no se pudieron actualizar credenciales de qBittorrent (HTTP ${API_LAST_CODE}: ${API_LAST_BODY})."
      fi
    else
      log_info "${app_name}: cliente qBittorrent ya configurado."
    fi
  else
    local dc_schema dc_payload
    dc_schema="$(curl -fsS --max-time 10 "${auth_hdr[@]}" "${base_url}/downloadclient/schema" 2>/dev/null || printf '[]')"
    dc_payload="$(printf '%s' "${dc_schema}" | jq \
      --arg user "${MEDIA_USER}" \
      --arg pass "${MEDIA_PASS}" \
      --arg cat "${category_val}" '
      [ .[] | select(.implementation == "QBittorrent") ] | first // empty
      | .name = "qBittorrent"
      | .enable = true
      | .priority = 1
      | .fields |= map(
          if .name == "host" then .value = "qbittorrent"
          elif .name == "port" then .value = 8080
          elif .name == "useSsl" then .value = false
          elif .name == "username" then .value = $user
          elif .name == "password" then .value = $pass
          elif (.name == "tvCategory" or .name == "movieCategory" or .name == "musicCategory" or .name == "category") then .value = $cat
          else .
          end
        )
    ' 2>/dev/null || true)"

    if [[ -n "${dc_payload}" ]] && api_call -X POST "${auth_hdr[@]}" -d "${dc_payload}" "${base_url}/downloadclient"; then
      log_ok "${app_name} -> qBittorrent conectado (categoría: ${category_val})."
    else
      mark_warn "No se pudo registrar qBittorrent en ${app_name} (HTTP ${API_LAST_CODE:-err}: ${API_LAST_BODY:-schema vacío})."
    fi
  fi

  # 4. Notificación Connect -> Jellyfin (refresh instantáneo de biblioteca al importar/actualizar)
  if [[ -n "${JELLYFIN_API_KEY:-}" ]]; then
    local existing_notifs
    existing_notifs="$(curl -fsS --max-time 10 "${auth_hdr[@]}" "${base_url}/notification" 2>/dev/null || printf '[]')"
    if printf '%s' "${existing_notifs}" | jq -e '.[] | select(.implementation == "MediaBrowser")' >/dev/null 2>&1; then
      log_info "${app_name} -> Jellyfin Connect ya configurado."
    else
      local notif_schema notif_payload
      notif_schema="$(curl -fsS --max-time 10 "${auth_hdr[@]}" "${base_url}/notification/schema" 2>/dev/null || printf '[]')"
      notif_payload="$(printf '%s' "${notif_schema}" | jq --arg key "${JELLYFIN_API_KEY}" '
        [ .[] | select(.implementation == "MediaBrowser") ] | first // empty
        | .name = "Jellyfin"
        | (if has("onDownload") then .onDownload = true else . end)
        | (if has("onImportComplete") then .onImportComplete = true else . end)
        | (if has("onReleaseImport") then .onReleaseImport = true else . end)
        | (if has("onUpgrade") then .onUpgrade = true else . end)
        | (if has("onRename") then .onRename = true else . end)
        | (if has("onEpisodeFileDelete") then .onEpisodeFileDelete = true else . end)
        | (if has("onEpisodeFileDeleteForUpgrade") then .onEpisodeFileDeleteForUpgrade = true else . end)
        | (if has("onMovieFileDelete") then .onMovieFileDelete = true else . end)
        | (if has("onMovieFileDeleteForUpgrade") then .onMovieFileDeleteForUpgrade = true else . end)
        | (if has("onSeriesDelete") then .onSeriesDelete = true else . end)
        | (if has("onMovieDelete") then .onMovieDelete = true else . end)
        | (if has("onTrackRetag") then .onTrackRetag = true else . end)
        | (if has("onAlbumDelete") then .onAlbumDelete = true else . end)
        | (if has("onArtistDelete") then .onArtistDelete = true else . end)
        | .fields |= map(
            if .name == "host" then .value = "jellyfin"
            elif .name == "port" then .value = 8096
            elif .name == "useSsl" then .value = false
            elif .name == "apiKey" then .value = $key
            elif .name == "notify" then .value = false
            elif .name == "updateLibrary" then .value = true
            else .
            end
          )
      ' 2>/dev/null || true)"

      if [[ -n "${notif_payload}" ]] && api_call -X POST "${auth_hdr[@]}" -d "${notif_payload}" "${base_url}/notification"; then
        log_ok "${app_name} -> Jellyfin Connect registrado (refresh instantáneo al importar)."
      else
        log_warn "No se pudo registrar Jellyfin Connect en ${app_name} (HTTP ${API_LAST_CODE:-err}: ${API_LAST_BODY:-schema vacío})."
      fi
    fi
  fi
}

# ==============================================================================
# 4. Bazarr — Sonarr + Radarr + perfil EN+ES + proveedores gratis
# ==============================================================================
wire_bazarr() {
  if [[ -z "${BAZARR_KEY:-}" ]]; then
    mark_warn "Sin API key de Bazarr; omitiendo cableado de Bazarr."
    return 1
  fi

  local bazarr_url="http://${API_HOST}:6767/api"
  local -a auth_hdr=(-H "X-API-KEY: ${BAZARR_KEY}")

  log_info "Cableando Bazarr (Sonarr/Radarr, perfil English + Spanish y proveedores gratis)..."

  local current_profiles
  current_profiles="$(curl -fsS --max-time 10 "${auth_hdr[@]}" "${bazarr_url}/system/languages/profiles" 2>/dev/null || printf '[]')"

  local profiles_json
  if printf '%s' "${current_profiles}" | jq -e '.[] | select(.name == "English + Spanish")' >/dev/null 2>&1; then
    log_info "Bazarr: perfil 'English + Spanish' ya existe."
    profiles_json=""
  else
    profiles_json='[{"profileId":1,"name":"English + Spanish","cutoff":null,"items":[{"id":1,"language":"en","audio_exclude":"False","hi":"False","forced":"False"},{"id":2,"language":"es","audio_exclude":"False","hi":"False","forced":"False"}],"mustContain":[],"mustNotContain":[],"originalFormat":false,"tag":null}]'
  fi

  local -a form_args=(
    --data-urlencode "settings-auth-type=form"
    --data-urlencode "settings-auth-username=${MEDIA_USER}"
    --data-urlencode "settings-auth-password=${MEDIA_PASS}"
    --data-urlencode "settings-general-enabled_providers=gestdown"
    --data-urlencode "settings-general-enabled_providers=podnapisi"
    --data-urlencode "settings-general-enabled_providers=yifysubtitles"
    --data-urlencode "settings-general-enabled_providers=tvsubtitles"
    --data-urlencode "languages-enabled=en"
    --data-urlencode "languages-enabled=es"
    --data-urlencode "settings-general-serie_default_enabled=true"
    --data-urlencode "settings-general-serie_default_profile=1"
    --data-urlencode "settings-general-movie_default_enabled=true"
    --data-urlencode "settings-general-movie_default_profile=1"
  )

  if [[ -n "${SONARR_KEY:-}" ]]; then
    form_args+=(
      --data-urlencode "settings-general-use_sonarr=true"
      --data-urlencode "settings-sonarr-ip=sonarr"
      --data-urlencode "settings-sonarr-port=8989"
      --data-urlencode "settings-sonarr-base_url="
      --data-urlencode "settings-sonarr-ssl=false"
      --data-urlencode "settings-sonarr-apikey=${SONARR_KEY}"
    )
  fi

  if [[ -n "${RADARR_KEY:-}" ]]; then
    form_args+=(
      --data-urlencode "settings-general-use_radarr=true"
      --data-urlencode "settings-radarr-ip=radarr"
      --data-urlencode "settings-radarr-port=7878"
      --data-urlencode "settings-radarr-base_url="
      --data-urlencode "settings-radarr-ssl=false"
      --data-urlencode "settings-radarr-apikey=${RADARR_KEY}"
    )
  fi

  if [[ -n "${profiles_json}" ]]; then
    form_args+=(--data-urlencode "languages-profiles=${profiles_json}")
  fi

  if api_call -X POST "${auth_hdr[@]}" "${form_args[@]}" "${bazarr_url}/system/settings"; then
    log_ok "Bazarr conectado a Sonarr + Radarr (auth Forms '${MEDIA_USER}' + perfil EN+ES + proveedores gratis)."
    log_info "Tip opcional: para aún mejor cobertura en español, agregá una cuenta gratis de OpenSubtitles.com en Bazarr -> Settings -> Providers."
  else
    mark_warn "Bazarr rechazó /api/system/settings (HTTP ${API_LAST_CODE}: ${API_LAST_BODY}); verificá desde http://${API_HOST}:6767."
  fi
}

# ==============================================================================
# 5. Recyclarr v8 — Perfiles 1080p TRaSH Guides (Sonarr + Radarr)
# ==============================================================================
sync_recyclarr() {
  if [[ -z "${SONARR_KEY:-}" || -z "${RADARR_KEY:-}" ]]; then
    mark_warn "Faltan API keys de Sonarr o Radarr; omitiendo Recyclarr v8 sync."
    return 1
  fi

  log_info "Generando secrets.yml de Recyclarr v8 y aplicando perfiles 1080p TRaSH..."
  local recyclarr_dir="${CONFIG_ROOT}/recyclarr"
  local secrets_file="${recyclarr_dir}/secrets.yml"

  install -d -m 0750 "${recyclarr_dir}"
  local tmp_sec
  tmp_sec="$(mktemp "${TMP_DIR}/recyclarr-secrets.XXXXXX")"
  cat <<EOF > "${tmp_sec}"
# Generado automáticamente por wire-arr-stack.sh — NO COMMITEAR
sonarr_url: http://sonarr:8989
sonarr_apikey: ${SONARR_KEY}
radarr_url: http://radarr:7878
radarr_apikey: ${RADARR_KEY}
EOF

  install -m 0640 "${tmp_sec}" "${secrets_file}"
  chown "${PUID}:${PGID}" "${recyclarr_dir}" "${secrets_file}" 2>/dev/null || true

  local attempt=1 delay=3 pulled=0
  while [[ "${attempt}" -le 4 ]]; do
    if (cd "${STACK_DIR}" && docker compose --profile tools pull recyclarr); then
      pulled=1
      break
    fi
    if [[ "${attempt}" -lt 4 ]]; then
      log_warn "Pull de recyclarr falló (intento ${attempt}/4); reintentando en ${delay}s..."
      sleep "${delay}"
      delay=$(( delay * 2 ))
    fi
    attempt=$(( attempt + 1 ))
  done
  if [[ "${pulled}" -eq 0 ]]; then
    log_warn "No se pudo actualizar la imagen de recyclarr desde ghcr.io; intentando correr con caché local si existe..."
  fi

  if (cd "${STACK_DIR}" && docker compose --profile tools run --rm recyclarr sync); then
    log_ok "Recyclarr v8 sincronizado (Sonarr WEB-1080p + Radarr HD Bluray + WEB, sin Remuxes)."
  else
    mark_warn "Recyclarr sync devolvió advertencia/error; revisá ${recyclarr_dir}/recyclarr.yml y re-ejecutá 'docker compose --profile tools run --rm recyclarr sync'."
  fi
}

main() {
  TMP_DIR="$(mktemp -d /tmp/murray-wire.XXXXXX)"
  require_deps
  load_stack_env

  log_info "Iniciando cableado automático del stack en ${STACK_DIR}..."

  # 0. Inicializar Portainer, Samba SMB y Jellyfin (ganamos siempre la ventana de 5 min de Portainer)
  configure_portainer || true
  ensure_samba_synced || true
  configure_jellyfin || true

  # 1. Esperar readiness HTTP (de forma independiente, sin abortar todo si una app tarda)
  wait_for_http "Prowlarr" "http://${API_HOST}:9696/ping" || true
  wait_for_http "Sonarr"   "http://${API_HOST}:8989/ping" || true
  wait_for_http "Radarr"   "http://${API_HOST}:7878/ping" || true
  wait_for_http "Lidarr"   "http://${API_HOST}:8686/ping" || true
  wait_for_http "Bazarr"   "http://${API_HOST}:6767/"     || true
  wait_for_byparr || true

  # 2. Configurar qBittorrent (credenciales PBKDF2 + tuning + categorías)
  configure_qbittorrent || true

  # 3. Esperar configs y extraer API keys (sin abortar todo el stack si falla una sola app)
  PROWLARR_KEY="" SONARR_KEY="" RADARR_KEY="" LIDARR_KEY="" BAZARR_KEY=""

  local f
  if f="$(wait_for_any_file "Prowlarr config.xml" 60 "${CONFIG_ROOT}/prowlarr/config.xml")"; then
    PROWLARR_KEY="$(extract_xml_apikey "${f}")"
  else
    WIRE_ERRORS=$(( WIRE_ERRORS + 1 ))
  fi
  if f="$(wait_for_any_file "Sonarr config.xml" 60 "${CONFIG_ROOT}/sonarr/config.xml")"; then
    SONARR_KEY="$(extract_xml_apikey "${f}")"
  else
    WIRE_ERRORS=$(( WIRE_ERRORS + 1 ))
  fi
  if f="$(wait_for_any_file "Radarr config.xml" 60 "${CONFIG_ROOT}/radarr/config.xml")"; then
    RADARR_KEY="$(extract_xml_apikey "${f}")"
  else
    WIRE_ERRORS=$(( WIRE_ERRORS + 1 ))
  fi
  if f="$(wait_for_any_file "Lidarr config.xml" 60 "${CONFIG_ROOT}/lidarr/config.xml")"; then
    LIDARR_KEY="$(extract_xml_apikey "${f}")"
  else
    WIRE_ERRORS=$(( WIRE_ERRORS + 1 ))
  fi
  if f="$(wait_for_any_file "Bazarr config.yaml/ini" 60 \
      "${CONFIG_ROOT}/bazarr/config/config.yaml" \
      "${CONFIG_ROOT}/bazarr/config.yaml" \
      "${CONFIG_ROOT}/bazarr/config/config.ini" \
      "${CONFIG_ROOT}/bazarr/config.ini")"; then
    BAZARR_KEY="$(extract_bazarr_apikey "${f}")"
  else
    WIRE_ERRORS=$(( WIRE_ERRORS + 1 ))
  fi

  local -a loaded_keys=()
  [[ -n "${PROWLARR_KEY}" ]] && loaded_keys+=(Prowlarr)
  [[ -n "${SONARR_KEY}" ]]   && loaded_keys+=(Sonarr)
  [[ -n "${RADARR_KEY}" ]]   && loaded_keys+=(Radarr)
  [[ -n "${LIDARR_KEY}" ]]   && loaded_keys+=(Lidarr)
  [[ -n "${BAZARR_KEY}" ]]   && loaded_keys+=(Bazarr)

  if [[ "${#loaded_keys[@]}" -gt 0 ]]; then
    log_ok "API keys leídas: $(IFS=' '; printf '%s' "${loaded_keys[*]}")"
  else
    die "No se pudo leer ninguna API key en ${CONFIG_ROOT}; verificá que los contenedores *arr hayan arrancado."
  fi

  # 4. Autenticación única Forms en todos los *arr (elimina el cartel "Authentication Required")
  configure_arr_auth "Prowlarr" "9696" "v1" "${PROWLARR_KEY}" || true
  configure_arr_auth "Sonarr"   "8989" "v3" "${SONARR_KEY}"   || true
  configure_arr_auth "Radarr"   "7878" "v3" "${RADARR_KEY}"   || true
  configure_arr_auth "Lidarr"   "8686" "v1" "${LIDARR_KEY}"   || true

  # 5. Cableado paso a paso (aislado por servicio)
  wire_prowlarr || true
  wire_arr_app "Sonarr" "8989" "v3" "${SONARR_KEY}" "tv"     "/data/library/tv"     || true
  wire_arr_app "Radarr" "7878" "v3" "${RADARR_KEY}" "movies" "/data/library/movies" || true
  wire_arr_app "Lidarr" "8686" "v1" "${LIDARR_KEY}" "music"  "/data/library/music"  || true
  wire_bazarr || true
  sync_recyclarr || true

  if [[ "${WIRE_ERRORS}" -eq 0 ]]; then
    log_ok "Cableado completo del stack (Jellyfin + Portainer + qBit + *arr + Bazarr + Recyclarr + Samba) finalizado sin errores."
  else
    log_warn "Cableado finalizado con ${WIRE_ERRORS} aviso(s); revisá los mensajes arriba."
    exit 1
  fi
}

main "$@"
