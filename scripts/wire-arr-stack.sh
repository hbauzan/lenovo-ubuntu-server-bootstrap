#!/usr/bin/env bash
# ==============================================================================
# scripts/wire-arr-stack.sh — Cableado automático e idempotente del stack *arr
# - Espera healthcheck y generación de configs
# - Configura qBittorrent v5 (PBKDF2-HMAC-SHA512 + tuning libtorrent v2 HDD + categorías)
# - Conecta Prowlarr -> Byparr (tag cloudflare) + Sonarr/Radarr/Lidarr + trackers públicos
# - Conecta Sonarr/Radarr/Lidarr -> qBittorrent + root folders + hardlinks obligatorios
# - Conecta Bazarr -> Sonarr/Radarr + perfil EN+ES + proveedores gratis sin cuenta
# - Genera secrets.yml de Recyclarr v8 y corre `recyclarr sync`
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
cleanup() {
  if [[ -n "${TMP_DIR}" && -d "${TMP_DIR}" ]]; then
    rm -rf "${TMP_DIR}"
  fi
}
trap cleanup EXIT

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

wait_for_http() {
  local name="$1"
  local url="$2"
  local elapsed=0
  log_info "Esperando respuesta HTTP de ${name} (${url})..."
  while ! curl -fsS --max-time 4 "${url}" >/dev/null 2>&1; do
    if [[ "${elapsed}" -ge "${WAIT_TIMEOUT}" ]]; then
      die "Timeout (${WAIT_TIMEOUT}s) esperando a ${name} en ${url}."
    fi
    sleep 3
    elapsed=$(( elapsed + 3 ))
  done
  log_ok "${name} responde correctamente."
}

wait_for_file() {
  local label="$1"
  local filepath="$2"
  local elapsed=0
  while [[ ! -s "${filepath}" ]]; do
    if [[ "${elapsed}" -ge "${WAIT_TIMEOUT}" ]]; then
      die "Timeout (${WAIT_TIMEOUT}s) esperando generación de ${label} (${filepath})."
    fi
    sleep 2
    elapsed=$(( elapsed + 2 ))
  done
}

wait_for_byparr() {
  local elapsed=0
  log_info "Esperando warm-up de Byparr (browser headless)..."
  while true; do
    local status
    status="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' byparr 2>/dev/null || printf 'missing')"
    if [[ "${status}" == "healthy" ]]; then
      log_ok "Byparr está healthy."
      return 0
    fi
    if [[ "${elapsed}" -ge "${WAIT_TIMEOUT}" ]]; then
      log_warn "Byparr sigue en estado '${status}' tras ${WAIT_TIMEOUT}s; continuando sin abortar."
      return 0
    fi
    sleep 4
    elapsed=$(( elapsed + 4 ))
  done
}

extract_xml_apikey() {
  local xml_file="$1"
  sed -n 's:.*<ApiKey>\([^<]*\)</ApiKey>.*:\1:p' "${xml_file}" | head -n 1 | tr -d '[:space:]'
}

extract_bazarr_apikey() {
  local yaml_file="${CONFIG_ROOT}/bazarr/config/config.yaml"
  local ini_file="${CONFIG_ROOT}/bazarr/config/config.ini"
  if [[ -r "${yaml_file}" ]]; then
    awk '
      /^auth:/ { in_auth=1; next }
      /^[^[:space:]]/ { in_auth=0 }
      in_auth && /^[[:space:]]+apikey:/ {
        sub(/^[[:space:]]+apikey:[[:space:]]*/, "")
        gsub(/["'\''[:space:]]/, "")
        print
        exit
      }
    ' "${yaml_file}"
  elif [[ -r "${ini_file}" ]]; then
    awk -F= '
      /^\[auth\]/ { in_auth=1; next }
      /^\[/ { in_auth=0 }
      in_auth && $1 ~ /^[[:space:]]*apikey[[:space:]]*$/ {
        gsub(/[[:space:]]/, "", $2)
        print $2
        exit
      }
    ' "${ini_file}"
  fi
}

generate_qbit_pbkdf2() {
  if command -v python3 >/dev/null 2>&1; then
    QBIT_PASS="${MEDIA_PASS}" python3 -c '
import base64, hashlib, os
pw = os.environ["QBIT_PASS"].encode("utf-8")
salt = os.urandom(16)
dk = hashlib.pbkdf2_hmac("sha512", pw, salt, 100000)
print(f"@ByteArray({base64.b64encode(salt).decode()}:{base64.b64encode(dk).decode()})")
'
  elif command -v openssl >/dev/null 2>&1; then
    local salt_hex salt_b64 dk_b64
    salt_hex="$(openssl rand -hex 16)"
    salt_b64="$(printf '%s' "${salt_hex}" | xxd -r -p | base64 | tr -d '\n')"
    dk_b64="$(openssl kdf -keylen 64 -kdfopt digest:SHA512 -kdfopt "pass:${MEDIA_PASS}" -kdfopt "hexsalt:${salt_hex}" -kdfopt iter:100000 -binary PBKDF2 | base64 | tr -d '\n')"
    printf '@ByteArray(%s:%s)\n' "${salt_b64}" "${dk_b64}"
  else
    die "Se requiere python3 u openssl para generar el hash PBKDF2 de qBittorrent."
  fi
}

# Actualiza/inserta una clave en una sección INI sin destruir el resto del archivo
# Usa ENVIRON en awk (nunca -v) para preservar backslashes literales como Session\DiskIOType
ini_set() {
  local file="$1"
  local section="$2"
  local key="$3"
  local value="$4"
  local tmp_ini
  tmp_ini="$(mktemp "${TMP_DIR}/ini.XXXXXX")"

  INI_SEC="[${section}]" INI_KEY="${key}" INI_VAL="${value}" awk '
    BEGIN {
      sec = ENVIRON["INI_SEC"]
      k   = ENVIRON["INI_KEY"]
      v   = ENVIRON["INI_VAL"]
      in_sec = 0; found_sec = 0; replaced = 0
    }
    /^\[.*\]$/ {
      if (in_sec && !replaced) {
        print k "=" v
        replaced = 1
      }
      if ($0 == sec) {
        in_sec = 1
        found_sec = 1
      } else {
        in_sec = 0
      }
      print
      next
    }
    in_sec {
      idx = index($0, "=")
      if (idx > 0 && substr($0, 1, idx - 1) == k) {
        if (!replaced) {
          print k "=" v
          replaced = 1
        }
        next
      }
    }
    { print }
    END {
      if (!found_sec) {
        print ""
        print sec
        print k "=" v
      } else if (in_sec && !replaced) {
        print k "=" v
      }
    }
  ' "${file}" > "${tmp_ini}"
  mv "${tmp_ini}" "${file}"
}

qbit_login() {
  local cookie_jar="$1"
  local res
  res="$(curl -fsS -c "${cookie_jar}" \
    -H "Referer: http://${API_HOST}:8080" \
    -H "Origin: http://${API_HOST}:8080" \
    --data-urlencode "username=${MEDIA_USER}" \
    --data-urlencode "password=${MEDIA_PASS}" \
    "http://${API_HOST}:8080/api/v2/auth/login" 2>/dev/null || true)"
  [[ "${res}" == "Ok." ]]
}

configure_qbittorrent() {
  log_info "Configurando qBittorrent v5 (PBKDF2, libtorrent v2 HDD-safe y categorías)..."
  local qbit_conf="${CONFIG_ROOT}/qbittorrent/qBittorrent/qBittorrent.conf"
  wait_for_file "qBittorrent.conf" "${qbit_conf}"

  local cookie_jar="${TMP_DIR}/qbit.cookies"
  local need_conf_patch=0

  if ! qbit_login "${cookie_jar}"; then
    need_conf_patch=1
  fi
  if ! grep -Fq 'Session\DiskIOType=SimplePreadPwrite' "${qbit_conf}" 2>/dev/null; then
    need_conf_patch=1
  fi
  if ! grep -Fq 'Session\DefaultSavePath=/data/torrents' "${qbit_conf}" 2>/dev/null; then
    need_conf_patch=1
  fi

  if [[ "${need_conf_patch}" -eq 1 ]]; then
    log_info "Deteniendo qBittorrent temporalmente para aplicar qBittorrent.conf sin sobreescritura..."
    (cd "${STACK_DIR}" && docker compose stop qbittorrent >/dev/null)

    local pbkdf2_val
    pbkdf2_val="$(generate_qbit_pbkdf2)"

    ini_set "${qbit_conf}" "Application" "MemoryWorkingSetLimit" "2048"

    ini_set "${qbit_conf}" "BitTorrent" 'Session\DefaultSavePath' "/data/torrents"
    ini_set "${qbit_conf}" "BitTorrent" 'Session\TempPathEnabled' "false"
    ini_set "${qbit_conf}" "BitTorrent" 'Session\DisableAutoTMMByDefault' "false"
    ini_set "${qbit_conf}" "BitTorrent" 'Session\DisableAutoTMMTriggers\CategorySavePathChanged' "false"
    ini_set "${qbit_conf}" "BitTorrent" 'Session\DisableAutoTMMTriggers\DefaultSavePathChanged' "false"
    ini_set "${qbit_conf}" "BitTorrent" 'Session\DiskIOType' "SimplePreadPwrite"
    ini_set "${qbit_conf}" "BitTorrent" 'Session\DiskIOReadMode' "EnableOSCache"
    ini_set "${qbit_conf}" "BitTorrent" 'Session\DiskIOWriteMode' "EnableOSCache"
    ini_set "${qbit_conf}" "BitTorrent" 'Session\AsyncIOThreadsCount' "4"
    ini_set "${qbit_conf}" "BitTorrent" 'Session\FilePoolSize' "40"
    ini_set "${qbit_conf}" "BitTorrent" 'Session\MaxActiveDownloads' "3"

    ini_set "${qbit_conf}" "Preferences" 'WebUI\Username' "${MEDIA_USER}"
    ini_set "${qbit_conf}" "Preferences" 'WebUI\Password_PBKDF2' "\"${pbkdf2_val}\""
    ini_set "${qbit_conf}" "Preferences" 'WebUI\HostHeaderValidation' "false"
    ini_set "${qbit_conf}" "Preferences" 'WebUI\AlternativeUIEnabled' "false"

    chown "${PUID}:${PGID}" "${qbit_conf}" 2>/dev/null || true

    log_info "Reiniciando qBittorrent..."
    (cd "${STACK_DIR}" && docker compose start qbittorrent >/dev/null)
    wait_for_http "qBittorrent" "http://${API_HOST}:8080/"
  else
    log_ok "qBittorrent.conf ya tiene credenciales PBKDF2 y tuning libtorrent v2 aplicados."
  fi

  local tries=0
  while ! qbit_login "${cookie_jar}"; do
    tries=$(( tries + 1 ))
    if [[ "${tries}" -ge 10 ]]; then
      die "No se pudo autenticar contra qBittorrent WebUI tras aplicar qBittorrent.conf."
    fi
    sleep 2
  done

  local existing_cats
  existing_cats="$(curl -fsS -b "${cookie_jar}" \
    -H "Referer: http://${API_HOST}:8080" \
    "http://${API_HOST}:8080/api/v2/torrents/categories" || printf '{}')"

  local cat_name
  for cat_name in movies tv music; do
    if printf '%s' "${existing_cats}" | jq -e --arg c "${cat_name}" 'has($c)' >/dev/null 2>&1; then
      log_info "Categoría qBittorrent '${cat_name}' ya existe."
    else
      curl -fsS -b "${cookie_jar}" \
        -H "Referer: http://${API_HOST}:8080" \
        -H "Origin: http://${API_HOST}:8080" \
        --data-urlencode "category=${cat_name}" \
        --data-urlencode "savePath=/data/torrents/${cat_name}" \
        "http://${API_HOST}:8080/api/v2/torrents/createCategory" >/dev/null
      log_ok "Categoría qBittorrent creada: ${cat_name} -> /data/torrents/${cat_name}"
    fi
  done
}

wire_prowlarr() {
  local prowlarr_url="http://${API_HOST}:9696/api/v1"
  local -a auth_hdr=(-H "X-Api-Key: ${PROWLARR_KEY}" -H "Content-Type: application/json")

  log_info "Cableando Prowlarr (tag cloudflare, Byparr, *arr apps y trackers públicos)..."

  # 1. Tag 'cloudflare'
  local cf_tag_id
  cf_tag_id="$(curl -fsS "${auth_hdr[@]}" "${prowlarr_url}/tag" | jq -r '.[] | select(.label == "cloudflare") | .id' | head -n 1 || true)"
  if [[ -z "${cf_tag_id}" ]]; then
    cf_tag_id="$(curl -fsS -X POST "${auth_hdr[@]}" -d '{"label":"cloudflare"}' "${prowlarr_url}/tag" | jq -r '.id')"
    log_ok "Prowlarr: tag 'cloudflare' creado (id=${cf_tag_id})."
  else
    log_info "Prowlarr: tag 'cloudflare' ya existe (id=${cf_tag_id})."
  fi

  # 2. Proxy Byparr (protocolo FlareSolverr)
  local existing_proxies
  existing_proxies="$(curl -fsS "${auth_hdr[@]}" "${prowlarr_url}/indexerproxy")"
  if printf '%s' "${existing_proxies}" | jq -e '.[] | select(.implementation == "FlareSolverr")' >/dev/null 2>&1; then
    log_info "Prowlarr: proxy FlareSolverr/Byparr ya registrado."
  else
    local proxy_payload
    proxy_payload="$(jq -n --argjson tag "${cf_tag_id}" '{
      name: "Byparr",
      implementation: "FlareSolverr",
      configContract: "FlareSolverrSettings",
      tags: [$tag],
      fields: [
        { name: "host", value: "http://byparr:8191/" },
        { name: "requestTimeout", value: 60 }
      ]
    }')"
    if curl -fsS -X POST "${auth_hdr[@]}" -d "${proxy_payload}" "${prowlarr_url}/indexerproxy" >/dev/null 2>&1; then
      log_ok "Prowlarr -> Byparr registrado y verificado (http://byparr:8191, tag cloudflare)."
    elif curl -fsS -X POST "${auth_hdr[@]}" -d "${proxy_payload}" "${prowlarr_url}/indexerproxy?forceSave=true" >/dev/null 2>&1; then
      log_warn "Prowlarr -> Byparr guardado con forceSave (Byparr podría estar terminando warm-up)."
    else
      log_warn "No se pudo registrar Byparr en Prowlarr; revisá los logs de byparr."
    fi
  fi

  # 3. Aplicaciones *arr (fullSync)
  local existing_apps
  existing_apps="$(curl -fsS "${auth_hdr[@]}" "${prowlarr_url}/applications")"

  register_prowlarr_app() {
    local app_name="$1"
    local base_url="$2"
    local app_key="$3"
    local cats_json="$4"

    if printf '%s' "${existing_apps}" | jq -e --arg impl "${app_name}" '.[] | select(.implementation == $impl)' >/dev/null 2>&1; then
      log_info "Prowlarr -> ${app_name} ya conectado."
      return 0
    fi

    local payload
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

    if curl -fsS -X POST "${auth_hdr[@]}" -d "${payload}" "${prowlarr_url}/applications" >/dev/null 2>&1; then
      log_ok "Prowlarr -> ${app_name} conectado (fullSync)."
    else
      log_warn "Fallo al conectar Prowlarr -> ${app_name}; verificá red interna media_net."
    fi
  }

  register_prowlarr_app "Sonarr" "http://sonarr:8989" "${SONARR_KEY}" "[5000,5010,5020,5030,5040,5045,5050,5070]"
  register_prowlarr_app "Radarr" "http://radarr:7878" "${RADARR_KEY}" "[2000,2010,2020,2030,2040,2045,2050,2060,2070,2080]"
  register_prowlarr_app "Lidarr" "http://lidarr:8686" "${LIDARR_KEY}" "[3000,3010,3020,3030,3040,3050,3060]"

  # 4. Trackers públicos sin cuenta desde /api/v1/indexer/schema
  log_info "Consultando /api/v1/indexer/schema para provisionar trackers públicos sin cuenta..."
  local schema_file="${TMP_DIR}/prowlarr_schema.json"
  local existing_idx_file="${TMP_DIR}/prowlarr_indexers.json"
  curl -fsS "${auth_hdr[@]}" "${prowlarr_url}/indexer/schema" -o "${schema_file}"
  curl -fsS "${auth_hdr[@]}" "${prowlarr_url}/indexer" -o "${existing_idx_file}"

  # Formato: "<definition_o_nombre_lowercase>:<usa_cloudflare 0|1>"
  local -a curated_trackers=(
    "1337x:1"
    "yts:0"
    "eztv:1"
    "thepiratebay:0"
    "knaben:0"
    "limetorrents:1"
    "nyaasi:0"
  )

  local entry def_id use_cf candidate_json tracker_name
  for entry in "${curated_trackers[@]}"; do
    def_id="${entry%%:*}"
    use_cf="${entry#*:}"

    if jq -e --arg d "${def_id}" '
      .[] | select(((.definitionName // "") | ascii_downcase) == $d or ((.name // "") | ascii_downcase) == $d)
    ' "${existing_idx_file}" >/dev/null 2>&1; then
      log_info "Tracker público '${def_id}' ya configurado en Prowlarr."
      continue
    fi

    candidate_json="$(jq --arg d "${def_id}" --argjson cf "${use_cf}" --argjson tag "${cf_tag_id}" '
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
      | .tags = (if $cf == 1 then [$tag] else [] end)
    ' "${schema_file}")"

    if [[ -z "${candidate_json}" ]]; then
      log_warn "Tracker '${def_id}' no encontrado en el schema actual de Prowlarr (omitido)."
      continue
    fi

    tracker_name="$(printf '%s' "${candidate_json}" | jq -r '.name')"
    if curl -fsS -X POST "${auth_hdr[@]}" -d "${candidate_json}" "${prowlarr_url}/indexer" >/dev/null 2>&1; then
      log_ok "Tracker público agregado y testeado OK: ${tracker_name}$([[ "${use_cf}" -eq 1 ]] && printf ' [tag:cloudflare]')"
    elif curl -fsS -X POST "${auth_hdr[@]}" -d "${candidate_json}" "${prowlarr_url}/indexer?forceSave=true" >/dev/null 2>&1; then
      log_warn "Tracker '${tracker_name}' falló el test live (bloqueo/timeout temporal), guardado con forceSave."
    else
      log_warn "No se pudo agregar el tracker '${tracker_name}'; omitido sin abortar."
    fi
  done

  # Forzar sincronización de indexers hacia Sonarr/Radarr/Lidarr
  curl -fsS -X POST "${auth_hdr[@]}" -d '{"name":"ApplicationIndexerSync"}' "${prowlarr_url}/command" >/dev/null 2>&1 || true
  log_ok "Sincronización de indexers disparada desde Prowlarr hacia *arr."
}

wire_arr_app() {
  local app_name="$1"
  local port="$2"
  local api_ver="$3"
  local api_key="$4"
  local category_val="$5"
  local root_folder="$6"

  local base_url="http://${API_HOST}:${port}/api/${api_ver}"
  local -a auth_hdr=(-H "X-Api-Key: ${api_key}" -H "Content-Type: application/json")

  log_info "Cableando ${app_name} (qBittorrent categoría '${category_val}', root '${root_folder}', hardlinks)..."

  # 1. Cliente de descarga qBittorrent clonado desde schema propio del servicio
  local existing_clients
  existing_clients="$(curl -fsS "${auth_hdr[@]}" "${base_url}/downloadclient")"
  if printf '%s' "${existing_clients}" | jq -e '.[] | select(.implementation == "QBittorrent")' >/dev/null 2>&1; then
    log_info "${app_name}: cliente qBittorrent ya configurado."
  else
    local dc_payload
    dc_payload="$(curl -fsS "${auth_hdr[@]}" "${base_url}/downloadclient/schema" | jq \
      --arg user "${MEDIA_USER}" \
      --arg pass "${MEDIA_PASS}" \
      --arg cat "${category_val}" '
      [ .[] | select(.implementation == "QBittorrent") ] | first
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
    ')"

    if curl -fsS -X POST "${auth_hdr[@]}" -d "${dc_payload}" "${base_url}/downloadclient" >/dev/null 2>&1; then
      log_ok "${app_name} -> qBittorrent conectado (categoría: ${category_val})."
    else
      log_warn "No se pudo registrar qBittorrent en ${app_name}; verificá logs del contenedor."
    fi
  fi

  # 2. Root folder
  local existing_roots
  existing_roots="$(curl -fsS "${auth_hdr[@]}" "${base_url}/rootfolder")"
  if printf '%s' "${existing_roots}" | jq -e --arg p "${root_folder}" '.[] | select(.path == $p)' >/dev/null 2>&1; then
    log_info "${app_name}: root folder '${root_folder}' ya existe."
  else
    local root_payload
    if [[ "${app_name}" == "Lidarr" ]]; then
      local qp_id mp_id
      qp_id="$(curl -fsS "${auth_hdr[@]}" "${base_url}/qualityprofile" | jq -r '.[0].id // 1')"
      mp_id="$(curl -fsS "${auth_hdr[@]}" "${base_url}/metadataprofile" | jq -r '.[0].id // 1')"
      root_payload="$(jq -n \
        --arg p "${root_folder}" \
        --argjson qp "${qp_id}" \
        --argjson mp "${mp_id}" '{
          name: "Music",
          path: $p,
          defaultQualityProfileId: $qp,
          defaultMetadataProfileId: $mp,
          defaultMonitorOption: "all"
        }')"
    else
      root_payload="$(jq -n --arg p "${root_folder}" '{ path: $p }')"
    fi

    if curl -fsS -X POST "${auth_hdr[@]}" -d "${root_payload}" "${base_url}/rootfolder" >/dev/null 2>&1; then
      log_ok "${app_name}: root folder agregado (${root_folder})."
    else
      log_warn "No se pudo agregar root folder '${root_folder}' en ${app_name}."
    fi
  fi

  # 3. Forzar atomic hardlinks (copyUsingHardlinks = true)
  local mm_json mm_id cur_hl
  mm_json="$(curl -fsS "${auth_hdr[@]}" "${base_url}/config/mediamanagement")"
  mm_id="$(printf '%s' "${mm_json}" | jq -r '.id // 1')"
  cur_hl="$(printf '%s' "${mm_json}" | jq -r '.copyUsingHardlinks')"

  if [[ "${cur_hl}" == "true" ]]; then
    log_info "${app_name}: hardlinks ya habilitados (copyUsingHardlinks=true)."
  else
    local updated_mm
    updated_mm="$(printf '%s' "${mm_json}" | jq '.copyUsingHardlinks = true')"
    curl -fsS -X PUT "${auth_hdr[@]}" -d "${updated_mm}" "${base_url}/config/mediamanagement/${mm_id}" >/dev/null
    log_ok "${app_name}: hardlinks forzados (copyUsingHardlinks=true)."
  fi
}

wire_bazarr() {
  local bazarr_url="http://${API_HOST}:6767/api"
  local -a auth_hdr=(-H "X-API-KEY: ${BAZARR_KEY}")

  log_info "Cableando Bazarr (Sonarr/Radarr, perfil English + Spanish y proveedores gratis)..."

  local current_profiles
  current_profiles="$(curl -fsS "${auth_hdr[@]}" "${bazarr_url}/system/languages/profiles" 2>/dev/null || printf '[]')"

  local profiles_json
  if printf '%s' "${current_profiles}" | jq -e '.[] | select(.name == "English + Spanish")' >/dev/null 2>&1; then
    log_info "Bazarr: perfil 'English + Spanish' ya existe."
    profiles_json=""
  else
    profiles_json='[{"profileId":1,"name":"English + Spanish","cutoff":null,"items":[{"id":1,"language":"en","audio_exclude":"False","hi":"False","forced":"False"},{"id":2,"language":"es","audio_exclude":"False","hi":"False","forced":"False"}],"mustContain":[],"mustNotContain":[],"originalFormat":false,"tag":null}]'
  fi

  local -a form_args=(
    --data-urlencode "settings-general-use_sonarr=true"
    --data-urlencode "settings-sonarr-ip=sonarr"
    --data-urlencode "settings-sonarr-port=8989"
    --data-urlencode "settings-sonarr-base_url="
    --data-urlencode "settings-sonarr-ssl=false"
    --data-urlencode "settings-sonarr-apikey=${SONARR_KEY}"
    --data-urlencode "settings-general-use_radarr=true"
    --data-urlencode "settings-radarr-ip=radarr"
    --data-urlencode "settings-radarr-port=7878"
    --data-urlencode "settings-radarr-base_url="
    --data-urlencode "settings-radarr-ssl=false"
    --data-urlencode "settings-radarr-apikey=${RADARR_KEY}"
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

  if [[ -n "${profiles_json}" ]]; then
    form_args+=(--data-urlencode "languages-profiles=${profiles_json}")
  fi

  if curl -fsS -X POST "${auth_hdr[@]}" "${form_args[@]}" "${bazarr_url}/system/settings" >/dev/null 2>&1; then
    log_ok "Bazarr conectado a Sonarr + Radarr (perfil EN+ES + gestdown/podnapisi/yifysubtitles/tvsubtitles)."
    log_info "Tip opcional: para aún mejor cobertura en español, agregá una cuenta gratis de OpenSubtitles.com en Bazarr -> Settings -> Providers."
  else
    log_warn "Bazarr rechazó la actualización automática en /api/system/settings; verificá desde http://${API_HOST}:6767."
  fi
}

sync_recyclarr() {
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
    log_warn "Recyclarr sync devolvió advertencia/error; revisá ${recyclarr_dir}/recyclarr.yml y re-ejecutá 'docker compose --profile tools run --rm recyclarr sync'."
  fi
}

main() {
  TMP_DIR="$(mktemp -d /tmp/murray-wire.XXXXXX)"
  require_deps
  load_stack_env

  log_info "Iniciando cableado automático del stack en ${STACK_DIR}..."

  # 1. Esperar readiness HTTP y archivos de config
  wait_for_http "qBittorrent" "http://${API_HOST}:8080/"
  wait_for_http "Prowlarr" "http://${API_HOST}:9696/ping"
  wait_for_http "Sonarr" "http://${API_HOST}:8989/ping"
  wait_for_http "Radarr" "http://${API_HOST}:7878/ping"
  wait_for_http "Lidarr" "http://${API_HOST}:8686/ping"
  wait_for_http "Bazarr" "http://${API_HOST}:6767/"
  wait_for_byparr

  wait_for_file "Prowlarr config.xml" "${CONFIG_ROOT}/prowlarr/config.xml"
  wait_for_file "Sonarr config.xml" "${CONFIG_ROOT}/sonarr/config.xml"
  wait_for_file "Radarr config.xml" "${CONFIG_ROOT}/radarr/config.xml"
  wait_for_file "Lidarr config.xml" "${CONFIG_ROOT}/lidarr/config.xml"
  if [[ ! -s "${CONFIG_ROOT}/bazarr/config/config.yaml" && ! -s "${CONFIG_ROOT}/bazarr/config/config.ini" ]]; then
    wait_for_file "Bazarr config.yaml" "${CONFIG_ROOT}/bazarr/config/config.yaml"
  fi

  # 2. Extraer API keys automáticamente
  PROWLARR_KEY="$(extract_xml_apikey "${CONFIG_ROOT}/prowlarr/config.xml")"
  SONARR_KEY="$(extract_xml_apikey "${CONFIG_ROOT}/sonarr/config.xml")"
  RADARR_KEY="$(extract_xml_apikey "${CONFIG_ROOT}/radarr/config.xml")"
  LIDARR_KEY="$(extract_xml_apikey "${CONFIG_ROOT}/lidarr/config.xml")"
  BAZARR_KEY="$(extract_bazarr_apikey)"

  [[ -n "${PROWLARR_KEY}" ]] || die "No se pudo extraer ApiKey de Prowlarr."
  [[ -n "${SONARR_KEY}" ]]   || die "No se pudo extraer ApiKey de Sonarr."
  [[ -n "${RADARR_KEY}" ]]   || die "No se pudo extraer ApiKey de Radarr."
  [[ -n "${LIDARR_KEY}" ]]   || die "No se pudo extraer ApiKey de Lidarr."
  [[ -n "${BAZARR_KEY}" ]]   || die "No se pudo extraer ApiKey de Bazarr."
  log_ok "API keys extraídas automáticamente de Prowlarr, Sonarr, Radarr, Lidarr y Bazarr."

  # 3. Cableado paso a paso
  configure_qbittorrent
  wire_prowlarr
  wire_arr_app "Sonarr" "8989" "v3" "${SONARR_KEY}" "tv" "/data/library/tv"
  wire_arr_app "Radarr" "7878" "v3" "${RADARR_KEY}" "movies" "/data/library/movies"
  wire_arr_app "Lidarr" "8686" "v1" "${LIDARR_KEY}" "music" "/data/library/music"
  wire_bazarr
  sync_recyclarr

  log_ok "Cableado completo del stack *arr finalizado sin errores fatales."
}

main "$@"
