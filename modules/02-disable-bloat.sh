#!/usr/bin/env bash
# ==============================================================================
# Módulo 02: Limpieza de servicios innecesarios en segundo plano
# - Desactiva cloud-init (/etc/cloud/cloud-init.disabled)
# - Detiene y deshabilita multipathd.socket, multipathd.service y apport.service
# Idempotente: puede ejecutarse múltiples veces sin errores.
# ==============================================================================
set -euo pipefail

# Orden intencional: detener sockets antes que sus servicios asociados
readonly BLOAT_UNITS=(
  "multipathd.socket"
  "multipathd.service"
  "apport.service"
)

log_info() {
  printf '[INFO]  %s\n' "$*"
}

require_root() {
  if [[ "${EUID}" -ne 0 ]]; then
    printf '[ERROR] Este módulo debe ejecutarse como root.\n' >&2
    exit 1
  fi
}

unit_exists() {
  local unit="$1"
  systemctl list-unit-files --no-legend -- "${unit}" 2>/dev/null | awk '{print $1}' | grep -Fxq "${unit}"
}

disable_cloud_init() {
  install -d -m 0755 /etc/cloud
  if [[ -f /etc/cloud/cloud-init.disabled ]]; then
    log_info "cloud-init ya se encontraba desactivado (/etc/cloud/cloud-init.disabled)."
  else
    touch /etc/cloud/cloud-init.disabled
    log_info "cloud-init desactivado vía /etc/cloud/cloud-init.disabled."
  fi
}

disable_unit() {
  local unit="$1"
  if ! unit_exists "${unit}"; then
    log_info "Unidad no presente en el sistema (omitida): ${unit}"
    return 0
  fi

  if systemctl is-active --quiet "${unit}"; then
    systemctl stop "${unit}"
    log_info "Unidad detenida: ${unit}"
  fi

  if systemctl is-enabled --quiet "${unit}" 2>/dev/null; then
    systemctl disable "${unit}" >/dev/null 2>&1 || true
    log_info "Unidad deshabilitada: ${unit}"
  else
    log_info "Unidad ya deshabilitada: ${unit}"
  fi
}

main() {
  require_root
  log_info "Desactivando servicios innecesarios para servidor casero..."

  disable_cloud_init

  local unit
  for unit in "${BLOAT_UNITS[@]}"; do
    disable_unit "${unit}"
  done

  log_info "Módulo 02 (Disable bloat) finalizado."
}

main "$@"
