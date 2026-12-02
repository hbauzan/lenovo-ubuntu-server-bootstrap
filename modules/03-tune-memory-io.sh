#!/usr/bin/env bash
# ==============================================================================
# Módulo 03: Tuning de RAM, I/O para HDD mecánico, /dev/shm dinámico y S.M.A.R.T.
# - Drop-in /etc/sysctl.d/99-homeserver.conf
# - /dev/shm en /etc/fstab (50% RAM usable, tope 10G; ej. 18Gi -> 9G) + remount vivo
# - Habilita y arranca smartd para vigilar salud del HDD mecánico
# "Un disco mecánico sin S.M.A.R.T. ni tuning es como zarpar en el Monito de Mar."
# ==============================================================================
set -euo pipefail
IFS=$'\n\t'

export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="${BOOTSTRAP_ROOT:-$(cd "${SCRIPT_DIR}/.." && pwd)}"
# shellcheck source=../lib/murray-ui.sh
source "${REPO_ROOT}/lib/murray-ui.sh"

readonly SYSCTL_FILE="/etc/sysctl.d/99-homeserver.conf"
readonly FSTAB_FILE="/etc/fstab"

configure_sysctl() {
  local tmp_sysctl
  tmp_sysctl="$(mktemp)"
  cat <<'EOF' > "${tmp_sysctl}"
# Tuning RAM-first y proteccion de HDD mecanico (Homelab <-> Cloud VPS)
# Retiene cache de inodos/directorios en RAM y evita rafagas de escritura sucia

vm.swappiness = 10
vm.vfs_cache_pressure = 50
vm.dirty_background_ratio = 5
vm.dirty_ratio = 10
fs.inotify.max_user_watches = 524288

# Endurecimiento basico de red
net.ipv4.tcp_syncookies = 1
net.ipv4.conf.all.rp_filter = 1
net.ipv4.conf.default.rp_filter = 1
EOF

  if [[ -f "${SYSCTL_FILE}" ]] && cmp -s "${tmp_sysctl}" "${SYSCTL_FILE}"; then
    rm -f "${tmp_sysctl}"
    log_ok "${SYSCTL_FILE} ya contiene la configuración esperada."
  else
    if is_dry_run; then
      rm -f "${tmp_sysctl}"
      log_dry "Actualizaría ${SYSCTL_FILE} y aplicaría sysctl -p."
      return 0
    fi
    install -d -m 0755 /etc/sysctl.d
    install -m 0644 "${tmp_sysctl}" "${SYSCTL_FILE}"
    rm -f "${tmp_sysctl}"
    log_ok "Archivo sysctl actualizado: ${SYSCTL_FILE}"
  fi

  if ! is_dry_run; then
    sysctl -p "${SYSCTL_FILE}" >/dev/null
    log_ok "Parámetros sysctl aplicados (swappiness=10, vfs_cache_pressure=50, inotify=524288)."
  fi
}

determine_shm_size() {
  if [[ -n "${SHM_SIZE:-}" ]]; then
    printf '%s\n' "${SHM_SIZE}"
    return 0
  fi

  local mem_total_kb
  mem_total_kb="$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)"
  # 50% de la RAM usable redondeado a GiB enteros, acotado entre 1G y 10G.
  # Ejemplos: 18Gi reales (Lenovo con reserva iGPU) -> 9G; >=20Gi -> 10G; VPS 4Gi -> 2G.
  local half_gb=$(( (mem_total_kb / 2) / 1048576 ))
  if [[ "${half_gb}" -ge 10 ]]; then
    printf '10G\n'
  elif [[ "${half_gb}" -ge 1 ]]; then
    printf '%sG\n' "${half_gb}"
  else
    local mem_mb shm_mb
    mem_mb=$(( mem_total_kb / 1024 ))
    shm_mb=$(( mem_mb * 40 / 100 ))
    if [[ "${shm_mb}" -lt 512 ]]; then
      shm_mb=512
    fi
    printf '%sM\n' "${shm_mb}"
  fi
}

configure_dev_shm() {
  local target_size
  target_size="$(determine_shm_size)"
  local desired_line="tmpfs /dev/shm tmpfs defaults,nosuid,nodev,size=${target_size} 0 0"

  if [[ ! -f "${FSTAB_FILE}" ]]; then
    log_warn "No existe ${FSTAB_FILE}; omitiendo configuración persistente de /dev/shm."
    return 0
  fi

  if is_dry_run; then
    log_dry "Configuraría /dev/shm en ${FSTAB_FILE} con size=${target_size} y haría mount -o remount /dev/shm."
    return 0
  fi

  if [[ ! -f "${FSTAB_FILE}.bak" ]]; then
    cp -a "${FSTAB_FILE}" "${FSTAB_FILE}.bak"
  fi

  local tmp_fstab
  tmp_fstab="$(mktemp)"

  if awk '$1 !~ /^#/ && $2 == "/dev/shm" {found=1} END {exit !found}' "${FSTAB_FILE}"; then
    awk -v newline="${desired_line}" '
      $1 !~ /^#/ && $2 == "/dev/shm" {
        if (!replaced) {
          print newline
          replaced = 1
        }
        next
      }
      { print }
    ' "${FSTAB_FILE}" > "${tmp_fstab}"
  else
    cp "${FSTAB_FILE}" "${tmp_fstab}"
    if [[ -s "${tmp_fstab}" ]] && [[ -n "$(tail -c 1 "${tmp_fstab}" || true)" ]]; then
      printf '\n' >> "${tmp_fstab}"
    fi
    {
      printf '# Transcoding temporal en RAM para Jellyfin/Plex (sin I/O en HDD)\n'
      printf '%s\n' "${desired_line}"
    } >> "${tmp_fstab}"
  fi

  if cmp -s "${tmp_fstab}" "${FSTAB_FILE}"; then
    rm -f "${tmp_fstab}"
    log_ok "/etc/fstab ya tiene /dev/shm configurado con size=${target_size}."
  else
    install -m 0644 "${tmp_fstab}" "${FSTAB_FILE}"
    rm -f "${tmp_fstab}"
    log_ok "/etc/fstab actualizado con /dev/shm (${target_size})."
  fi

  systemctl daemon-reload
  if mountpoint -q /dev/shm; then
    mount -o remount /dev/shm
  else
    mount /dev/shm
  fi

  log_info "Estado en vivo de /dev/shm (sin reiniciar):"
  df -h /dev/shm >&2
}

configure_smartd() {
  if ! is_pkg_installed "smartmontools"; then
    if is_dry_run; then
      log_dry "Instalaría smartmontools (--no-install-recommends)."
      return 0
    fi
    ensure_apt_healthy
    log_info "Instalando smartmontools..."
    apt-get update -qq
    apt-get install -y --no-install-recommends smartmontools
  fi

  if is_dry_run; then
    log_dry "Habilitaría y arrancaría smartd.service."
    return 0
  fi

  if [[ -f /etc/default/smartmontools ]]; then
    if grep -Eq '^[#[:space:]]*start_smartd=' /etc/default/smartmontools; then
      sed -i -E 's/^[#[:space:]]*start_smartd=.*/start_smartd=yes/' /etc/default/smartmontools
    else
      printf '\nstart_smartd=yes\n' >> /etc/default/smartmontools
    fi
  fi

  local smart_unit=""
  if unit_exists "smartd.service"; then
    smart_unit="smartd.service"
  elif unit_exists "smartmontools.service"; then
    smart_unit="smartmontools.service"
  fi

  if [[ -z "${smart_unit}" ]]; then
    log_warn "No se encontró unidad systemd para smartd/smartmontools."
    return 0
  fi

  systemctl enable "${smart_unit}" >/dev/null 2>&1 || true

  local scan_output
  scan_output="$(smartctl --scan 2>/dev/null || true)"
  if [[ -n "${scan_output}" ]]; then
    log_info "Discos detectados por smartctl:"
    printf '%s\n' "${scan_output}" >&2
  fi

  if systemctl restart "${smart_unit}" 2>/dev/null; then
    log_ok "Servicio S.M.A.R.T. activo y habilitado (${smart_unit})."
  else
    if [[ -z "${scan_output}" ]]; then
      log_warn "No se detectaron discos compatibles con S.M.A.R.T. (¿entorno virtual?); ${smart_unit} quedó habilitado."
    else
      log_warn "smartctl detectó dispositivos pero ${smart_unit} no pudo iniciar; revisá 'journalctl -u ${smart_unit}'."
    fi
  fi
}

main() {
  require_root
  log_info "Aplicando tuning de RAM, I/O para HDD y monitoreo S.M.A.R.T...."

  configure_sysctl
  configure_dev_shm
  configure_smartd

  log_ok "Módulo 03 (Memory, I/O & S.M.A.R.T.) finalizado."
}

main "$@"
