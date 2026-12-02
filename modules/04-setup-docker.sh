#!/usr/bin/env bash
# ==============================================================================
# Módulo 04: Docker Engine oficial (apt) + estructura base de directorios
# - Instala docker-ce, docker-ce-cli, containerd.io, buildx y compose plugin
# - Agrega al usuario principal ($SUDO_USER) al grupo docker
# - Crea /opt/stacks y /srv/media/{downloads,movies,tv,config}
# - Copia plantilla stacks/media-base si aún no existe en /opt/stacks
# Idempotente: no sobrescribe docker-compose.yml ni .env ya existentes.
# ==============================================================================
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a

readonly CONFLICTING_PACKAGES=(
  docker.io
  docker-doc
  docker-compose
  docker-compose-v2
  podman-docker
  containerd
  runc
)

readonly DOCKER_PACKAGES=(
  docker-ce
  docker-ce-cli
  containerd.io
  docker-buildx-plugin
  docker-compose-plugin
)

readonly DOCKER_KEYRING="/etc/apt/keyrings/docker.asc"
readonly DOCKER_LIST="/etc/apt/sources.list.d/docker.list"
readonly DOCKER_DAEMON_JSON="/etc/docker/daemon.json"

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

remove_conflicting_packages() {
  local -a to_remove=()
  local pkg
  for pkg in "${CONFLICTING_PACKAGES[@]}"; do
    if is_pkg_installed "${pkg}"; then
      to_remove+=("${pkg}")
    fi
  done

  if [[ "${#to_remove[@]}" -gt 0 ]]; then
    log_info "Removiendo paquetes Docker no oficiales en conflicto: ${to_remove[*]}"
    apt-get remove -y "${to_remove[@]}"
  fi
}

setup_docker_apt_repo() {
  local -a prereqs=()
  local pkg
  for pkg in ca-certificates curl gnupg; do
    if ! is_pkg_installed "${pkg}"; then
      prereqs+=("${pkg}")
    fi
  done

  if [[ "${#prereqs[@]}" -gt 0 ]]; then
    apt-get update -qq
    apt-get install -y --no-install-recommends "${prereqs[@]}"
  fi

  install -d -m 0755 /etc/apt/keyrings

  local tmp_key
  tmp_key="$(mktemp)"
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o "${tmp_key}"
  if [[ ! -f "${DOCKER_KEYRING}" ]] || ! cmp -s "${tmp_key}" "${DOCKER_KEYRING}"; then
    install -m 0644 "${tmp_key}" "${DOCKER_KEYRING}"
    log_info "Llave GPG oficial de Docker instalada en ${DOCKER_KEYRING}."
  fi
  rm -f "${tmp_key}"

  # shellcheck source=/dev/null
  source /etc/os-release
  local codename="${UBUNTU_CODENAME:-${VERSION_CODENAME:-}}"
  local arch
  arch="$(dpkg --print-architecture)"

  if [[ -z "${codename}" ]]; then
    printf '[ERROR] No se pudo determinar el codename de Ubuntu desde /etc/os-release.\n' >&2
    exit 1
  fi

  local tmp_list
  tmp_list="$(mktemp)"
  printf 'deb [arch=%s signed-by=%s] https://download.docker.com/linux/ubuntu %s stable\n' \
    "${arch}" "${DOCKER_KEYRING}" "${codename}" > "${tmp_list}"

  if [[ -f "${DOCKER_LIST}" ]] && cmp -s "${tmp_list}" "${DOCKER_LIST}"; then
    rm -f "${tmp_list}"
    log_info "Repositorio oficial de Docker ya configurado (${codename}/${arch})."
  else
    install -m 0644 "${tmp_list}" "${DOCKER_LIST}"
    rm -f "${tmp_list}"
    log_info "Repositorio oficial de Docker agregado (${codename}/${arch})."
  fi
}

install_docker_engine() {
  local need_install=0
  local pkg
  for pkg in "${DOCKER_PACKAGES[@]}"; do
    if ! is_pkg_installed "${pkg}"; then
      need_install=1
      break
    fi
  done

  if [[ "${need_install}" -eq 1 ]]; then
    log_info "Instalando Docker Engine y plugins oficiales..."
    apt-get update -qq
    apt-get install -y --no-install-recommends "${DOCKER_PACKAGES[@]}"
  else
    log_info "Docker CE y plugins oficiales ya están instalados."
  fi
}

configure_docker_daemon() {
  install -d -m 0755 /etc/docker
  if [[ -f "${DOCKER_DAEMON_JSON}" ]]; then
    log_info "${DOCKER_DAEMON_JSON} ya existe; se conserva sin sobrescribir."
    return 0
  fi

  cat <<'EOF' > "${DOCKER_DAEMON_JSON}"
{
  "log-driver": "json-file",
  "log-opts": {
    "max-size": "10m",
    "max-file": "3"
  }
}
EOF
  chmod 0644 "${DOCKER_DAEMON_JSON}"
  log_info "Rotación de logs Docker configurada en ${DOCKER_DAEMON_JSON} (protección I/O HDD)."
}

enable_docker_services() {
  systemctl enable --now containerd.service
  systemctl enable --now docker.service
  log_info "Servicios containerd y docker activos y habilitados."
}

configure_docker_user() {
  local target_user="${TARGET_USER:-${SUDO_USER:-}}"

  if ! getent group docker >/dev/null 2>&1; then
    groupadd docker
  fi

  if [[ -z "${target_user}" || "${target_user}" == "root" ]]; then
    log_warn "No se detectó \$SUDO_USER no-root; omitiendo usermod -aG docker. Si creás un usuario luego, ejecutá: usermod -aG docker <usuario>"
    return 0
  fi

  if ! id "${target_user}" >/dev/null 2>&1; then
    log_warn "El usuario '${target_user}' no existe en el sistema; omitiendo agregado al grupo docker."
    return 0
  fi

  if id -nG "${target_user}" | tr ' ' '\n' | grep -Fxq "docker"; then
    log_info "El usuario '${target_user}' ya pertenece al grupo docker."
  else
    usermod -aG docker "${target_user}"
    log_info "Usuario '${target_user}' agregado al grupo docker."
  fi
}

create_directory_structure() {
  local target_user="${TARGET_USER:-${SUDO_USER:-}}"
  local -a dirs=(
    "/opt/stacks"
    "/opt/stacks/media-base"
    "/srv/media"
    "/srv/media/downloads"
    "/srv/media/movies"
    "/srv/media/tv"
    "/srv/media/config"
  )

  local dir
  for dir in "${dirs[@]}"; do
    install -d -m 0755 "${dir}"
  done

  if [[ -n "${target_user}" && "${target_user}" != "root" ]] && id "${target_user}" >/dev/null 2>&1; then
    local uid gid
    uid="$(id -u "${target_user}")"
    gid="$(id -g "${target_user}")"
    # Ownership directo en directorios base sin recursión pesada sobre bibliotecas existentes
    chown "${uid}:${gid}" "${dirs[@]}"
    log_info "Estructura /opt/stacks y /srv/media preparada para ${target_user} (${uid}:${gid})."
  else
    log_info "Estructura /opt/stacks y /srv/media creada (root:root)."
  fi
}

deploy_media_base_template() {
  local script_dir repo_root src_stack dst_stack
  script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  repo_root="${BOOTSTRAP_ROOT:-$(cd "${script_dir}/.." && pwd)}"
  src_stack="${repo_root}/stacks/media-base"
  dst_stack="/opt/stacks/media-base"

  if [[ ! -d "${src_stack}" ]]; then
    log_warn "No se encontró plantilla en ${src_stack}; omitiendo copia a ${dst_stack}."
    return 0
  fi

  local target_user="${TARGET_USER:-${SUDO_USER:-}}"
  local uid=0 gid=0
  if [[ -n "${target_user}" && "${target_user}" != "root" ]] && id "${target_user}" >/dev/null 2>&1; then
    uid="$(id -u "${target_user}")"
    gid="$(id -g "${target_user}")"
  fi

  if [[ -f "${src_stack}/docker-compose.yml" ]]; then
    if [[ ! -f "${dst_stack}/docker-compose.yml" ]]; then
      install -m 0644 -o "${uid}" -g "${gid}" "${src_stack}/docker-compose.yml" "${dst_stack}/docker-compose.yml"
      log_info "Plantilla copiada en ${dst_stack}/docker-compose.yml."
    else
      log_info "${dst_stack}/docker-compose.yml ya existe (preservado)."
    fi
  fi

  if [[ -f "${src_stack}/.env.example" ]]; then
    install -m 0644 -o "${uid}" -g "${gid}" "${src_stack}/.env.example" "${dst_stack}/.env.example"
    if [[ ! -f "${dst_stack}/.env" ]]; then
      sed -e "s/^PUID=.*/PUID=${uid}/" -e "s/^PGID=.*/PGID=${gid}/" \
        "${src_stack}/.env.example" > "${dst_stack}/.env"
      chown "${uid}:${gid}" "${dst_stack}/.env"
      chmod 0640 "${dst_stack}/.env"
      log_info "Archivo ${dst_stack}/.env generado con PUID=${uid} y PGID=${gid}."
    else
      log_info "${dst_stack}/.env ya existe (preservado)."
    fi
  fi
}

main() {
  require_root
  log_info "Configurando Docker Engine oficial y estructura de almacenamiento..."

  remove_conflicting_packages
  setup_docker_apt_repo
  install_docker_engine
  configure_docker_daemon
  enable_docker_services
  configure_docker_user
  create_directory_structure
  deploy_media_base_template

  docker --version
  docker compose version

  log_info "Módulo 04 (Docker & media layout) finalizado."
}

main "$@"
