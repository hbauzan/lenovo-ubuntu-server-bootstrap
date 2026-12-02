#!/usr/bin/env bash
# ==============================================================================
# Lenovo Ideapad 320-15IKB — Ubuntu Server LTS Headless Bootstrap
# Orquestador principal (idempotente).
# Uso remoto:
#   curl -fsSL https://raw.githubusercontent.com/hbauzan/lenovo-ubuntu-server-bootstrap/main/install.sh | sudo bash
# Uso local:
#   sudo bash install.sh
# ==============================================================================
set -euo pipefail

REPO_OWNER="${REPO_OWNER:-hbauzan}"
REPO_NAME="${REPO_NAME:-lenovo-ubuntu-server-bootstrap}"
REPO_BRANCH="${REPO_BRANCH:-main}"
REPO_URL="${REPO_URL:-https://github.com/${REPO_OWNER}/${REPO_NAME}.git}"

export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a

readonly BASE_PACKAGES=(
  curl
  ca-certificates
  gnupg
  git
  htop
  iotop
  ncdu
  smartmontools
  ufw
)

readonly MODULES=(
  "01-remove-snaps.sh"
  "02-disable-bloat.sh"
  "03-tune-memory-io.sh"
  "04-setup-docker.sh"
)

TMP_WORKDIR=""

log_info() {
  printf '[INFO]  %s\n' "$*"
}

log_warn() {
  printf '[WARN]  %s\n' "$*" >&2
}

log_error() {
  printf '[ERROR] %s\n' "$*" >&2
}

cleanup() {
  if [[ -n "${TMP_WORKDIR}" && -d "${TMP_WORKDIR}" ]]; then
    rm -rf "${TMP_WORKDIR}"
  fi
}
trap cleanup EXIT

require_root() {
  if [[ "${EUID}" -ne 0 ]]; then
    log_error "Este script debe ejecutarse como root (ej: sudo bash o curl ... | sudo bash)."
    exit 1
  fi
}

require_ubuntu() {
  if [[ ! -r /etc/os-release ]]; then
    log_error "No se pudo leer /etc/os-release para validar el sistema operativo."
    exit 1
  fi
  # shellcheck source=/dev/null
  source /etc/os-release
  if [[ "${ID:-}" != "ubuntu" ]]; then
    log_error "Sistema detectado: '${ID:-desconocido}'. Este bootstrap está diseñado para Ubuntu Server LTS."
    exit 1
  fi
  log_info "Sistema verificado: ${PRETTY_NAME:-Ubuntu}"
}

install_base_packages() {
  log_info "Actualizando índices apt e instalando paquetes base mínimos..."
  apt-get update -qq
  apt-get install -y --no-install-recommends \
    -o Dpkg::Options::="--force-confdef" \
    -o Dpkg::Options::="--force-confold" \
    "${BASE_PACKAGES[@]}"
}

resolve_bootstrap_root() {
  local script_path="${BASH_SOURCE[0]:-}"
  if [[ -n "${script_path}" && -f "${script_path}" ]]; then
    local candidate_dir
    candidate_dir="$(cd "$(dirname "${script_path}")" && pwd)"
    if [[ -d "${candidate_dir}/modules" ]]; then
      BOOTSTRAP_ROOT="${candidate_dir}"
      return 0
    fi
  fi

  TMP_WORKDIR="$(mktemp -d /tmp/lenovo-bootstrap.XXXXXX)"
  log_info "Ejecución vía pipe detectada; clonando ${REPO_URL} (${REPO_BRANCH}) en directorio temporal..."
  git clone --quiet --depth 1 --branch "${REPO_BRANCH}" "${REPO_URL}" "${TMP_WORKDIR}/repo"
  BOOTSTRAP_ROOT="${TMP_WORKDIR}/repo"
}

main() {
  require_root
  require_ubuntu

  export TARGET_USER="${TARGET_USER:-${SUDO_USER:-}}"

  install_base_packages

  resolve_bootstrap_root
  export BOOTSTRAP_ROOT

  log_info "Directorio de trabajo del bootstrap: ${BOOTSTRAP_ROOT}"
  if [[ -n "${TARGET_USER}" && "${TARGET_USER}" != "root" ]]; then
    log_info "Usuario principal detectado: ${TARGET_USER}"
  else
    log_warn "No se detectó un usuario no-root vía \$SUDO_USER (ejecutado directamente como root)."
  fi

  local module
  local module_path
  for module in "${MODULES[@]}"; do
    module_path="${BOOTSTRAP_ROOT}/modules/${module}"
    if [[ ! -f "${module_path}" ]]; then
      log_error "No se encontró el módulo requerido: ${module_path}"
      exit 1
    fi
    log_info "============================================================"
    log_info "Ejecutando módulo: ${module}"
    log_info "============================================================"
    bash "${module_path}"
  done

  log_info "============================================================"
  log_info "Bootstrap completado correctamente."
  log_info "Recordá reiniciar la sesión SSH (o ejecutar 'newgrp docker') para usar Docker sin sudo."
  log_info "============================================================"
}

main "$@"
