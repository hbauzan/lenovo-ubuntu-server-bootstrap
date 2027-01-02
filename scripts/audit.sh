#!/usr/bin/env bash
# ==============================================================================
# scripts/audit.sh — Auditoría read-only de salud del host, hardware y media stack
# - 100% solo lectura: no modifica ni reinicia nada
# - Verifica almacenamiento, /dev/shm, S.M.A.R.T., Wi-Fi Ideapad, /dev/dri,
#   ausencia de bloat, systemd, UFW, Cockpit, Docker health, backups y APIs *arr
# "El Vigía Ciego saludaba barcos vacíos; esta auditoría verifica cada señal."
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
  C_RESET="" C_BOLD="" C_GREEN="" C_YELLOW="" C_RED="" C_CYAN="" C_MAGENTA=""
  read_env_var() {
    awk -F= -v k="$2" '$1==k {sub(/^[^=]*=/,""); gsub(/^["'\'']|["'\'']$/,""); v=$0} END{print (v==""?"'"${3:-}"'":v)}' "$1" 2>/dev/null
  }
fi

STACK_DIR="${STACK_DIR:-/opt/stacks/media}"
ENV_FILE="${STACK_DIR}/.env"

PASS_COUNT=0
WARN_COUNT=0
FAIL_COUNT=0

emit_check() {
  local status="$1"
  local area="$2"
  local detail="$3"
  local color=""
  case "${status}" in
    PASS) color="${C_GREEN}";  PASS_COUNT=$(( PASS_COUNT + 1 )) ;;
    WARN) color="${C_YELLOW}"; WARN_COUNT=$(( WARN_COUNT + 1 )) ;;
    FAIL) color="${C_RED}";    FAIL_COUNT=$(( FAIL_COUNT + 1 )) ;;
  esac
  printf ' %s[%-4s]%s %-24s %s\n' "${color}${C_BOLD}" "${status}" "${C_RESET}" "${area}" "${detail}"
}

extract_xml_key() {
  [[ -r "$1" ]] || return 0
  sed -n 's:.*<ApiKey>\([^<]*\)</ApiKey>.*:\1:p' "$1" 2>/dev/null | head -n 1 | tr -d '[:space:]'
}

check_storage_and_memory() {
  local root_line root_used
  root_line="$(df -h / | awk 'NR==2 {print $2 " total, " $4 " libres (" $5 " usado)"}')"
  root_used="$(df -P / | awk 'NR==2 {gsub(/%/,"",$5); print $5}')"
  if [[ "${root_used:-0}" -ge 90 ]]; then
    emit_check "WARN" "Filesystem /" "${root_line}"
  else
    emit_check "PASS" "Filesystem /" "${root_line}"
  fi

  if command -v vgs >/dev/null 2>&1 && [[ "${EUID}" -eq 0 ]]; then
    local free_ext
    free_ext="$(vgs --noheadings -o vg_free_count 2>/dev/null | awk '{s+=$1} END{print s+0}')"
    if [[ "${free_ext}" -gt 0 ]]; then
      emit_check "WARN" "LVM VG extents" "Quedan ${free_ext} extents sin asignar (correr módulo 00)"
    else
      emit_check "PASS" "LVM VG extents" "0 extents sin asignar (100% aprovechado)"
    fi
  fi

  local shm_line shm_gb
  shm_line="$(df -h /dev/shm | awk 'NR==2 {print $2 " efectivo (" $3 " usado)"}')"
  shm_gb="$(df -BG /dev/shm | awk 'NR==2 {gsub(/G/,"",$2); print $2}')"
  if [[ "${shm_gb:-0}" -ge 4 ]] && grep -Eq '^[^#].*[[:space:]]/dev/shm[[:space:]]' /etc/fstab 2>/dev/null; then
    emit_check "PASS" "/dev/shm tmpfs" "${shm_line} + persistido en /etc/fstab"
  else
    emit_check "WARN" "/dev/shm tmpfs" "${shm_line} (verificar tamaño/fstab)"
  fi

  if command -v smartctl >/dev/null 2>&1 && [[ -b /dev/sda ]]; then
    if [[ "${EUID}" -ne 0 ]]; then
      emit_check "WARN" "SMART /dev/sda" "Ejecutá audit.sh con sudo para leer atributos SMART"
    else
      local smart_health smart_attrs temp realloc pending
      smart_health="$(smartctl -H /dev/sda 2>/dev/null | awk -F: '/overall-health|SMART Health/ {gsub(/^[[:space:]]+/,"",$2); print $2; exit}' || true)"
      smart_attrs="$(smartctl -A /dev/sda 2>/dev/null || true)"
      temp="$(printf '%s\n' "${smart_attrs}" | awk '/Temperature_Celsius|Airflow_Temperature/ {print $10 "C"; exit}')"
      realloc="$(printf '%s\n' "${smart_attrs}" | awk '/Reallocated_Sector_Ct/ {print $10; exit}')"
      pending="$(printf '%s\n' "${smart_attrs}" | awk '/Current_Pending_Sector/ {print $10; exit}')"
      if [[ "${smart_health}" == "PASSED" && "${realloc:-0}" =~ ^[0-9]+$ && "${pending:-0}" =~ ^[0-9]+$ && "${realloc:-0}" -eq 0 && "${pending:-0}" -eq 0 ]]; then
        emit_check "PASS" "SMART /dev/sda" "PASSED | temp=${temp:-n/a} | reallocated=${realloc:-0} | pending=${pending:-0}"
      elif [[ "${smart_health}" == "PASSED" ]]; then
        emit_check "WARN" "SMART /dev/sda" "PASSED con sectores sospechosos (realloc=${realloc:-?}, pending=${pending:-?}, temp=${temp:-n/a})"
      else
        emit_check "FAIL" "SMART /dev/sda" "Estado='${smart_health:-desconocido}' | temp=${temp:-n/a} | realloc=${realloc:-?}"
      fi
    fi
  else
    emit_check "WARN" "SMART /dev/sda" "/dev/sda no presente o smartctl ausente (¿VPS?)"
  fi
}

check_hardware_and_os() {
  # ideapad_laptop
  if grep -Fxq "ideapad_laptop" <<<"$(lsmod 2>/dev/null | awk '{print $1}')"; then
    emit_check "WARN" "ideapad_laptop" "Módulo aún cargado en memoria (requiere reboot o modprobe -r)"
  elif [[ -f /etc/modprobe.d/blacklist-ideapad.conf ]]; then
    emit_check "PASS" "ideapad_laptop" "Blacklisted y no cargado"
  else
    emit_check "WARN" "ideapad_laptop" "No cargado, pero falta /etc/modprobe.d/blacklist-ideapad.conf"
  fi

  # nouveau / nvidiafb (aisla NVIDIA 940MX para evitar hangs PCIe/DMAR y conservar i915)
  local loaded_nv
  loaded_nv="$(lsmod 2>/dev/null | awk '$1=="nouveau" || $1=="nvidiafb" {print $1}' | paste -sd ',' - || true)"
  if [[ -n "${loaded_nv}" ]]; then
    emit_check "WARN" "nouveau/nvidiafb" "Cargado en memoria (${loaded_nv}; riesgo de hang PCIe/DMAR en 940MX)"
  elif [[ -f /etc/modprobe.d/blacklist-nouveau.conf ]]; then
    emit_check "PASS" "nouveau/nvidiafb" "Blacklisted y no cargado (940MX aislada, Intel i915 activa)"
  elif grep -qsxi '0x10de' /sys/bus/pci/devices/*/vendor 2>/dev/null; then
    emit_check "WARN" "nouveau/nvidiafb" "GPU NVIDIA detectada sin /etc/modprobe.d/blacklist-nouveau.conf"
  else
    emit_check "PASS" "nouveau/nvidiafb" "No cargado (sin GPU NVIDIA detectada)"
  fi

  # rfkill sysfs
  shopt -s nullglob
  local -a rf_dirs=(/sys/class/rfkill/rfkill*)
  shopt -u nullglob
  if [[ "${#rf_dirs[@]}" -gt 0 ]]; then
    local blocked=0 d s h
    for d in "${rf_dirs[@]}"; do
      s="$(cat "${d}/soft" 2>/dev/null || printf '0')"
      h="$(cat "${d}/hard" 2>/dev/null || printf '0')"
      if [[ "${s}" != "0" || "${h}" != "0" ]]; then
        blocked=$(( blocked + 1 ))
      fi
    done
    if [[ "${blocked}" -eq 0 ]]; then
      emit_check "PASS" "rfkill sysfs" "${#rf_dirs[@]} radio(s) sin bloqueo soft/hard"
    else
      emit_check "FAIL" "rfkill sysfs" "${blocked} radio(s) bloqueada(s)"
    fi
  else
    emit_check "PASS" "rfkill sysfs" "Sin radios inalámbricas (host cableado/VPS)"
  fi

  # Wi-Fi power_save
  if command -v iw >/dev/null 2>&1; then
    local wl_iface
    wl_iface="$(iw dev 2>/dev/null | awk '$1=="Interface" {print $2; exit}' || true)"
    if [[ -n "${wl_iface}" ]]; then
      local ps_state
      ps_state="$(iw dev "${wl_iface}" get power_save 2>/dev/null | awk '{print $NF}' || true)"
      if [[ "${ps_state}" == "off" ]]; then
        emit_check "PASS" "Wi-Fi power_save" "${wl_iface}: off"
      else
        emit_check "WARN" "Wi-Fi power_save" "${wl_iface}: ${ps_state:-desconocido} (esperado: off)"
      fi
    fi
  fi

  # Intel QuickSync /dev/dri/renderD128
  if [[ -e /dev/dri/renderD128 ]]; then
    local dri_perm
    dri_perm="$(stat -c '%A %G(%g)' /dev/dri/renderD128 2>/dev/null || true)"
    emit_check "PASS" "Intel QuickSync" "/dev/dri/renderD128 presente (${dri_perm})"
  else
    emit_check "WARN" "Intel QuickSync" "/dev/dri/renderD128 ausente (normal en VPS sin iGPU)"
  fi

  # Ausencia de Snap, NetworkManager, cockpit-pcp
  if grep -Fxq "install ok installed" <<<"$(dpkg-query -W -f='${Status}' snapd 2>/dev/null || true)"; then
    emit_check "FAIL" "Snap / snapd" "snapd sigue instalado"
  else
    emit_check "PASS" "Snap / snapd" "Ausente + pin APT: $([[ -f /etc/apt/preferences.d/nosnap.pref ]] && printf 'activo' || printf 'faltante')"
  fi

  if grep -Fxq "install ok installed" <<<"$(dpkg-query -W -f='${Status}' network-manager 2>/dev/null || true)"; then
    emit_check "WARN" "NetworkManager" "Instalado (verificar que no interfiera con systemd-networkd)"
  else
    emit_check "PASS" "NetworkManager" "Ausente (Netplan/systemd-networkd intacto)"
  fi

  if grep -Fxq "install ok installed" <<<"$(dpkg-query -W -f='${Status}' cockpit-pcp 2>/dev/null || true)"; then
    emit_check "WARN" "cockpit-pcp" "Instalado (escribe métricas continuas al HDD)"
  else
    emit_check "PASS" "cockpit-pcp" "Ausente (cero escrituras de telemetría)"
  fi

  # systemd failed units
  local failed_units
  failed_units="$(systemctl --failed --no-legend --plain 2>/dev/null | awk '{print $1}' | paste -sd ',' - || true)"
  if [[ -z "${failed_units}" ]]; then
    emit_check "PASS" "systemctl --failed" "0 unidades fallidas"
  else
    emit_check "FAIL" "systemctl --failed" "Fallidas: ${failed_units}"
  fi

  # UFW, Cockpit, Avahi
  if command -v ufw >/dev/null 2>&1 && [[ "${EUID}" -eq 0 ]]; then
    local ufw_state
    ufw_state="$(ufw status 2>/dev/null | head -n 1 || true)"
    if [[ "${ufw_state}" == *"active"* ]]; then
      emit_check "PASS" "UFW Firewall" "${ufw_state}"
    else
      emit_check "WARN" "UFW Firewall" "${ufw_state:-inactivo}"
    fi
  else
    emit_check "WARN" "UFW Firewall" "Ejecutá con sudo para inspeccionar estado UFW"
  fi

  if systemctl is-active --quiet cockpit.socket 2>/dev/null; then
    emit_check "PASS" "Cockpit socket" "active (puerto 9090, 0 MB idle)"
  else
    emit_check "WARN" "Cockpit socket" "inactivo o no instalado"
  fi

  if systemctl is-active --quiet avahi-daemon.service 2>/dev/null; then
    emit_check "PASS" "Avahi mDNS" "active ($(hostname -s).local)"
  else
    emit_check "WARN" "Avahi mDNS" "inactivo"
  fi
}

check_docker_and_apis() {
  if ! command -v docker >/dev/null 2>&1; then
    emit_check "FAIL" "Docker Engine" "Binario docker no encontrado"
    return 0
  fi

  local -a expected_containers=(
    portainer
    jellyfin
    qbittorrent
    byparr
    prowlarr
    sonarr
    radarr
    lidarr
    bazarr
    samba
  )

  local c state health
  for c in "${expected_containers[@]}"; do
    state="$(docker inspect -f '{{.State.Status}}' "${c}" 2>/dev/null || printf 'missing')"
    health="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "${c}" 2>/dev/null || printf 'none')"
    if [[ "${state}" == "running" && ( "${health}" == "healthy" || "${health}" == "none" ) ]]; then
      emit_check "PASS" "Container ${c}" "running (health=${health})"
    elif [[ "${state}" == "running" && "${health}" == "starting" ]]; then
      emit_check "WARN" "Container ${c}" "running (health=starting)"
    else
      emit_check "FAIL" "Container ${c}" "state=${state}, health=${health}"
    fi
  done

  # byparr: guardia contra swap thrashing de Camoufox/Firefox en HDD mecanico
  local byparr_state byparr_mem byparr_memswap
  byparr_state="$(docker inspect -f '{{.State.Status}}' byparr 2>/dev/null || printf 'missing')"
  if [[ "${byparr_state}" == "running" ]]; then
    IFS=' ' read -r byparr_mem byparr_memswap <<<"$(docker inspect -f '{{.HostConfig.Memory}} {{.HostConfig.MemorySwap}}' byparr 2>/dev/null || printf '0 0')"
    if [[ "${byparr_mem:-0}" =~ ^[0-9]+$ && "${byparr_mem:-0}" -gt 0 && "${byparr_memswap:-0}" == "${byparr_mem}" ]]; then
      emit_check "PASS" "byparr swap guard" "0 B swap en HDD (mem=memswap=$(( byparr_mem / 1048576 )) MiB)"
    else
      emit_check "WARN" "byparr swap guard" "memswap (${byparr_memswap:-?}) != mem (${byparr_mem:-?}); fijar memswap_limit=mem_limit en docker-compose.lenovo.yml"
    fi
  fi

  # Portal: PASS si corre y publica :80 y :443. FAIL solo si el proyecto está
  # arriba y este servicio falta. Sin curl y sin escribir el disco.
  local portal_state port80 port443 project_up=0
  portal_state="$(docker inspect -f '{{.State.Status}}' scumm-portal 2>/dev/null || printf 'missing')"
  if [[ "${portal_state}" == "running" ]]; then
    port80="$(docker port scumm-portal 80/tcp 2>/dev/null || true)"
    port443="$(docker port scumm-portal 443/tcp 2>/dev/null || true)"
    if [[ -n "${port80}" && -n "${port443}" ]]; then
      emit_check "PASS" "scumm-portal" "running; :80 y :443 publicados"
    else
      emit_check "FAIL" "scumm-portal" "running pero falta el publish de :80 o :443"
    fi
  else
    for c in "${expected_containers[@]}"; do
      if [[ "$(docker inspect -f '{{.State.Status}}' "${c}" 2>/dev/null || printf 'missing')" == "running" ]]; then
        project_up=1
        break
      fi
    done
    if [[ "${project_up}" -eq 1 ]]; then
      emit_check "FAIL" "scumm-portal" "el proyecto está arriba y el portal no (state=${portal_state})"
    fi
  fi

  # Conectividad API interna
  local config_root bind_addr api_host
  config_root="$(read_env_var "${ENV_FILE}" "CONFIG_ROOT" "${STACK_DIR}/config")"
  bind_addr="$(read_env_var "${ENV_FILE}" "BIND_ADDR" "0.0.0.0")"
  api_host="$([[ "${bind_addr}" == "0.0.0.0" || -z "${bind_addr}" ]] && printf '127.0.0.1' || printf '%s' "${bind_addr}")"

  local prowlarr_key sonarr_key radarr_key lidarr_key
  prowlarr_key="$(extract_xml_key "${config_root}/prowlarr/config.xml")"
  sonarr_key="$(extract_xml_key "${config_root}/sonarr/config.xml")"
  radarr_key="$(extract_xml_key "${config_root}/radarr/config.xml")"
  lidarr_key="$(extract_xml_key "${config_root}/lidarr/config.xml")"

  if [[ -n "${prowlarr_key}" ]] && command -v jq >/dev/null 2>&1; then
    local p_proxies p_apps p_idx
    p_proxies="$(curl -fsS --max-time 4 -H "X-Api-Key: ${prowlarr_key}" "http://${api_host}:9696/api/v1/indexerproxy" 2>/dev/null | jq 'length' || printf 'err')"
    p_apps="$(curl -fsS --max-time 4 -H "X-Api-Key: ${prowlarr_key}" "http://${api_host}:9696/api/v1/applications" 2>/dev/null | jq 'length' || printf 'err')"
    p_idx="$(curl -fsS --max-time 4 -H "X-Api-Key: ${prowlarr_key}" "http://${api_host}:9696/api/v1/indexer" 2>/dev/null | jq 'length' || printf 'err')"
    if [[ "${p_proxies}" =~ ^[0-9]+$ && "${p_apps}" =~ ^[0-9]+$ && "${p_apps}" -ge 3 ]]; then
      emit_check "PASS" "API Prowlarr" "proxies=${p_proxies} (Byparr) | apps=${p_apps} | indexers=${p_idx}"
    else
      emit_check "WARN" "API Prowlarr" "proxies=${p_proxies} | apps=${p_apps} | indexers=${p_idx} (correr wire-arr-stack.sh)"
    fi
  else
    emit_check "WARN" "API Prowlarr" "Sin ApiKey legible o falta jq"
  fi

  check_arr_api() {
    local name="$1" port="$2" ver="$3" key="$4"
    if [[ -z "${key}" ]] || ! command -v jq >/dev/null 2>&1; then
      emit_check "WARN" "API ${name}" "Sin ApiKey legible"
      return 0
    fi
    local dc rf hl
    dc="$(curl -fsS --max-time 4 -H "X-Api-Key: ${key}" "http://${api_host}:${port}/api/${ver}/downloadclient" 2>/dev/null | jq 'length' || printf 'err')"
    rf="$(curl -fsS --max-time 4 -H "X-Api-Key: ${key}" "http://${api_host}:${port}/api/${ver}/rootfolder" 2>/dev/null | jq 'length' || printf 'err')"
    hl="$(curl -fsS --max-time 4 -H "X-Api-Key: ${key}" "http://${api_host}:${port}/api/${ver}/config/mediamanagement" 2>/dev/null | jq -r '.copyUsingHardlinks' || printf 'err')"
    if [[ "${dc}" =~ ^[0-9]+$ && "${rf}" =~ ^[0-9]+$ && "${dc}" -ge 1 && "${rf}" -ge 1 && "${hl}" == "true" ]]; then
      emit_check "PASS" "API ${name}" "clients=${dc} | rootFolders=${rf} | hardlinks=${hl}"
    else
      emit_check "WARN" "API ${name}" "clients=${dc} | rootFolders=${rf} | hardlinks=${hl}"
    fi
  }

  check_arr_api "Sonarr" "8989" "v3" "${sonarr_key}"
  check_arr_api "Radarr" "7878" "v3" "${radarr_key}"
  check_arr_api "Lidarr" "8686" "v1" "${lidarr_key}"

  if curl -fsS --max-time 4 "http://${api_host}:8080/" >/dev/null 2>&1; then
    emit_check "PASS" "API qBittorrent" "WebUI respondiendo en :8080"
  else
    emit_check "FAIL" "API qBittorrent" "Sin respuesta en http://${api_host}:8080/"
  fi

  if curl -fsSL --max-time 4 "http://${api_host}:6767/" >/dev/null 2>&1; then
    emit_check "PASS" "API Bazarr" "WebUI respondiendo en :6767"
  else
    emit_check "FAIL" "API Bazarr" "Sin respuesta en http://${api_host}:6767/"
  fi

  local port_code
  port_code="$(curl -ksS --max-time 4 -o /dev/null -w '%{http_code}' "https://${api_host}:9443/api/users/admin/check" 2>/dev/null || true)"
  port_code="${port_code:-000}"
  if [[ "${port_code}" == "204" ]]; then
    emit_check "PASS" "API Portainer" "Admin inicializado y respondiendo en :9443"
  elif [[ "${port_code}" == "000" ]]; then
    emit_check "FAIL" "API Portainer" "Sin respuesta en https://${api_host}:9443"
  else
    emit_check "WARN" "API Portainer" "Admin sin inicializar o timeout (HTTP ${port_code}; correr wire-arr-stack.sh)"
  fi

  if command -v jq >/dev/null 2>&1; then
    local jf_wiz
    jf_wiz="$(curl -fsS --max-time 4 "http://${api_host}:8096/System/Info/Public" 2>/dev/null | jq -r '.StartupWizardCompleted // "err"' 2>/dev/null || printf 'err')"
    if [[ "${jf_wiz}" == "true" ]]; then
      emit_check "PASS" "API Jellyfin" "Wizard completado y respondiendo en :8096"
    elif [[ "${jf_wiz}" == "false" ]]; then
      emit_check "WARN" "API Jellyfin" "Wizard inicial pendiente (correr wire-arr-stack.sh)"
    else
      emit_check "FAIL" "API Jellyfin" "Sin respuesta en http://${api_host}:8096/"
    fi
  fi
}

check_local_ai() {
  local compose_file="${STACK_DIR}/docker-compose.yml"
  if [[ ! -f "${compose_file}" ]]; then
    emit_check "WARN" "murray-llm compose" "No existe ${compose_file}"
    return 0
  fi

  if grep -Eq '^[[:space:]]*murray-llm:' "${compose_file}"; then
    emit_check "PASS" "murray-llm compose" "servicio presente en docker-compose.yml"
  else
    emit_check "WARN" "murray-llm compose" "servicio murray-llm ausente (correr modulo 07 / desplegar compose)"
    return 0
  fi

  if grep -Eq '127\.0\.0\.1:\$\{AI_PORT:-11435\}:8080|\$\{AI_BIND_ADDR:-127\.0\.0\.1\}:\$\{AI_PORT:-11435\}:8080' "${compose_file}"; then
    emit_check "PASS" "murray-llm bind" "loopback 11435 publicado solo en compose"
  else
    emit_check "FAIL" "murray-llm bind" "no se encontro bind loopback 11435 en compose"
  fi

  if grep -q 'docker.sock' <<<"$(grep -A 80 -E '^[[:space:]]*murray-llm:' "${compose_file}" || true)"; then
    emit_check "FAIL" "murray-llm sock" "docker.sock aparece cerca del servicio murray-llm"
  else
    emit_check "PASS" "murray-llm sock" "sin docker.sock en el servicio LLM"
  fi

  if grep -q 'restart: "no"' <<<"$(grep -A 80 -E '^[[:space:]]*murray-llm:' "${compose_file}" || true)"; then
    emit_check "PASS" "murray-llm restart" "restart: no (no revive solo)"
  else
    emit_check "WARN" "murray-llm restart" "no se confirmo restart: no"
  fi

  local llm_state
  llm_state="$(docker inspect -f '{{.State.Status}}' murray-llm 2>/dev/null || printf 'missing')"
  if [[ "${llm_state}" == "running" ]]; then
    emit_check "PASS" "murray-llm runtime" "running (invocado on-demand)"
  else
    emit_check "PASS" "murray-llm runtime" "idle (${llm_state}) — 0 MB esperado fuera de ensure-up"
  fi

  if systemctl is-active --quiet murray-llm-idle-watchdog.timer 2>/dev/null; then
    emit_check "PASS" "murray-llm watchdog" "murray-llm-idle-watchdog.timer activo"
  else
    emit_check "WARN" "murray-llm watchdog" "timer idle ausente o inactivo"
  fi

  if systemctl is-enabled --quiet murray-llm-boot-restore.service 2>/dev/null; then
    emit_check "PASS" "murray-llm boot-restore" "unit habilitada"
  else
    emit_check "WARN" "murray-llm boot-restore" "unit no habilitada"
  fi

  local paused_file="/var/lib/murray-ai/paused-containers.list"
  if [[ -s "${paused_file}" ]]; then
    if [[ "${llm_state}" == "running" ]]; then
      emit_check "PASS" "paused-containers" "solo-mode activo; lista presente"
    else
      emit_check "WARN" "paused-containers" "lista presente con murray-llm detenido (watchdog/boot-restore deberian restaurar)"
    fi
  else
    emit_check "PASS" "paused-containers" "sin contenedores pausados"
  fi
}

# Zero-wake: lee arm.json directo. Hablarle a exec.sock levantaria el broker.
# Mismo criterio que murray-demonioeh.py: mode valido y expires_at_utc en el futuro.
check_demonioeh_state() {
  local run_dir="${MURRAY_DEMONIOEH_RUN_DIR:-/run/murray-llm/demonioeh}"
  local arm_file="${run_dir}/arm.json"
  local enabled arm_state
  enabled="$(read_env_var "${ENV_FILE}" "LLM_DEMONIOEH_ENABLED" "0" || true)"
  enabled="${enabled:-0}"

  if [[ -d "${run_dir}" && ! -x "${run_dir}" ]]; then
    emit_check "WARN" "murray-demonioeh state" "${run_dir} no accesible; ejecutá audit.sh con sudo"
    return 0
  fi
  if [[ ! -e "${arm_file}" ]]; then
    emit_check "PASS" "murray-demonioeh state" "desarmado (enabled=${enabled}, 0 MB idle)"
    return 0
  fi

  arm_state="$(python3 -c '
import json
import sys
from datetime import datetime, timezone

try:
    with open(sys.argv[1], encoding="utf-8") as fh:
        arm = json.load(fh)
except OSError:
    print("unreadable")
    raise SystemExit(0)
except ValueError:
    arm = None

mode = arm.get("mode") if isinstance(arm, dict) else None
state = "disarmed"
if mode in ("supervised", "unchained"):
    try:
        expires = datetime.strptime(str(arm.get("expires_at_utc")), "%Y-%m-%dT%H:%M:%SZ")
        if expires.replace(tzinfo=timezone.utc) > datetime.now(timezone.utc):
            state = mode
    except ValueError:
        pass
print(state)
' "${arm_file}" 2>/dev/null || true)"

  case "${arm_state}" in
    disarmed)
      emit_check "PASS" "murray-demonioeh state" "desarmado (enabled=${enabled})"
      ;;
    supervised|unchained)
      emit_check "WARN" "murray-demonioeh state" "armado temporalmente mode=${arm_state}; usar murray-demonioeh disarm al terminar"
      ;;
    *)
      emit_check "WARN" "murray-demonioeh state" "no se pudo leer ${arm_file}; ejecutá audit.sh con sudo"
      ;;
  esac
}

# Zero-wake: systemctl + lectura de unit/compose. Nunca curl /api/ask/*
# (eso activaria murray-ask-api.service y romperia el idle 0 MB).
check_murray_ask_edge() {
  if systemctl is-active --quiet murray-llm-wake.socket 2>/dev/null; then
    emit_check "PASS" "murray-llm-wake.socket" "active"
  else
    emit_check "WARN" "murray-llm-wake.socket" "ausente o inactivo (host fresco o modulo 07 pendiente)"
  fi

  if systemctl is-active --quiet murray-ask-api.socket 2>/dev/null; then
    emit_check "PASS" "murray-ask-api.socket" "active"
  else
    emit_check "WARN" "murray-ask-api.socket" "ausente o inactivo (host fresco o modulo 07 pendiente)"
  fi

  if systemctl is-active --quiet murray-diag.socket 2>/dev/null; then
    emit_check "PASS" "murray-diag.socket" "active"
  else
    emit_check "WARN" "murray-diag.socket" "ausente o inactivo (host fresco o modulo 07 pendiente)"
  fi

  if systemctl is-active --quiet murray-demonioeh.socket 2>/dev/null; then
    emit_check "PASS" "murray-demonioeh.socket" "active"
  else
    emit_check "WARN" "murray-demonioeh.socket" "ausente o inactivo (host fresco o modulo 07 pendiente)"
  fi

  check_demonioeh_state

  local api_unit="/etc/systemd/system/murray-ask-api.service"
  local api_load="" api_active=""
  if command -v systemctl >/dev/null 2>&1; then
    api_load="$(systemctl show -p LoadState --value murray-ask-api.service 2>/dev/null || true)"
    api_active="$(systemctl show -p ActiveState --value murray-ask-api.service 2>/dev/null || true)"
  fi
  if [[ -z "${api_load}" || "${api_load}" == "not-found" ]]; then
    emit_check "WARN" "murray-ask-api runtime" "unit ausente (host fresco o modulo 07 pendiente)"
  elif [[ "${api_active}" == "failed" ]]; then
    emit_check "WARN" "murray-ask-api runtime" "unit failed"
  elif [[ "${api_active}" == "active" ]]; then
    emit_check "PASS" "murray-ask-api runtime" "activo on-demand"
  else
    emit_check "PASS" "murray-ask-api runtime" "inactive (0 MB idle esperado)"
  fi

  if [[ -f "${api_unit}" ]]; then
    local inacc
    inacc="$(grep -E '^InaccessiblePaths=' "${api_unit}" 2>/dev/null || true)"
    if grep -Fq 'docker.sock' <<<"${inacc}" && grep -Fq '.env' <<<"${inacc}"; then
      emit_check "PASS" "murray-ask-api sandbox" "InaccessiblePaths incluye docker.sock y .env"
    else
      emit_check "FAIL" "murray-ask-api sandbox" "InaccessiblePaths no bloquea docker.sock y .env"
    fi
  else
    emit_check "WARN" "murray-ask-api sandbox" "unit ausente; no se inspecciono InaccessiblePaths"
  fi

  local compose_file="${STACK_DIR}/docker-compose.yml"
  if [[ ! -f "${compose_file}" ]]; then
    emit_check "WARN" "scumm-portal isolation" "No existe ${compose_file}"
    return 0
  fi

  local portal_block
  portal_block="$(awk '
    /^  scumm-portal:[[:space:]]*(#.*)?$/ { in_svc=1; next }
    in_svc && (/^  [A-Za-z0-9_-]+:/ || /^[^[:space:]#]/) { exit }
    in_svc { sub(/#.*$/, ""); print }
  ' "${compose_file}")"
  if [[ -z "${portal_block//[[:space:]]/}" ]]; then
    emit_check "FAIL" "scumm-portal isolation" "bloque scumm-portal ausente en ${compose_file}"
  elif grep -Eq 'docker\.sock|/run/murray-llm/(wake|diag|demonioeh)|/run/murray-llm/?([}:[:space:]"'\'']|$)' <<<"${portal_block}"; then
    emit_check "FAIL" "scumm-portal isolation" "scumm-portal referencia docker.sock, /run/murray-llm/{wake,diag,demonioeh} o el directorio padre /run/murray-llm"
  else
    emit_check "PASS" "scumm-portal isolation" "sin docker.sock ni sockets wake/diag/demonioeh"
  fi
}

check_daily_snapshot() {
  local ai_root status_dir latest now mtime age
  ai_root="$(read_env_var "${ENV_FILE}" "AI_ROOT" "/srv/ai-kb")"
  status_dir="${ai_root}/status"
  latest="${status_dir}/latest.md"

  if systemctl is-active --quiet murray-daily-snapshot.timer 2>/dev/null; then
    emit_check "PASS" "snapshot timer" "murray-daily-snapshot.timer activo"
  else
    emit_check "WARN" "snapshot timer" "murray-daily-snapshot.timer ausente o inactivo (host fresco o modulo 07 pendiente)"
  fi

  if [[ ! -e "${latest}" ]]; then
    emit_check "WARN" "snapshot latest.md" "aun no existe ${latest} (el timer diario o --now todavia no corrio)"
    return 0
  fi

  now="$(date +%s)"
  mtime="$(stat -L -c '%Y' "${latest}" 2>/dev/null || stat -L -f '%m' "${latest}" 2>/dev/null || printf '0')"
  if [[ ! "${mtime}" =~ ^[0-9]+$ ]] || [[ "${mtime}" -eq 0 ]]; then
    emit_check "WARN" "snapshot latest.md" "no se pudo leer mtime de ${latest}"
    return 0
  fi
  age=$(( now - mtime ))
  if [[ "${age}" -lt 129600 ]]; then
    emit_check "PASS" "snapshot latest.md" "fresco (${age}s < 36h) ${latest}"
  else
    emit_check "WARN" "snapshot latest.md" "stale (${age}s >= 36h); corre sudo murray-daily-snapshot --now"
  fi
}

check_murray_ask() {
  local ai_root db_dir sessions_dir sqlite_count
  ai_root="$(read_env_var "${ENV_FILE}" "AI_ROOT" "/srv/ai-kb")"
  db_dir="${ai_root}/db"
  sessions_dir="${ai_root}/sessions/handoffs"

  if [[ -x /usr/local/bin/murray-ask ]]; then
    emit_check "PASS" "murray-ask bin" "/usr/local/bin/murray-ask ejecutable"
  else
    emit_check "WARN" "murray-ask bin" "ausente (host fresco o modulo 07 pendiente)"
  fi

  sqlite_count=0
  if [[ -d "${db_dir}" ]]; then
    sqlite_count="$(find "${db_dir}" -maxdepth 1 -type f -name '*.sqlite' 2>/dev/null | wc -l | tr -d ' ')"
  fi
  if [[ "${sqlite_count}" -gt 0 ]]; then
    emit_check "PASS" "murray-ask dbs" "${sqlite_count} sqlite en ${db_dir}"
  else
    emit_check "WARN" "murray-ask dbs" "sin ${db_dir}/*.sqlite (KB sync todavia no corrio)"
  fi

  if [[ -d "${sessions_dir}" ]]; then
    emit_check "PASS" "murray-ask handoffs" "${sessions_dir} presente"
  else
    emit_check "WARN" "murray-ask handoffs" "falta ${sessions_dir} (correr modulo 07)"
  fi
}

check_backups() {
  if systemctl is-active --quiet media-config-backup.timer 2>/dev/null; then
    emit_check "PASS" "Backup timer" "media-config-backup.timer activo"
  else
    emit_check "WARN" "Backup timer" "media-config-backup.timer inactivo"
  fi

  local state_file="/var/lib/murray-bootstrap/last-backup.status"
  if [[ -r "${state_file}" ]]; then
    local last_utc size remote
    last_utc="$(read_env_var "${state_file}" "LAST_BACKUP_UTC" "n/a")"
    size="$(read_env_var "${state_file}" "SIZE" "n/a")"
    remote="$(read_env_var "${state_file}" "REMOTE_STATUS" "disabled")"
    emit_check "PASS" "Último backup" "${last_utc} | tamaño=${size} | remote=${remote}"
  else
    emit_check "WARN" "Último backup" "Todavía no corrió el primer backup (probá: sudo systemctl start media-config-backup.service)"
  fi
}

main() {
  printf '\n%s==============================================================================%s\n' "${C_MAGENTA}${C_BOLD}" "${C_RESET}"
  printf '%s  MURRAY AUDIT — Diagnóstico Read-Only (%s)%s\n' "${C_CYAN}${C_BOLD}" "$(hostname -f 2>/dev/null || hostname)" "${C_RESET}"
  printf '%s==============================================================================%s\n' "${C_MAGENTA}${C_BOLD}" "${C_RESET}"

  printf '\n%s-- Host, Almacenamiento & Hardware --%s\n' "${C_BOLD}" "${C_RESET}"
  check_storage_and_memory
  check_hardware_and_os

  printf '\n%s-- Contenedores & Conectividad API --%s\n' "${C_BOLD}" "${C_RESET}"
  check_docker_and_apis

  printf '\n%s-- Local LLM (murray-llm, 0 MB idle) --%s\n' "${C_BOLD}" "${C_RESET}"
  check_local_ai
  check_murray_ask_edge
  check_daily_snapshot
  check_murray_ask

  printf '\n%s-- Backups (BigWhoop) --%s\n' "${C_BOLD}" "${C_RESET}"
  check_backups

  printf '\n%s------------------------------------------------------------------------------%s\n' "${C_MAGENTA}" "${C_RESET}"
  printf '  Resultado: %s%d PASS%s | %s%d WARN%s | %s%d FAIL%s\n' \
    "${C_GREEN}${C_BOLD}" "${PASS_COUNT}" "${C_RESET}" \
    "${C_YELLOW}${C_BOLD}" "${WARN_COUNT}" "${C_RESET}" \
    "${C_RED}${C_BOLD}" "${FAIL_COUNT}" "${C_RESET}"
  printf '%s------------------------------------------------------------------------------%s\n\n' "${C_MAGENTA}" "${C_RESET}"

  if [[ "${FAIL_COUNT}" -gt 0 ]]; then
    exit 1
  fi
}

main "$@"

