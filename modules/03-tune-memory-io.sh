#!/usr/bin/env bash
# ==============================================================================
# Módulo 03: Tuning de RAM, I/O para HDD mecánico (1 TB + 24 GB RAM) y S.M.A.R.T.
# - Configura /etc/sysctl.d/99-homeserver.conf
# - Dimensiona /dev/shm en /etc/fstab (por defecto 10G en hosts >=20 GiB RAM)
# - Habilita y arranca smartd para monitoreo de salud del HDD
# Idempotente: puede ejecutarse múltiples veces sin duplicar entradas.
# ==============================================================================
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a

readonly SYSCTL_FILE="/etc/sysctl.d/99-homeserver.conf"
readonly FSTAB_FILE="/etc/fstab"

log_info() {
  printf '[INFO]  %s\n' "$*"
}

log_warn() {
  printf '[WARN]  %s\n' "$*" >&2
}

require_root() {
  if [[ "${EUID}" -ne 0 ]]; then
    printf '[ERROR] Este módulo debe ejecutarse como root.\n' >&2
    exit 1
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

configure_sysctl() {
  local tmp_sysctl
  tmp_sysctl="$(mktemp)"
  cat <<'EOF' > "${tmp_sysctl}"
# Tuning para servidor casero headless (24 GB RAM + HDD mecánico)
# Prioriza retención de dentry/inode cache en RAM y reduce presión de swap/I/O

vm.swappiness = 10
vm.vfs_cache_pressure = 50
vm.dirty_background_ratio = 5
vm.dirty_ratio = 10
fs.inotify.max_user_watches = 524288
EOF

  if [[ -f "${SYSCTL_FILE}" ]] && cmp -s "${tmp_sysctl}" "${SYSCTL_FILE}"; then
    rm -f "${tmp_sysctl}"
    log_info "${SYSCTL_FILE} ya contiene la configuración esperada."
  else
    install -d -m 0755 /etc/sysctl.d
    install -m 0644 "${tmp_sysctl}" "${SYSCTL_FILE}"
    rm -f "${tmp_sysctl}"
    log_info "Archivo sysctl actualizado: ${SYSCTL_FILE}"
  fi

  sysctl -p "${SYSCTL_FILE}" >/dev/null
  log_info "Parámetros sysctl aplicados (swappiness=10, vfs_cache_pressure=50)."
}

determine_shm_size() {
  if [[ -n "${SHM_SIZE:-}" ]]; then
    printf '%s\n' "${SHM_SIZE}"
    return 0
  fi

  local mem_total_kb
  mem_total_kb="$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)"
  # Si el equipo tiene >= 20 GiB de RAM (ej: Lenovo con 24 GB), asignar 10G a /dev/shm
  if [[ "${mem_total_kb}" -ge 20971520 ]]; then
    printf '10G\n'
  else
    # Fallback proporcional (40% de RAM, mínimo 512M) para pruebas en VMs más chicas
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
    # Asegurar salto de línea final antes de anexar
    if [[ -s "${tmp_fstab}" ]] && [[ -n "$(tail -c 1 "${tmp_fstab}" || true)" ]]; then
      printf '\n' >> "${tmp_fstab}"
    fi
    {
      printf '# Transcoding temporal en RAM para Plex/Jellyfin (sin I/O en HDD)\n'
      printf '%s\n' "${desired_line}"
    } >> "${tmp_fstab}"
  fi

  if cmp -s "${tmp_fstab}" "${FSTAB_FILE}"; then
    rm -f "${tmp_fstab}"
    log_info "/etc/fstab ya tiene /dev/shm configurado con size=${target_size}."
  else
    install -m 0644 "${tmp_fstab}" "${FSTAB_FILE}"
    rm -f "${tmp_fstab}"
    log_info "/etc/fstab actualizado con /dev/shm (${target_size})."
  fi

  systemctl daemon-reload
  if mountpoint -q /dev/shm; then
    mount -o remount /dev/shm
  else
    mount /dev/shm
  fi

  log_info "Estado actual de /dev/shm:"
  df -h /dev/shm
}

configure_smartd() {
  if ! is_pkg_installed "smartmontools"; then
    log_info "Instalando smartmontools..."
    apt-get update -qq
    apt-get install -y --no-install-recommends smartmontools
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
    printf '%s\n' "${scan_output}"
  fi

  if systemctl restart "${smart_unit}" 2>/dev/null; then
    log_info "Servicio S.M.A.R.T. activo y habilitado (${smart_unit})."
  else
    if [[ -z "${scan_output}" ]]; then
      log_warn "No se detectaron discos compatibles con S.M.A.R.T. (¿entorno virtual?); ${smart_unit} quedó habilitado para arranque."
    else
      log_warn "smartctl detectó dispositivos pero ${smart_unit} no pudo iniciar; revisá 'journalctl -u ${smart_unit}'."
    fi
  fi
}

main() {
  require_root
  log_info "Aplicando tuning de RAM, I/O y monitoreo S.M.A.R.T...."

  configure_sysctl
  configure_dev_shm
  configure_smartd

  log_info "Módulo 03 (Memory, I/O & S.M.A.R.T.) finalizado."
}

main "$@"
