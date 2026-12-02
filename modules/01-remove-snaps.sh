#!/usr/bin/env bash
# ==============================================================================
# Módulo 01: Eliminación total y bloqueo permanente de Snap / snapd
# "Los caníbales vegetarianos de Monkey Island exigen cero colesterol y cero Snap."
# Idempotente: puede ejecutarse múltiples veces sin errores.
# ==============================================================================
set -euo pipefail
IFS=$'\n\t'

export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="${BOOTSTRAP_ROOT:-$(cd "${SCRIPT_DIR}/.." && pwd)}"
# shellcheck source=../lib/murray-ui.sh
source "${REPO_ROOT}/lib/murray-ui.sh"

readonly NOSNAP_PREF_FILE="/etc/apt/preferences.d/nosnap.pref"
readonly SNAP_UNITS=(
  "snapd.service"
  "snapd.socket"
  "snapd.seeded.service"
  "snapd.apparmor.service"
  "snapd.autoimport.service"
  "snapd.core-fixup.service"
  "snapd.failure.service"
  "snapd.recovery-chooser-trigger.service"
  "snapd.snap-repair.timer"
)

remove_installed_snaps() {
  if ! command -v snap >/dev/null 2>&1; then
    return 0
  fi

  local pass snap_name
  for pass in 1 2 3; do
    local -a snaps=()
    while IFS= read -r snap_name; do
      [[ -n "${snap_name}" ]] && snaps+=("${snap_name}")
    done < <(snap list 2>/dev/null | awk 'NR>1 {print $1}' || true)

    if [[ "${#snaps[@]}" -eq 0 ]]; then
      break
    fi

    if is_dry_run; then
      log_dry "Eliminaría snaps instalados: $(join_spaces "${snaps[@]}")"
      return 0
    fi

    log_info "Eliminando snaps instalados (pasada ${pass}): $(join_spaces "${snaps[@]}")"
    for snap_name in "${snaps[@]}"; do
      snap remove --purge "${snap_name}" >/dev/null 2>&1 || true
    done
  done
}

stop_and_disable_snapd_units() {
  local unit
  for unit in "${SNAP_UNITS[@]}"; do
    if unit_exists "${unit}"; then
      if is_dry_run; then
        log_dry "Detendría y deshabilitaría ${unit}"
        continue
      fi
      if systemctl is-active --quiet "${unit}"; then
        systemctl stop "${unit}" || true
      fi
      if systemctl is-enabled --quiet "${unit}" 2>/dev/null; then
        systemctl disable "${unit}" >/dev/null 2>&1 || true
      fi
    fi
  done
}

unmount_snap_mounts() {
  local mnt
  while IFS= read -r mnt; do
    if [[ -n "${mnt}" ]]; then
      if is_dry_run; then
        log_dry "Desmontaría punto residual: ${mnt}"
        continue
      fi
      log_info "Desmontando punto de montaje residual: ${mnt}"
      umount -lf "${mnt}" || true
    fi
  done < <(awk '$2 ~ /^\/snap(\/|$)/ {print $2}' /proc/mounts 2>/dev/null | sort -r || true)
}

purge_snap_packages() {
  local -a to_purge=()
  local pkg
  for pkg in snapd gnome-software-plugin-snap; do
    if is_pkg_installed "${pkg}"; then
      to_purge+=("${pkg}")
    fi
  done

  if [[ "${#to_purge[@]}" -gt 0 ]]; then
    if is_dry_run; then
      log_dry "Purgaría paquetes: $(join_spaces "${to_purge[@]}")"
      return 0
    fi
    ensure_apt_healthy
    log_info "Purgando paquetes Snap: $(join_spaces "${to_purge[@]}")"
    apt-get purge -y "${to_purge[@]}"
    apt-get autoremove -y --purge
  else
    log_ok "snapd ya no está instalado."
  fi
}

clean_snap_directories() {
  local dir
  local -a static_dirs=(
    "/snap"
    "/var/snap"
    "/var/lib/snapd"
    "/var/cache/snapd"
    "/root/snap"
  )

  for dir in "${static_dirs[@]}"; do
    if [[ -e "${dir}" ]]; then
      if is_dry_run; then
        log_dry "Borraría directorio residual: ${dir}"
      else
        log_info "Eliminando residuos en disco: ${dir}"
        rm -rf "${dir}"
      fi
    fi
  done

  shopt -s nullglob
  for dir in /home/*/snap; do
    if [[ -e "${dir}" ]]; then
      if is_dry_run; then
        log_dry "Borraría directorio residual de usuario: ${dir}"
      else
        log_info "Eliminando residuos de usuario: ${dir}"
        rm -rf "${dir}"
      fi
    fi
  done
  shopt -u nullglob
}

write_nosnap_pin() {
  local tmp_pref
  tmp_pref="$(mktemp)"
  cat <<'EOF' > "${tmp_pref}"
Package: snapd
Pin: release a=*
Pin-Priority: -10
EOF

  if [[ -f "${NOSNAP_PREF_FILE}" ]] && cmp -s "${tmp_pref}" "${NOSNAP_PREF_FILE}"; then
    rm -f "${tmp_pref}"
    log_ok "Bloqueo APT (${NOSNAP_PREF_FILE}) ya está configurado."
  else
    if is_dry_run; then
      rm -f "${tmp_pref}"
      log_dry "Escribiría pin negativo en ${NOSNAP_PREF_FILE}."
      return 0
    fi
    install -d -m 0755 /etc/apt/preferences.d
    install -m 0644 "${tmp_pref}" "${NOSNAP_PREF_FILE}"
    rm -f "${tmp_pref}"
    log_ok "Bloqueo APT creado en ${NOSNAP_PREF_FILE} (Pin-Priority: -10)."
  fi
}

main() {
  require_root
  log_info "Iniciando exterminio y bloqueo permanente de Snap..."

  remove_installed_snaps
  stop_and_disable_snapd_units
  unmount_snap_mounts
  purge_snap_packages
  clean_snap_directories
  write_nosnap_pin

  log_ok "Módulo 01 (Snap removal & pin) finalizado."
}

main "$@"
