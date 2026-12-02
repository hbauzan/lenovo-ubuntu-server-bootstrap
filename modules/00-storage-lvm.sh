#!/usr/bin/env bash
# ==============================================================================
# Módulo 00: Auto-expansión del volumen LVM raíz (+100%FREE)
# "La X nunca marca el lugar... salvo cuando Ubuntu deja 830 GB sin asignar."
# Idempotente y seguro en hosts sin LVM (VPS cloud, partición raw).
# ==============================================================================
set -euo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="${BOOTSTRAP_ROOT:-$(cd "${SCRIPT_DIR}/.." && pwd)}"
# shellcheck source=../lib/murray-ui.sh
source "${REPO_ROOT}/lib/murray-ui.sh"

expand_root_lvm() {
  if ! command -v findmnt >/dev/null 2>&1; then
    log_warn "No se encontró 'findmnt'; omitiendo inspección LVM."
    return 0
  fi

  local root_src
  root_src="$(findmnt -n -o SOURCE / 2>/dev/null || true)"
  if [[ -z "${root_src}" ]]; then
    log_warn "No se pudo determinar el dispositivo raíz de /."
    return 0
  fi

  log_info "Dispositivo raíz detectado: ${root_src}"

  if ! command -v lvs >/dev/null 2>&1 || ! command -v vgs >/dev/null 2>&1; then
    log_info "Herramientas LVM (lvs/vgs) no presentes; asumiendo particionado no-LVM (omitido)."
    return 0
  fi

  local vg_name
  vg_name="$(lvs --noheadings -o vg_name "${root_src}" 2>/dev/null | tr -d '[:space:]' || true)"
  if [[ -z "${vg_name}" ]]; then
    log_info "${root_src} no es un volumen lógico LVM; nada que expandir."
    return 0
  fi

  local free_extents free_size
  free_extents="$(vgs --noheadings -o vg_free_count "${vg_name}" 2>/dev/null | tr -d '[:space:]' || printf '0')"
  free_size="$(vgs --noheadings -o vg_free "${vg_name}" 2>/dev/null | tr -d '[:space:]' || printf '0')"

  if [[ ! "${free_extents}" =~ ^[0-9]+$ ]] || [[ "${free_extents}" -eq 0 ]]; then
    log_ok "El Volume Group '${vg_name}' ya no tiene extents libres; '/' ocupa el 100% disponible."
    df -h / >&2
    return 0
  fi

  log_info "Se detectaron ${free_extents} extents libres (${free_size}) en VG '${vg_name}'."
  if is_dry_run; then
    log_dry "Ejecutaría: lvextend -l +100%FREE -r ${root_src}"
    return 0
  fi

  log_info "Expandiendo ${root_src} y redimensionando el filesystem en caliente..."
  lvextend -l +100%FREE -r "${root_src}"
  log_ok "Volumen raíz expandido correctamente. Espacio actual en '/':"
  df -h / >&2
}

main() {
  require_root
  log_info "Inspeccionando almacenamiento LVM raíz..."
  expand_root_lvm
  log_ok "Módulo 00 (Storage LVM) finalizado."
}

main "$@"

