#!/usr/bin/env bash
# ==============================================================================
# Módulo 04: Docker Engine oficial + layout hardlinks + despliegue stacks/media
# - Instala Docker CE oficial + rotación de logs (10m x 3, protege HDD)
# - Soporta 3 modos de reinstalación (MURRAY_REINSTALL_MODE):
#     preserve      -> conserva pelis, configs y .env; migra media-base viejo
#     fresh-configs -> wipea contenedores/configs/.env; conserva pelis en /srv/media
#     wipe-all      -> wipea todo (exige MURRAY_WIPE_CONFIRMED=BIGWHOOP)
# - Genera .env (si no existe) + samba.env + instala MOTD zero-cost de Murray
# "Atómico como un hardlink; ni una escritura duplicada en tu disco mecánico."
# ==============================================================================
set -euo pipefail
IFS=$'\n\t'

export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="${BOOTSTRAP_ROOT:-$(cd "${SCRIPT_DIR}/.." && pwd)}"
# shellcheck source=../lib/murray-ui.sh
source "${REPO_ROOT}/lib/murray-ui.sh"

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
readonly STACK_DIR="/opt/stacks/media"
readonly LEGACY_STACK_DIR="/opt/stacks/media-base"
readonly MEDIA_ROOT="${MEDIA_ROOT:-/srv/media}"
readonly GENERATED_ENV_MARKER="/run/murray-generated-env"

MURRAY_REINSTALL_MODE="${MURRAY_REINSTALL_MODE:-preserve}"
MURRAY_WIPE_CONFIRMED="${MURRAY_WIPE_CONFIRMED:-}"
FORCE_UPDATE_CREDENTIALS="${FORCE_UPDATE_CREDENTIALS:-0}"

remove_conflicting_packages() {
  local -a to_remove=()
  local pkg
  for pkg in "${CONFLICTING_PACKAGES[@]}"; do
    if is_pkg_installed "${pkg}"; then
      to_remove+=("${pkg}")
    fi
  done

  if [[ "${#to_remove[@]}" -gt 0 ]]; then
    if is_dry_run; then
      log_dry "Removería paquetes Docker en conflicto: $(join_spaces "${to_remove[@]}")"
      return 0
    fi
    ensure_apt_healthy
    log_info "Removiendo paquetes Docker no oficiales en conflicto: $(join_spaces "${to_remove[@]}")"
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

  if is_dry_run; then
    log_dry "Configuraría llave GPG y repositorio APT oficial de Docker."
    return 0
  fi

  if [[ "${#prereqs[@]}" -gt 0 ]]; then
    ensure_apt_healthy
    apt-get update -qq
    apt-get install -y --no-install-recommends "${prereqs[@]}"
  fi

  install -d -m 0755 /etc/apt/keyrings

  local tmp_key
  tmp_key="$(mktemp)"
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o "${tmp_key}"
  if [[ ! -f "${DOCKER_KEYRING}" ]] || ! cmp -s "${tmp_key}" "${DOCKER_KEYRING}"; then
    install -m 0644 "${tmp_key}" "${DOCKER_KEYRING}"
    log_ok "Llave GPG oficial de Docker instalada en ${DOCKER_KEYRING}."
  fi
  rm -f "${tmp_key}"

  # shellcheck source=/dev/null
  source /etc/os-release
  local codename="${UBUNTU_CODENAME:-${VERSION_CODENAME:-}}"
  local arch
  arch="$(dpkg --print-architecture)"

  if [[ -z "${codename}" ]]; then
    die "No se pudo determinar el codename de Ubuntu desde /etc/os-release."
  fi

  local tmp_list
  tmp_list="$(mktemp)"
  printf 'deb [arch=%s signed-by=%s] https://download.docker.com/linux/ubuntu %s stable\n' \
    "${arch}" "${DOCKER_KEYRING}" "${codename}" > "${tmp_list}"

  if [[ -f "${DOCKER_LIST}" ]] && cmp -s "${tmp_list}" "${DOCKER_LIST}"; then
    rm -f "${tmp_list}"
    log_ok "Repositorio oficial de Docker ya configurado (${codename}/${arch})."
  else
    install -m 0644 "${tmp_list}" "${DOCKER_LIST}"
    rm -f "${tmp_list}"
    log_ok "Repositorio oficial de Docker agregado (${codename}/${arch})."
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
    if is_dry_run; then
      log_dry "Instalaría Docker CE y plugins oficiales ($(join_spaces "${DOCKER_PACKAGES[@]}"))."
      return 0
    fi
    ensure_apt_healthy
    log_info "Instalando Docker Engine y plugins oficiales..."
    apt-get update -qq
    apt-get install -y --no-install-recommends "${DOCKER_PACKAGES[@]}"
    log_ok "Docker Engine instalado."
  else
    log_ok "Docker CE y plugins oficiales ya están instalados."
  fi
}

configure_docker_daemon() {
  if [[ -f "${DOCKER_DAEMON_JSON}" ]]; then
    log_ok "${DOCKER_DAEMON_JSON} ya existe; se conserva sin sobrescribir."
    return 0
  fi

  if is_dry_run; then
    log_dry "Escribiría ${DOCKER_DAEMON_JSON} con rotación json-file (10m x 3)."
    return 0
  fi

  install -d -m 0755 /etc/docker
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
  log_ok "Rotación de logs Docker configurada en ${DOCKER_DAEMON_JSON} (protección I/O HDD)."
}

enable_docker_services() {
  if is_dry_run; then
    log_dry "Habilitaría e iniciaría containerd.service y docker.service."
    return 0
  fi
  systemctl enable --now containerd.service
  systemctl enable --now docker.service
  log_ok "Servicios containerd y docker activos y habilitados."
}

configure_docker_user() {
  local target_user
  target_user="$(detect_target_user)"

  if is_dry_run; then
    log_dry "Aseguraría pertenencia de '${target_user:-<none>}' a grupos docker, render y video."
    return 0
  fi

  if ! getent group docker >/dev/null 2>&1; then
    groupadd docker
  fi

  if [[ -z "${target_user}" ]]; then
    log_warn "No se detectó un usuario no-root; omitiendo usermod -aG docker."
    return 0
  fi

  local grp
  for grp in docker render video; do
    if getent group "${grp}" >/dev/null 2>&1; then
      if id -nG "${target_user}" | tr ' ' '\n' | grep -Fxq "${grp}"; then
        log_info "Usuario '${target_user}' ya pertenece al grupo '${grp}'."
      else
        usermod -aG "${grp}" "${target_user}"
        log_ok "Usuario '${target_user}' agregado al grupo '${grp}'."
      fi
    fi
  done
}

# Baja contenedores viejos de media-base o media según el modo elegido
handle_reinstall_and_legacy_migration() {
  log_info "Modo de reinstalación activo: ${MURRAY_REINSTALL_MODE}"

  if is_dry_run; then
    log_dry "Aplicaría limpieza/migración para modo '${MURRAY_REINSTALL_MODE}'."
    return 0
  fi

  # 1. Retirar siempre el stack legacy media-base para evitar colisiones de puertos/nombres
  if [[ -f "${LEGACY_STACK_DIR}/docker-compose.yml" ]] && command -v docker >/dev/null 2>&1; then
    log_warn "Detectado stack legacy en ${LEGACY_STACK_DIR}; deteniendo contenedores viejos..."
    (cd "${LEGACY_STACK_DIR}" && docker compose down --remove-orphans) || true
  fi

  # 2. Según modo elegido, limpiar configs o todo
  case "${MURRAY_REINSTALL_MODE}" in
    preserve)
      log_info "Modo Plaga Inmortal (preserve): se conservan tus pelis/series, .env y configs existentes."
      ;;
    fresh-configs)
      log_warn "Modo Caldero Vudú (fresh-configs): bajando stack y limpiando configs/.env viejos (tus pelis en ${MEDIA_ROOT} quedan intactas)."
      if [[ -f "${STACK_DIR}/docker-compose.yml" ]] && command -v docker >/dev/null 2>&1; then
        (cd "${STACK_DIR}" && docker compose down --remove-orphans) || true
      fi
      rm -rf "${STACK_DIR}/config" "${STACK_DIR}/.env" "${LEGACY_STACK_DIR}"
      log_ok "Configs y contenedores viejos purgados; media preservada."
      ;;
    wipe-all)
      if [[ "${MURRAY_WIPE_CONFIRMED}" != "BIGWHOOP" ]]; then
        die "Modo wipe-all bloqueado: falta confirmación explícita MURRAY_WIPE_CONFIRMED=BIGWHOOP."
      fi
      log_warn "Modo Pollo Diablo (wipe-all): purgando stack, configs Y contenido de ${MEDIA_ROOT}..."
      if [[ -f "${STACK_DIR}/docker-compose.yml" ]] && command -v docker >/dev/null 2>&1; then
        (cd "${STACK_DIR}" && docker compose down --remove-orphans) || true
      fi
      rm -rf "${STACK_DIR}" "${LEGACY_STACK_DIR}" "${MEDIA_ROOT}"
      log_ok "Wipe total completado. Empezando de cero."
      ;;
    *)
      die "MURRAY_REINSTALL_MODE desconocido: '${MURRAY_REINSTALL_MODE}' (use preserve | fresh-configs | wipe-all)."
      ;;
  esac
}

# Mueve contenido de layout viejo (/srv/media/{movies,tv,downloads,config}) al nuevo sin duplicar I/O
migrate_legacy_media_layout() {
  if is_dry_run || [[ "${MURRAY_REINSTALL_MODE}" == "wipe-all" ]]; then
    return 0
  fi

  local pair src dst item
  local -a media_moves=(
    "${MEDIA_ROOT}/movies:${MEDIA_ROOT}/library/movies"
    "${MEDIA_ROOT}/tv:${MEDIA_ROOT}/library/tv"
    "${MEDIA_ROOT}/downloads:${MEDIA_ROOT}/torrents"
  )

  for pair in "${media_moves[@]}"; do
    src="${pair%%:*}"
    dst="${pair#*:}"
    if [[ -d "${src}" ]]; then
      shopt -s dotglob nullglob
      local -a items=("${src}"/*)
      shopt -u dotglob nullglob
      if [[ "${#items[@]}" -gt 0 ]]; then
        log_info "Migrando media legacy (rename atómico): ${src} -> ${dst}"
        install -d -m 0775 "${dst}"
        for item in "${items[@]}"; do
          mv -n "${item}" "${dst}/" || true
        done
      fi
      rmdir "${src}" 2>/dev/null || true
    fi
  done

  # Si estamos en preserve y hay configs viejas en /srv/media/config/{portainer,jellyfin,plex}, migrarlas si destino está vacío
  if [[ "${MURRAY_REINSTALL_MODE}" == "preserve" && -d "${MEDIA_ROOT}/config" ]]; then
    local app
    for app in portainer jellyfin plex; do
      src="${MEDIA_ROOT}/config/${app}"
      dst="${STACK_DIR}/config/${app}"
      if [[ -d "${src}" ]] && [[ -n "$(ls -A "${src}" 2>/dev/null || true)" ]]; then
        if [[ ! -d "${dst}" ]] || [[ -z "$(ls -A "${dst}" 2>/dev/null || true)" ]]; then
          log_info "Migrando configuración legacy de ${app}: ${src} -> ${dst}"
          install -d -m 0755 "${dst}"
          cp -a "${src}/." "${dst}/"
        fi
      fi
    done
  fi
}

create_directory_structure() {
  local target_user
  target_user="$(detect_target_user)"

  local -a dirs=(
    "/opt/stacks"
    "${STACK_DIR}"
    "${STACK_DIR}/config"
    "${STACK_DIR}/config/portainer"
    "${STACK_DIR}/config/jellyfin"
    "${STACK_DIR}/config/plex"
    "${STACK_DIR}/config/qbittorrent"
    "${STACK_DIR}/config/prowlarr"
    "${STACK_DIR}/config/sonarr"
    "${STACK_DIR}/config/radarr"
    "${STACK_DIR}/config/lidarr"
    "${STACK_DIR}/config/bazarr"
    "${STACK_DIR}/config/recyclarr"
    "${STACK_DIR}/config/samba"
    "${STACK_DIR}/config/scumm-portal"
    "${STACK_DIR}/config/scumm-portal/data"
    "${STACK_DIR}/config/scumm-portal/config"
    "${MEDIA_ROOT}"
    "${MEDIA_ROOT}/torrents"
    "${MEDIA_ROOT}/torrents/movies"
    "${MEDIA_ROOT}/torrents/tv"
    "${MEDIA_ROOT}/torrents/music"
    "${MEDIA_ROOT}/library"
    "${MEDIA_ROOT}/library/movies"
    "${MEDIA_ROOT}/library/tv"
    "${MEDIA_ROOT}/library/music"
    "/srv/backups"
    "/srv/backups/configs"
  )

  if is_dry_run; then
    log_dry "Crearía estructura de directorios unificada en ${STACK_DIR} y ${MEDIA_ROOT} (hardlinks)."
    return 0
  fi

  local dir
  for dir in "${dirs[@]}"; do
    install -d -m 0775 "${dir}"
  done

  if [[ -n "${target_user}" ]]; then
    local uid gid
    uid="$(id -u "${target_user}")"
    gid="$(id -g "${target_user}")"
    # Ownership directo en directorios base sin recursión pesada sobre bibliotecas existentes
    chown "${uid}:${gid}" "${dirs[@]}"
    log_ok "Estructura de hardlinks preparada para ${target_user} (${uid}:${gid})."
  else
    log_ok "Estructura de hardlinks creada (root:root)."
  fi
}

detect_dri_gids() {
  local render_gid="" video_gid=""
  if [[ -e /dev/dri/renderD128 ]]; then
    render_gid="$(stat -c '%g' /dev/dri/renderD128 2>/dev/null || true)"
  fi
  if [[ -z "${render_gid}" ]]; then
    render_gid="$(getent group render 2>/dev/null | cut -d: -f3 || true)"
  fi
  video_gid="$(getent group video 2>/dev/null | cut -d: -f3 || true)"
  printf '%s:%s\n' "${render_gid:-993}" "${video_gid:-44}"
}

generate_strong_password() {
  # Solo alfanumérico para evitar problemas de escapado en .env, SMB, qBittorrent y JSON
  openssl rand -base64 32 | tr -dc 'A-Za-z0-9' | head -c 20
}

deploy_media_stack_files() {
  local src_stack="${REPO_ROOT}/stacks/media"
  if [[ ! -d "${src_stack}" ]]; then
    die "No se encontró el stack portable en ${src_stack}."
  fi

  local target_user
  target_user="$(detect_target_user)"
  local uid=1000 gid=1000
  if [[ -n "${target_user}" ]]; then
    uid="$(id -u "${target_user}")"
    gid="$(id -g "${target_user}")"
  else
    uid=0
    gid=0
  fi

  if is_dry_run; then
    log_dry "Desplegaría docker-compose.yml, docker-compose.lenovo.yml, scumm-portal/, recyclarr.yml y .env en ${STACK_DIR}."
    log_dry "Crearía /run/murray-llm/api (0755 ${uid}:${gid}) antes de docker compose up, para que el bind-mount de scumm-portal no nazca root:root."
    return 0
  fi

  # /run es tmpfs: un host fresco sin módulo 07 no tiene tmpfiles todavía.
  # Si Docker crea el mountpoint, queda root-owned y Caddy no lee el socket.
  install -d -m 0755 -o "${uid}" -g "${gid}" /run/murray-llm/api
  log_ok "Directorio /run/murray-llm/api listo (${uid}:${gid}) para scumm-portal."

  # Actualizar definiciones del stack (respaldo automático si difiere de versión previa)
  local file
  for file in docker-compose.yml docker-compose.lenovo.yml .env.example; do
    if [[ -f "${src_stack}/${file}" ]]; then
      if [[ -f "${STACK_DIR}/${file}" ]] && ! cmp -s "${src_stack}/${file}" "${STACK_DIR}/${file}"; then
        cp -a "${STACK_DIR}/${file}" "${STACK_DIR}/${file}.bak"
      fi
      install -m 0644 -o "${uid}" -g "${gid}" "${src_stack}/${file}" "${STACK_DIR}/${file}"
    fi
  done
  log_ok "Plantillas Compose desplegadas en ${STACK_DIR}."

  # scumm-portal es código del borde, no config del operador. Cada [1] lo
  # refresca in-place: Docker ata el bind-mount al inode de site/ y Caddyfile.*.
  # La CA queda en CONFIG_ROOT/scumm-portal y este sync no la toca.
  if [[ -d "${src_stack}/scumm-portal" ]]; then
    local src_portal="${src_stack}/scumm-portal"
    local dst_portal="${STACK_DIR}/scumm-portal"
    install -d -m 0755 -o "${uid}" -g "${gid}" "${STACK_DIR}" "${dst_portal}"
    cp -a "${src_portal}/." "${dst_portal}/"
    local rel
    while IFS= read -r -d '' rel; do
      rel="${rel#./}"
      if [[ ! -e "${src_portal}/${rel}" && ! -L "${src_portal}/${rel}" ]]; then
        rm -rf "${dst_portal:?}/${rel}"
      fi
    done < <(cd "${dst_portal}" && find . -mindepth 1 -depth -print0)
    chown -R "${uid}:${gid}" "${dst_portal}"
    find "${dst_portal}" -type d -exec chmod 0755 {} +
    find "${dst_portal}" -type f -exec chmod 0644 {} +
    log_ok "scumm-portal desplegado en ${STACK_DIR}/scumm-portal (Caddyfiles + Workbench)."
  fi

  # Copiar recyclarr.yml sin pisar si el usuario ya lo personalizó
  if [[ -f "${src_stack}/recyclarr/recyclarr.yml" ]]; then
    if [[ ! -f "${STACK_DIR}/config/recyclarr/recyclarr.yml" ]]; then
      install -m 0644 -o "${uid}" -g "${gid}" \
        "${src_stack}/recyclarr/recyclarr.yml" \
        "${STACK_DIR}/config/recyclarr/recyclarr.yml"
      log_ok "Plantilla Recyclarr v8 desplegada en ${STACK_DIR}/config/recyclarr/recyclarr.yml."
    else
      log_info "recyclarr.yml ya existe; se preserva sin sobrescribir."
    fi
  fi

  # Copiar scripts de operación junto al stack para acceso cómodo post-bootstrap
  local script_name
  for script_name in wire-arr-stack.sh audit.sh murray-info.sh; do
    if [[ -f "${REPO_ROOT}/scripts/${script_name}" ]]; then
      install -m 0755 -o "${uid}" -g "${gid}" \
        "${REPO_ROOT}/scripts/${script_name}" \
        "${STACK_DIR}/${script_name}"
    fi
  done
  install -d -m 0755 -o "${uid}" -g "${gid}" "${STACK_DIR}/lib"
  install -m 0644 -o "${uid}" -g "${gid}" "${REPO_ROOT}/lib/murray-ui.sh" "${STACK_DIR}/lib/murray-ui.sh"

  if [[ -x "${STACK_DIR}/murray-info.sh" ]]; then
    install -d -m 0755 /usr/local/bin
    ln -sfn "${STACK_DIR}/murray-info.sh" /usr/local/bin/murray-info
    log_ok "Comando 'murray-info' instalado en /usr/local/bin/murray-info."
  fi

  # Generar .env solo si no existe (idempotencia estricta + cero secretos en git)
  if [[ ! -f "${STACK_DIR}/.env" ]]; then
    local dri_gids render_gid video_gid compose_file media_user media_pass
    dri_gids="$(detect_dri_gids)"
    render_gid="${dri_gids%%:*}"
    video_gid="${dri_gids#*:}"

    if [[ -d /dev/dri ]] && [[ "${ENABLE_LENOVO_OVERRIDE:-1}" != "0" ]]; then
      compose_file="docker-compose.yml:docker-compose.lenovo.yml"
    else
      compose_file="docker-compose.yml"
    fi

    # Usuario dedicado del stack (separado del usuario Linux/sudo por seguridad y claridad)
    media_user="${MEDIA_USER:-murray}"
    media_pass="${MEDIA_PASS:-$(generate_strong_password)}"

    ENV_COMPOSE_FILE="${compose_file}" \
    ENV_PUID="${uid}" \
    ENV_PGID="${gid}" \
    ENV_RENDER_GID="${render_gid}" \
    ENV_VIDEO_GID="${video_gid}" \
    ENV_MEDIA_ROOT="${MEDIA_ROOT}" \
    ENV_CONFIG_ROOT="${STACK_DIR}/config" \
    ENV_MEDIA_USER="${media_user}" \
    ENV_MEDIA_PASS="${media_pass}" \
    awk '
      /^COMPOSE_FILE=/ { print "COMPOSE_FILE=" ENVIRON["ENV_COMPOSE_FILE"]; next }
      /^PUID=/         { print "PUID="         ENVIRON["ENV_PUID"];         next }
      /^PGID=/         { print "PGID="         ENVIRON["ENV_PGID"];         next }
      /^RENDER_GID=/   { print "RENDER_GID="   ENVIRON["ENV_RENDER_GID"];   next }
      /^VIDEO_GID=/    { print "VIDEO_GID="    ENVIRON["ENV_VIDEO_GID"];    next }
      /^MEDIA_ROOT=/   { print "MEDIA_ROOT="   ENVIRON["ENV_MEDIA_ROOT"];   next }
      /^CONFIG_ROOT=/  { print "CONFIG_ROOT="  ENVIRON["ENV_CONFIG_ROOT"];  next }
      /^MEDIA_USER=/   { print "MEDIA_USER="   ENVIRON["ENV_MEDIA_USER"];   next }
      /^MEDIA_PASS=/   { print "MEDIA_PASS="   ENVIRON["ENV_MEDIA_PASS"];   next }
      { print }
    ' "${src_stack}/.env.example" > "${STACK_DIR}/.env"

    chown "${uid}:${gid}" "${STACK_DIR}/.env"
    chmod 0640 "${STACK_DIR}/.env"

    # Marcar generación nueva en /run (RAM) para que el resumen muestre credenciales 1 sola vez
    install -m 0600 /dev/null "${GENERATED_ENV_MARKER}"
    printf 'MEDIA_USER=%s\nMEDIA_PASS=%s\n' "${media_user}" "${media_pass}" > "${GENERATED_ENV_MARKER}"

    log_ok "Archivo ${STACK_DIR}/.env generado automáticamente (MEDIA_USER=${media_user}, PUID=${uid}, PGID=${gid}, RENDER_GID=${render_gid})."
  elif [[ "${FORCE_UPDATE_CREDENTIALS}" == "1" ]]; then
    local media_user media_pass tmp_env
    media_user="${MEDIA_USER:-$(read_env_var "${STACK_DIR}/.env" "MEDIA_USER" "murray")}"
    media_pass="${MEDIA_PASS:-$(generate_strong_password)}"
    tmp_env="$(mktemp)"
    ENV_MEDIA_USER="${media_user}" ENV_MEDIA_PASS="${media_pass}" awk '
      BEGIN { hu=0; hp=0 }
      /^MEDIA_USER=/ { print "MEDIA_USER=" ENVIRON["ENV_MEDIA_USER"]; hu=1; next }
      /^MEDIA_PASS=/ { print "MEDIA_PASS=" ENVIRON["ENV_MEDIA_PASS"]; hp=1; next }
      { print }
      END {
        if (!hu) print "MEDIA_USER=" ENVIRON["ENV_MEDIA_USER"]
        if (!hp) print "MEDIA_PASS=" ENVIRON["ENV_MEDIA_PASS"]
      }
    ' "${STACK_DIR}/.env" > "${tmp_env}"
    install -m 0640 -o "${uid}" -g "${gid}" "${tmp_env}" "${STACK_DIR}/.env"
    rm -f "${tmp_env}"

    install -m 0600 /dev/null "${GENERATED_ENV_MARKER}"
    printf 'MEDIA_USER=%s\nMEDIA_PASS=%s\n' "${media_user}" "${media_pass}" > "${GENERATED_ENV_MARKER}"
    log_ok "Credenciales actualizadas en ${STACK_DIR}/.env (MEDIA_USER=${media_user})."
  else
    log_ok "${STACK_DIR}/.env ya existe (preservado sin tocar credenciales)."
  fi

  # Renderizar samba.env sincronizado con .env
  render_samba_env "${STACK_DIR}/.env" "${STACK_DIR}/config/samba/samba.env" "${uid}" "${gid}"
}

install_murray_motd() {
  local motd_src="${REPO_ROOT}/templates/motd-murray.txt"
  if [[ ! -f "${motd_src}" ]]; then
    return 0
  fi

  if is_dry_run; then
    log_dry "Instalaría MOTD zero-cost de Murray en /etc/update-motd.d/99-murray."
    return 0
  fi

  if [[ -d /etc/update-motd.d ]]; then
    local tmp_motd
    tmp_motd="$(mktemp)"
    cat <<'EOF' > "${tmp_motd}"
#!/usr/bin/env bash
# MOTD Zero-Cost de Murray (solo texto plano + coreutils nativos)
cat <<'ART'
EOF
    cat "${motd_src}" >> "${tmp_motd}"
    cat <<'EOF' >> "${tmp_motd}"
ART
printf '  Host: %s | Kernel: %s | Uptime: %s\n' \
  "$(hostname -f 2>/dev/null || hostname)" \
  "$(uname -r)" \
  "$(uptime -p 2>/dev/null || uptime)"
printf '  RAM: %s | /dev/shm: %s | /: %s\n\n' \
  "$(free -h | awk '/^Mem:/ {print $3 "/" $2}')" \
  "$(df -h /dev/shm 2>/dev/null | awk 'NR==2 {print $3 "/" $2}')" \
  "$(df -h / | awk 'NR==2 {print $3 "/" $2 " (" $5 ")"}')"
EOF
    install -m 0755 "${tmp_motd}" /etc/update-motd.d/99-murray
    rm -f "${tmp_motd}"
    log_ok "MOTD dinámico zero-cost instalado en /etc/update-motd.d/99-murray."
  else
    install -m 0644 "${motd_src}" /etc/motd
    log_ok "MOTD estático zero-cost instalado en /etc/motd."
  fi
}

main() {
  require_root
  log_info "Configurando Docker Engine oficial, layout de hardlinks y stack multimedia..."

  remove_conflicting_packages
  setup_docker_apt_repo
  install_docker_engine
  configure_docker_daemon
  enable_docker_services
  configure_docker_user
  handle_reinstall_and_legacy_migration
  create_directory_structure
  migrate_legacy_media_layout
  deploy_media_stack_files
  install_murray_motd

  if ! is_dry_run && command -v docker >/dev/null 2>&1; then
    log_info "Versiones activas: $(docker --version) | $(docker compose version)"
  fi

  log_ok "Módulo 04 (Docker & media stack) finalizado."
}

main "$@"
