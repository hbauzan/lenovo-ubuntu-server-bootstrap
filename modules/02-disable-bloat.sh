#!/usr/bin/env bash
# ==============================================================================
# Módulo 02: Limpieza de servicios innecesarios en segundo plano
# - Desactiva y enmascara cloud-init de forma limpia (salvo KEEP_CLOUD_INIT=1)
# - Detiene y deshabilita multipathd y apport para evitar I/O inútil en HDD
# - Resetea unidades fallidas para mantener `systemctl --failed` en 0
# "El Tendero de Mêlée tarda una eternidad cruzando el bosque; tu boot no."
# ==============================================================================
set -euo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="${BOOTSTRAP_ROOT:-$(cd "${SCRIPT_DIR}/.." && pwd)}"
# shellcheck source=../lib/murray-ui.sh
source "${REPO_ROOT}/lib/murray-ui.sh"

KEEP_CLOUD_INIT="${KEEP_CLOUD_INIT:-0}"

# Unidades cloud-init en Ubuntu 22.04 / 24.04+ (enmascaramos solo las que existan)
readonly CLOUD_INIT_UNITS=(
  "cloud-init-main.service"
  "cloud-init-local.service"
  "cloud-init-network.service"
  "cloud-init.service"
  "cloud-config.service"
  "cloud-final.service"
)

# Orden intencional: detener sockets/paths/timers antes que sus servicios
readonly BLOAT_UNITS=(
  "multipathd.socket"
  "multipathd.service"
  "apport-autoreport.path"
  "apport-autoreport.timer"
  "apport.service"
)

disable_and_mask_cloud_init() {
  if [[ "${KEEP_CLOUD_INIT}" == "1" ]]; then
    log_info "KEEP_CLOUD_INIT=1 activo (perfil VPS/nube); conservando cloud-init intacto."
    return 0
  fi

  if is_dry_run; then
    log_dry "Crearía /etc/cloud/cloud-init.disabled y enmascararía unidades cloud-init presentes."
    return 0
  fi

  install -d -m 0755 /etc/cloud
  if [[ -f /etc/cloud/cloud-init.disabled ]]; then
    log_ok "cloud-init ya estaba desactivado (/etc/cloud/cloud-init.disabled)."
  else
    touch /etc/cloud/cloud-init.disabled
    log_ok "cloud-init desactivado vía /etc/cloud/cloud-init.disabled."
  fi

  local unit
  for unit in "${CLOUD_INIT_UNITS[@]}"; do
    if unit_exists "${unit}"; then
      if systemctl is-active --quiet "${unit}"; then
        systemctl stop "${unit}" >/dev/null 2>&1 || true
      fi
      local state
      state="$(systemctl is-enabled "${unit}" 2>/dev/null || true)"
      if [[ "${state}" != "masked" ]]; then
        systemctl mask "${unit}" >/dev/null 2>&1 || true
        log_ok "Unidad enmascarada: ${unit}"
      else
        log_info "Unidad ya enmascarada: ${unit}"
      fi
    fi
  done
}

disable_unit() {
  local unit="$1"
  if ! unit_exists "${unit}"; then
    log_info "Unidad no presente en el sistema (omitida): ${unit}"
    return 0
  fi

  if is_dry_run; then
    log_dry "Detendría y deshabilitaría ${unit}."
    return 0
  fi

  if systemctl is-active --quiet "${unit}"; then
    systemctl stop "${unit}" >/dev/null 2>&1 || true
    log_info "Unidad detenida: ${unit}"
  fi

  if systemctl is-enabled --quiet "${unit}" 2>/dev/null; then
    systemctl disable "${unit}" >/dev/null 2>&1 || true
    log_ok "Unidad deshabilitada: ${unit}"
  else
    log_info "Unidad ya deshabilitada: ${unit}"
  fi
}

reset_failed_units() {
  if is_dry_run; then
    log_dry "Ejecutaría systemctl daemon-reload && systemctl reset-failed."
    return 0
  fi

  systemctl daemon-reload
  systemctl reset-failed || true

  local failed_count
  failed_count="$(systemctl --failed --no-legend 2>/dev/null | grep -c . || true)"
  if [[ "${failed_count}" -eq 0 ]]; then
    log_ok "systemctl --failed limpio (0 unidades fallidas)."
  else
    log_warn "Aún hay ${failed_count} unidad(es) en estado failed; revisá 'systemctl --failed'."
  fi
}

main() {
  require_root
  log_info "Desactivando servicios innecesarios en segundo plano..."

  disable_and_mask_cloud_init

  local unit
  for unit in "${BLOAT_UNITS[@]}"; do
    disable_unit "${unit}"
  done

  reset_failed_units
  log_ok "Módulo 02 (Disable bloat) finalizado."
}

main "$@"
