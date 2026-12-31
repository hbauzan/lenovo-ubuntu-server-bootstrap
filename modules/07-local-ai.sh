#!/usr/bin/env bash
# ==============================================================================
# Modulo 07: Host setup del asistente local murray-llm (0 MB idle)
# - Crea /srv/ai-kb y /var/lib/murray-ai
# - Instala murray-llm-ctl + murray-llm-wake + models.sha256 + units systemd (watchdog + boot restore + wake socket)
# - Instala murray-daily-snapshot (timer 04:50, redaccion, latest.md)
# - Instala murray-ask.py + wrapper y symlink /usr/local/bin/murray-ask
# - Instala murray-ask-api.py + murray-ask-api.socket (0 MB idle; nunca arranca el service)
# - Instala murray-diag y murray-demonioeh (opt-in, LLM_DEMONIOEH_ENABLED=0) + sockets brokers (0 MB idle)
# - No arranca el contenedor LLM ni descarga modelos (eso es murray-llm-ctl)
# "El kraken duerme en /srv/ai-kb; solo despierta cuando lo llamas por su nombre."
# ==============================================================================
set -euo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="${BOOTSTRAP_ROOT:-$(cd "${SCRIPT_DIR}/.." && pwd)}"
# shellcheck source=../lib/murray-ui.sh
source "${REPO_ROOT}/lib/murray-ui.sh"

readonly STACK_DIR="/opt/stacks/media"
readonly CTL_SRC="${REPO_ROOT}/scripts/murray-llm-ctl.sh"
readonly SHA_SRC="${REPO_ROOT}/scripts/models.sha256"
readonly CTL_DST="${STACK_DIR}/murray-llm-ctl.sh"
readonly SHA_DST="${STACK_DIR}/models.sha256"
readonly CTL_BIN="/usr/local/bin/murray-llm-ctl"
readonly TMPFILES_CONF="/etc/tmpfiles.d/murray-llm.conf"
readonly WATCHDOG_SERVICE="/etc/systemd/system/murray-llm-idle-watchdog.service"
readonly WATCHDOG_TIMER="/etc/systemd/system/murray-llm-idle-watchdog.timer"
readonly BOOT_RESTORE_SERVICE="/etc/systemd/system/murray-llm-boot-restore.service"
readonly KB_SYNC_SRC="${REPO_ROOT}/scripts/murray-kb-sync.sh"
readonly KB_SYNC_DST="${STACK_DIR}/murray-kb-sync.sh"
readonly KB_SYNC_BIN="/usr/local/bin/murray-kb-sync"
readonly KB_VENV="/opt/murray-kb-venv"
readonly SNAPSHOT_SRC="${REPO_ROOT}/scripts/murray-daily-snapshot.sh"
readonly SNAPSHOT_SBIN="/usr/local/sbin/murray-daily-snapshot.sh"
readonly SNAPSHOT_BIN="/usr/local/bin/murray-daily-snapshot"
readonly SNAPSHOT_SERVICE="/etc/systemd/system/murray-daily-snapshot.service"
readonly SNAPSHOT_TIMER="/etc/systemd/system/murray-daily-snapshot.timer"
readonly SNAPSHOT_SUDOERS="/etc/sudoers.d/murray-daily-snapshot"
readonly ASK_PY_SRC="${REPO_ROOT}/scripts/murray-ask.py"
readonly ASK_WRAP_SRC="${REPO_ROOT}/scripts/murray-ask"
readonly ASK_PY_DST="${STACK_DIR}/murray-ask.py"
readonly ASK_WRAP_DST="${STACK_DIR}/murray-ask"
readonly ASK_BIN="/usr/local/bin/murray-ask"
readonly INFO_SRC="${REPO_ROOT}/scripts/murray-info.sh"
readonly INFO_DST="${STACK_DIR}/murray-info.sh"
readonly INFO_BIN="/usr/local/bin/murray-info"
readonly WAKE_SRC="${REPO_ROOT}/scripts/murray-llm-wake.sh"
readonly WAKE_DST="${STACK_DIR}/murray-llm-wake.sh"
readonly WAKE_BIN="/usr/local/bin/murray-llm-wake"
readonly AUDIT_SRC="${REPO_ROOT}/scripts/audit.sh"
readonly AUDIT_DST="${STACK_DIR}/audit.sh"
readonly WAKE_SOCKET="/etc/systemd/system/murray-llm-wake.socket"
readonly WAKE_SERVICE="/etc/systemd/system/murray-llm-wake@.service"
readonly ASK_API_PY_SRC="${REPO_ROOT}/scripts/murray-ask-api.py"
readonly ASK_API_PY_DST="${STACK_DIR}/murray-ask-api.py"
readonly ASK_API_SOCKET="/etc/systemd/system/murray-ask-api.socket"
readonly ASK_API_SERVICE="/etc/systemd/system/murray-ask-api.service"
readonly DEMONIOEH_STATE_DIR="/var/lib/murray-ai/demonioeh"
readonly DIAG_SOCKET="/etc/systemd/system/murray-diag.socket"
readonly DIAG_SERVICE="/etc/systemd/system/murray-diag@.service"
readonly DEMONIOEH_SOCKET="/etc/systemd/system/murray-demonioeh.socket"
readonly DEMONIOEH_SERVICE="/etc/systemd/system/murray-demonioeh@.service"

resolve_owner() {
  local target_user uid gid
  target_user="$(detect_target_user)"
  if [[ -n "${target_user}" ]]; then
    uid="$(id -u "${target_user}")"
    gid="$(id -g "${target_user}")"
  else
    uid=1000
    gid=1000
  fi
  printf '%s:%s:%s\n' "${target_user:-murray}" "${uid}" "${gid}"
}

create_ai_directories() {
  local owner uid gid ai_root
  owner="$(resolve_owner)"
  uid="${owner#*:}"
  gid="${uid#*:}"
  uid="${uid%%:*}"
  ai_root="/srv/ai-kb"
  if [[ -f "${STACK_DIR}/.env" ]]; then
    ai_root="$(read_env_var "${STACK_DIR}/.env" "AI_ROOT" "/srv/ai-kb")"
  fi

  local -a dirs=(
    "${ai_root}"
    "${ai_root}/models"
    "${ai_root}/db"
    "${ai_root}/status"
    "${ai_root}/sessions"
    "${ai_root}/sessions/handoffs"
    "/var/lib/murray-ai"
  )

  if is_dry_run; then
    log_dry "Crearia ${dirs[*]} (0755) owner ${uid}:${gid}."
    log_dry "Crearia ${DEMONIOEH_STATE_DIR}/{scripts,pending,backups} owner root:${gid} (solo root escribe)."
    return 0
  fi

  local dir
  for dir in "${dirs[@]}"; do
    install -d -m 0755 -o "${uid}" -g "${gid}" "${dir}"
  done

  # Solo root escribe. El setgid en scripts/ y pending/ hace que los archivos 0640
  # del engine hereden el grupo del operador. backups/ no lo lleva: puede guardar
  # copias de archivos root:root 0640 que el operador no debe poder leer.
  install -d -m 0750 -o root -g "${gid}" "${DEMONIOEH_STATE_DIR}" "${DEMONIOEH_STATE_DIR}/backups"
  install -d -m 2750 -o root -g "${gid}" "${DEMONIOEH_STATE_DIR}/scripts" "${DEMONIOEH_STATE_DIR}/pending"
  log_ok "Directorios AI listos bajo ${ai_root} y /var/lib/murray-ai."
}

install_tmpfiles() {
  if is_dry_run; then
    log_dry "Instalaria ${TMPFILES_CONF} y crearia /run/murray-llm y sus subdirectorios wake, api, diag y demonioeh."
    return 0
  fi

  local owner uid gid user group
  owner="$(resolve_owner)"
  user="${owner%%:*}"
  uid="${owner#*:}"
  gid="${uid#*:}"
  uid="${uid%%:*}"
  group="$(getent group "${gid}" 2>/dev/null | cut -d: -f1 || true)"
  group="${group:-${user}}"

  local tmp
  tmp="$(mktemp)"
  {
    printf 'd /run/murray-llm 0775 %s %s -\n' "${user}" "${group}"
    printf 'd /run/murray-llm/wake 0770 %s %s -\n' "${user}" "${group}"
    printf 'd /run/murray-llm/api 0755 %s %s -\n' "${user}" "${group}"
    printf 'd /run/murray-llm/diag 0770 %s %s -\n' "${user}" "${group}"
    printf 'd /run/murray-llm/demonioeh 0770 %s %s -\n' "${user}" "${group}"
  } > "${tmp}"

  install -m 0644 "${tmp}" "${TMPFILES_CONF}"
  rm -f "${tmp}"
  systemd-tmpfiles --create "${TMPFILES_CONF}" >/dev/null
  log_ok "tmpfiles ${TMPFILES_CONF} aplicado (/run/murray-llm, wake, api, diag, demonioeh)."
}

deploy_stack_ai_files() {
  local owner uid gid
  owner="$(resolve_owner)"
  uid="${owner#*:}"
  gid="${uid#*:}"
  uid="${uid%%:*}"

  if [[ ! -f "${CTL_SRC}" || ! -f "${SHA_SRC}" ]]; then
    die "Faltan ${CTL_SRC} o ${SHA_SRC}."
  fi
  if [[ ! -f "${WAKE_SRC}" ]]; then
    die "Falta ${WAKE_SRC}."
  fi

  if is_dry_run; then
    log_dry "Desplegaria compose AI, ${CTL_DST}, ${SHA_DST}, murray-kb-sync y symlink ${CTL_BIN}."
    log_dry "Instalaria ${WAKE_DST} (0755) y symlink ${WAKE_BIN}."
    if [[ -f "${INFO_SRC}" ]]; then
      log_dry "Instalaria/actualizaria ${INFO_DST} (0755) y symlink ${INFO_BIN}."
    fi
    if [[ -f "${AUDIT_SRC}" ]]; then
      log_dry "Instalaria/actualizaria ${AUDIT_DST} (0755)."
    fi
    return 0
  fi

  install -d -m 0755 "${STACK_DIR}"

  local file
  for file in docker-compose.yml docker-compose.lenovo.yml .env.example; do
    if [[ -f "${REPO_ROOT}/stacks/media/${file}" ]]; then
      if [[ -f "${STACK_DIR}/${file}" ]] && ! cmp -s "${REPO_ROOT}/stacks/media/${file}" "${STACK_DIR}/${file}"; then
        cp -a "${STACK_DIR}/${file}" "${STACK_DIR}/${file}.bak"
      fi
      install -m 0644 -o "${uid}" -g "${gid}" "${REPO_ROOT}/stacks/media/${file}" "${STACK_DIR}/${file}"
    fi
  done

  install -m 0755 -o "${uid}" -g "${gid}" "${CTL_SRC}" "${CTL_DST}"
  install -m 0644 -o "${uid}" -g "${gid}" "${SHA_SRC}" "${SHA_DST}"
  install -m 0755 -o "${uid}" -g "${gid}" "${WAKE_SRC}" "${WAKE_DST}"
  if [[ -f "${KB_SYNC_SRC}" ]]; then
    install -m 0755 -o "${uid}" -g "${gid}" "${KB_SYNC_SRC}" "${KB_SYNC_DST}"
    ln -sfn "${KB_SYNC_DST}" "${KB_SYNC_BIN}"
  fi
  install -d -m 0755 /usr/local/bin
  ln -sfn "${CTL_DST}" "${CTL_BIN}"
  ln -sfn "${WAKE_DST}" "${WAKE_BIN}"
  log_ok "murray-llm-ctl instalado en ${CTL_BIN}."
  log_ok "murray-llm-wake instalado en ${WAKE_BIN}."
  if [[ -f "${INFO_SRC}" ]]; then
    install -m 0755 -o "${uid}" -g "${gid}" "${INFO_SRC}" "${INFO_DST}"
    ln -sfn "${INFO_DST}" "${INFO_BIN}"
    log_ok "murray-info instalado en ${INFO_BIN}."
  fi
  if [[ -f "${AUDIT_SRC}" ]]; then
    install -m 0755 -o "${uid}" -g "${gid}" "${AUDIT_SRC}" "${AUDIT_DST}"
    log_ok "audit.sh instalado/actualizado en ${AUDIT_DST}."
  fi
}

# scumm-portal es codigo del borde. --only 07 tiene que refrescar Caddyfiles
# (y, en 5e, el Workbench) sin tocar la CA del operador en CONFIG_ROOT.
deploy_scumm_portal() {
  local owner uid gid
  owner="$(resolve_owner)"
  uid="${owner#*:}"
  gid="${uid#*:}"
  uid="${uid%%:*}"
  local src_portal="${REPO_ROOT}/stacks/media/scumm-portal"
  local dst_portal="${STACK_DIR}/scumm-portal"

  if [[ ! -d "${src_portal}" ]]; then
    die "Falta ${src_portal}."
  fi

  if is_dry_run; then
    log_dry "Sincronizaria ${src_portal} -> ${dst_portal} (0755 dirs / 0644 files, owner ${uid}:${gid}). No tocaria ${STACK_DIR}/config/scumm-portal/ (CA/data)."
    return 0
  fi

  # Sync in-place: Docker ata el bind-mount al inode de site/ y Caddyfile.*.
  # Un rm -rf de dst_portal orfanaria el /srv del scumm-portal vivo.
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
  log_ok "scumm-portal sincronizado en ${dst_portal} (Caddyfiles + Workbench). CA en ${STACK_DIR}/config/scumm-portal intacta."
}

deploy_curated_kb() {
  local owner uid gid
  owner="$(resolve_owner)"
  uid="${owner#*:}"
  gid="${uid#*:}"
  uid="${uid%%:*}"
  local src_kb="${REPO_ROOT}/docs/kb"
  local dst_kb="${STACK_DIR}/kb"
  local src_builder="${REPO_ROOT}/kb-builder"
  local dst_builder="${STACK_DIR}/kb-builder"

  if [[ ! -d "${src_kb}" ]]; then
    log_warn "No existe ${src_kb}; se omite despliegue de KB curada."
    return 0
  fi

  if is_dry_run; then
    log_dry "Desplegaria ${src_kb} -> ${dst_kb} y kb-builder scripts -> ${dst_builder}."
    return 0
  fi

  rm -rf "${dst_kb}"
  mkdir -p "${dst_kb}"
  cp -a "${src_kb}/." "${dst_kb}/"
  chown -R "${uid}:${gid}" "${dst_kb}"
  find "${dst_kb}" -type d -exec chmod 0755 {} +
  find "${dst_kb}" -type f -exec chmod 0644 {} +

  if [[ -d "${src_builder}" ]]; then
    install -d -m 0755 -o "${uid}" -g "${gid}" "${dst_builder}"
    local f
    for f in build_index.py kb_common.py verify_bundle.py write_lock.py requirements.txt manuals-manifest.yml manuals-lock.json python-manifest.yml python-lock.json; do
      if [[ -f "${src_builder}/${f}" ]]; then
        install -m 0644 -o "${uid}" -g "${gid}" "${src_builder}/${f}" "${dst_builder}/${f}"
      fi
    done
  fi
  log_ok "KB curada desplegada en ${dst_kb}."
}

install_kb_runtime() {
  if is_dry_run; then
    log_dry "Instalaria zstd + python3-venv/pip y crearia ${KB_VENV} con sqlite-vec/onnxruntime."
    return 0
  fi

  local -a pkgs=(zstd python3 python3-pip python3-venv)
  local pkg
  local -a missing=()
  for pkg in "${pkgs[@]}"; do
    if ! is_pkg_installed "${pkg}"; then
      missing+=("${pkg}")
    fi
  done
  if [[ "${#missing[@]}" -gt 0 ]]; then
    ensure_apt_healthy
    apt-get update -qq
    apt-get install -y --no-install-recommends "${missing[@]}"
  fi

  if [[ ! -x "${KB_VENV}/bin/python" ]]; then
    python3 -m venv "${KB_VENV}"
  fi

  local need_pip=0
  if [[ "${FORCE_KB_VENV:-0}" == "1" ]]; then
    need_pip=1
  elif ! "${KB_VENV}/bin/python" -c "import sqlite_vec, onnxruntime, tokenizers, yaml" >/dev/null 2>&1; then
    need_pip=1
  fi

  if [[ "${need_pip}" -eq 1 ]]; then
    "${KB_VENV}/bin/pip" install --upgrade pip
    "${KB_VENV}/bin/pip" install -r "${REPO_ROOT}/kb-builder/requirements.txt"
    log_ok "Runtime KB instalado/actualizado en ${KB_VENV}."
  else
    log_ok "Runtime KB ya presente en ${KB_VENV}; se omite pip (offline-safe)."
  fi
}

merge_env_ai_defaults() {
  local env_file="${STACK_DIR}/.env"
  local example="${REPO_ROOT}/stacks/media/.env.example"
  if [[ ! -f "${example}" ]]; then
    return 0
  fi
  if is_dry_run; then
    log_dry "Anadiria claves AI_/LLM_ faltantes a ${env_file} sin tocar secretos existentes."
    log_dry "Migraria defaults exactos Phase-1 (14B/10g) a Qwen3-4B-Instruct-2507 / 6g si siguen presentes."
    return 0
  fi
  if [[ ! -f "${env_file}" ]]; then
    log_warn "${env_file} no existe todavia; el modulo 04 lo genera. Se omite merge AI."
    return 0
  fi

  local key
  local added=0
  while IFS= read -r key; do
    [[ -n "${key}" ]] || continue
    if ! grep -Eq "^${key}=" "${env_file}"; then
      local line
      line="$(grep -E "^${key}=" "${example}" | tail -n 1)"
      printf '%s\n' "${line}" >> "${env_file}"
      added=$(( added + 1 ))
    elif [[ "${key}" == "LLM_MEM_SOLO" ]] && grep -Eq '^LLM_MEM_SOLO=15\.5g$' "${env_file}"; then
      local tmp_env
      tmp_env="$(mktemp)"
      awk 'BEGIN{done=0} /^LLM_MEM_SOLO=15\.5g$/ && !done { print "LLM_MEM_SOLO=15872m"; done=1; next } { print }' \
        "${env_file}" > "${tmp_env}"
      cat "${tmp_env}" > "${env_file}"
      rm -f "${tmp_env}"
      log_ok "LLM_MEM_SOLO actualizado de 15.5g a 15872m en ${env_file}."
    fi
  done <<'EOF'
AI_ROOT
AI_BIND_ADDR
AI_PORT
AI_API_SOCK_DIR
LLM_THREADS
LLM_THREADS_BATCH
LLM_CPUS
LLM_CTX_SIZE
LLM_IDLE_TIMEOUT_MIN
LLM_MODEL_NORMAL
LLM_MEM_NORMAL
LLM_MODEL_SOLO
LLM_MEM_SOLO
LLM_ACTIVE_MODEL
LLM_MEM_LIMIT
LLM_SOLO_KEEP_PORTAL
LLM_LOAD_MODE
LLM_BATCH_SIZE
LLM_UBATCH_SIZE
LLM_EVIDENCE_MAX
LLM_DEMONIOEH_ENABLED
EOF

  migrate_exact_env_default "${env_file}" "LLM_MODEL_NORMAL" "Qwen3-14B-Q4_K_M.gguf" "Qwen3-4B-Instruct-2507-Q4_K_M.gguf"
  migrate_exact_env_default "${env_file}" "LLM_ACTIVE_MODEL" "Qwen3-14B-Q4_K_M.gguf" "Qwen3-4B-Instruct-2507-Q4_K_M.gguf"
  migrate_exact_env_default "${env_file}" "LLM_MEM_NORMAL" "10g" "6g"
  migrate_exact_env_default "${env_file}" "LLM_MEM_LIMIT" "10g" "6g"

  if [[ "${added}" -gt 0 ]]; then
    log_ok "Se anadieron ${added} claves AI/LLM a ${env_file} (secretos intactos)."
  else
    log_ok "${env_file} ya contiene las claves AI/LLM."
  fi
}

migrate_exact_env_default() {
  local env_file="$1"
  local key="$2"
  local old_val="$3"
  local new_val="$4"
  if ! grep -Fxq "${key}=${old_val}" "${env_file}"; then
    return 0
  fi
  local tmp_env
  tmp_env="$(mktemp)"
  awk -v k="${key}" -v old="${old_val}" -v new="${new_val}" '
    BEGIN { done=0 }
    $0 == k "=" old && !done { print k "=" new; done=1; next }
    { print }
  ' "${env_file}" > "${tmp_env}"
  cat "${tmp_env}" > "${env_file}"
  rm -f "${tmp_env}"
  log_ok "${key} migrado de ${old_val} a ${new_val} en ${env_file}."
}

install_systemd_units() {
  local tmp_svc tmp_tmr tmp_boot tmp_wake_sock tmp_wake_svc
  local owner user uid gid group supplementary_line=""
  tmp_svc="$(mktemp)"
  tmp_tmr="$(mktemp)"
  tmp_boot="$(mktemp)"
  tmp_wake_sock="$(mktemp)"
  tmp_wake_svc="$(mktemp)"

  owner="$(resolve_owner)"
  user="${owner%%:*}"
  uid="${owner#*:}"
  gid="${uid#*:}"
  uid="${uid%%:*}"
  group=""
  if command -v getent >/dev/null 2>&1; then
    group="$(getent group "${gid}" 2>/dev/null | cut -d: -f1 || true)"
  fi
  group="${group:-${user}}"
  if [[ "${user}" != "root" && "${uid}" != "0" ]] && command -v getent >/dev/null 2>&1 && getent group docker >/dev/null 2>&1; then
    supplementary_line="SupplementaryGroups=docker"
  fi

  cat <<EOF > "${tmp_svc}"
[Unit]
Description=Murray LLM idle watchdog tick
After=docker.service
Requires=docker.service

[Service]
Type=oneshot
User=${user}
Group=${group}
${supplementary_line}
ExecStart=${CTL_BIN} watchdog-tick
Nice=19
IOSchedulingClass=idle
EOF

  cat <<'EOF' > "${tmp_tmr}"
[Unit]
Description=Murray LLM idle watchdog timer (every 2 min)

[Timer]
OnBootSec=2min
OnUnitActiveSec=2min
Persistent=true
Unit=murray-llm-idle-watchdog.service

[Install]
WantedBy=timers.target
EOF

  cat <<EOF > "${tmp_boot}"
[Unit]
Description=Murray LLM boot restore of paused media containers
After=docker.service
Requires=docker.service

[Service]
Type=oneshot
User=${user}
Group=${group}
${supplementary_line}
ExecStart=${CTL_BIN} restore-media
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF

  cat <<EOF > "${tmp_wake_sock}"
[Unit]
Description=Murray LLM allowlisted wake Unix socket

[Socket]
ListenStream=/run/murray-llm/wake/wake.sock
SocketUser=${user}
SocketGroup=${group}
SocketMode=0660
DirectoryMode=0770
Accept=yes
MaxConnections=8
MaxConnectionsPerSource=4

[Install]
WantedBy=sockets.target
EOF

  cat <<EOF > "${tmp_wake_svc}"
[Unit]
Description=Murray LLM allowlisted wake handler
CollectMode=inactive-or-failed
After=docker.service
Requires=docker.service

[Service]
Type=simple
User=${user}
Group=${group}
SupplementaryGroups=docker
ExecStart=${WAKE_BIN}
StandardInput=socket
StandardOutput=socket
StandardError=journal
TimeoutStartSec=420
NoNewPrivileges=true
EOF

  if is_dry_run; then
    rm -f "${tmp_svc}" "${tmp_tmr}" "${tmp_boot}" "${tmp_wake_sock}" "${tmp_wake_svc}"
    log_dry "Instalaria y habilitaria murray-llm-idle-watchdog.timer y murray-llm-boot-restore.service."
    log_dry "Instalaria murray-llm-wake.socket y murray-llm-wake@.service; habilitaria murray-llm-wake.socket."
    return 0
  fi

  local reload_needed=0
  if [[ ! -f "${WATCHDOG_SERVICE}" ]] || ! cmp -s "${tmp_svc}" "${WATCHDOG_SERVICE}"; then
    install -m 0644 "${tmp_svc}" "${WATCHDOG_SERVICE}"
    reload_needed=1
  fi
  if [[ ! -f "${WATCHDOG_TIMER}" ]] || ! cmp -s "${tmp_tmr}" "${WATCHDOG_TIMER}"; then
    install -m 0644 "${tmp_tmr}" "${WATCHDOG_TIMER}"
    reload_needed=1
  fi
  if [[ ! -f "${BOOT_RESTORE_SERVICE}" ]] || ! cmp -s "${tmp_boot}" "${BOOT_RESTORE_SERVICE}"; then
    install -m 0644 "${tmp_boot}" "${BOOT_RESTORE_SERVICE}"
    reload_needed=1
  fi
  if [[ ! -f "${WAKE_SOCKET}" ]] || ! cmp -s "${tmp_wake_sock}" "${WAKE_SOCKET}"; then
    install -m 0644 "${tmp_wake_sock}" "${WAKE_SOCKET}"
    reload_needed=1
  fi
  if [[ ! -f "${WAKE_SERVICE}" ]] || ! cmp -s "${tmp_wake_svc}" "${WAKE_SERVICE}"; then
    install -m 0644 "${tmp_wake_svc}" "${WAKE_SERVICE}"
    reload_needed=1
  fi
  rm -f "${tmp_svc}" "${tmp_tmr}" "${tmp_boot}" "${tmp_wake_sock}" "${tmp_wake_svc}"

  if [[ "${reload_needed}" -eq 1 ]]; then
    systemctl daemon-reload
  fi

  systemctl enable --now murray-llm-idle-watchdog.timer
  systemctl enable murray-llm-boot-restore.service
  systemctl enable --now murray-llm-wake.socket
  systemctl reset-failed 'murray-llm-wake@*.service' 2>/dev/null || true
  log_ok "Watchdog idle (2 min), boot-restore y murray-llm-wake.socket habilitados. murray-llm permanece en 0 MB hasta ensure-up."
}

# Diagnostico read-only y Super Demonioeh. Ambos brokers corren como root detras de
# un socket Accept=yes: se habilitan solo los sockets, nunca los services.
install_murray_diag_and_demonioeh() {
  local owner user uid gid group
  owner="$(resolve_owner)"
  user="${owner%%:*}"
  uid="${owner#*:}"
  gid="${uid#*:}"
  group=""
  if command -v getent >/dev/null 2>&1; then
    group="$(getent group "${gid}" 2>/dev/null | cut -d: -f1 || true)"
  fi
  group="${group:-${user}}"

  local -a files=(murray-diag.py murray-diag-broker.sh murray-demonioeh.py murray-demonioeh-exec.sh)
  local file bin
  for file in "${files[@]}"; do
    if [[ ! -f "${REPO_ROOT}/scripts/${file}" ]]; then
      die "Falta ${REPO_ROOT}/scripts/${file}."
    fi
  done

  local tmp_diag_sock tmp_diag_svc tmp_dem_sock tmp_dem_svc
  tmp_diag_sock="$(mktemp)"
  tmp_diag_svc="$(mktemp)"
  tmp_dem_sock="$(mktemp)"
  tmp_dem_svc="$(mktemp)"

  cat <<EOF > "${tmp_diag_sock}"
[Unit]
Description=Murray read-only diagnostic Unix socket (0 MB idle)

[Socket]
ListenStream=/run/murray-llm/diag/diag.sock
SocketUser=${user}
SocketGroup=${group}
SocketMode=0660
DirectoryMode=0770
Accept=yes
MaxConnections=8
MaxConnectionsPerSource=4

[Install]
WantedBy=sockets.target
EOF

  cat <<'EOF' > "${tmp_diag_svc}"
[Unit]
Description=Murray read-only diagnostic broker
CollectMode=inactive-or-failed
After=docker.service

[Service]
Type=simple
User=root
Group=root
Environment=MURRAY_DIAG_BIN=/usr/local/bin/murray-diag
ExecStart=/usr/local/bin/murray-diag-broker
StandardInput=socket
StandardOutput=socket
StandardError=journal
TimeoutStartSec=30
NoNewPrivileges=true
EOF

  cat <<EOF > "${tmp_dem_sock}"
[Unit]
Description=Murray Super Demonioeh Unix socket (opt-in, 0 MB idle)

[Socket]
ListenStream=/run/murray-llm/demonioeh/exec.sock
SocketUser=${user}
SocketGroup=${group}
SocketMode=0660
DirectoryMode=0770
Accept=yes
MaxConnections=4
MaxConnectionsPerSource=2

[Install]
WantedBy=sockets.target
EOF

  cat <<'EOF' > "${tmp_dem_svc}"
[Unit]
Description=Murray Super Demonioeh execution broker
CollectMode=inactive-or-failed
After=docker.service

[Service]
Type=simple
User=root
Group=root
Environment=MURRAY_DEMONIOEH_BIN=/usr/local/bin/murray-demonioeh
Environment=MURRAY_DIAG_BIN=/usr/local/bin/murray-diag
Environment=ENV_FILE=/opt/stacks/media/.env
ExecStart=/usr/local/bin/murray-demonioeh-exec
StandardInput=socket
StandardOutput=socket
StandardError=journal
TimeoutStartSec=330
EOF

  if is_dry_run; then
    rm -f "${tmp_diag_sock}" "${tmp_diag_svc}" "${tmp_dem_sock}" "${tmp_dem_svc}"
    for file in "${files[@]}"; do
      log_dry "Instalaria ${STACK_DIR}/${file} (0755 root:root) y symlink /usr/local/bin/${file%.*}."
    done
    log_dry "Instalaria murray-diag.socket, murray-diag@.service, murray-demonioeh.socket y murray-demonioeh@.service; habilitaria solo los sockets (0 MB idle)."
    return 0
  fi

  # root:root porque systemd los ejecuta como root.
  install -d -m 0755 "${STACK_DIR}" /usr/local/bin
  for file in "${files[@]}"; do
    bin="/usr/local/bin/${file%.*}"
    install -m 0755 -o root -g root "${REPO_ROOT}/scripts/${file}" "${STACK_DIR}/${file}"
    ln -sfn "${STACK_DIR}/${file}" "${bin}"
  done

  local reload_needed=0
  if [[ ! -f "${DIAG_SOCKET}" ]] || ! cmp -s "${tmp_diag_sock}" "${DIAG_SOCKET}"; then
    install -m 0644 "${tmp_diag_sock}" "${DIAG_SOCKET}"
    reload_needed=1
  fi
  if [[ ! -f "${DIAG_SERVICE}" ]] || ! cmp -s "${tmp_diag_svc}" "${DIAG_SERVICE}"; then
    install -m 0644 "${tmp_diag_svc}" "${DIAG_SERVICE}"
    reload_needed=1
  fi
  if [[ ! -f "${DEMONIOEH_SOCKET}" ]] || ! cmp -s "${tmp_dem_sock}" "${DEMONIOEH_SOCKET}"; then
    install -m 0644 "${tmp_dem_sock}" "${DEMONIOEH_SOCKET}"
    reload_needed=1
  fi
  if [[ ! -f "${DEMONIOEH_SERVICE}" ]] || ! cmp -s "${tmp_dem_svc}" "${DEMONIOEH_SERVICE}"; then
    install -m 0644 "${tmp_dem_svc}" "${DEMONIOEH_SERVICE}"
    reload_needed=1
  fi
  rm -f "${tmp_diag_sock}" "${tmp_diag_svc}" "${tmp_dem_sock}" "${tmp_dem_svc}"

  if [[ "${reload_needed}" -eq 1 ]]; then
    systemctl daemon-reload
  fi

  systemctl enable --now murray-diag.socket
  systemctl enable --now murray-demonioeh.socket
  systemctl reset-failed 'murray-diag@*.service' 'murray-demonioeh@*.service' 2>/dev/null || true
  log_ok "murray-diag.socket y murray-demonioeh.socket habilitados (0 MB idle). Super Demonioeh es opt-in: LLM_DEMONIOEH_ENABLED en ${STACK_DIR}/.env."
}

install_daily_snapshot() {
  local owner user
  owner="$(resolve_owner)"
  user="${owner%%:*}"

  if [[ ! -f "${SNAPSHOT_SRC}" ]]; then
    die "Falta ${SNAPSHOT_SRC}."
  fi

  local tmp_svc tmp_tmr tmp_sudo
  tmp_svc="$(mktemp)"
  tmp_tmr="$(mktemp)"
  tmp_sudo="$(mktemp)"

  cat <<'EOF' > "${tmp_svc}"
[Unit]
Description=Murray daily read-only host telemetry snapshot
After=network-online.target docker.service
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/murray-daily-snapshot.sh --mode daily-timer
Nice=19
IOSchedulingClass=idle
NoNewPrivileges=true
PrivateTmp=true
EOF

  cat <<'EOF' > "${tmp_tmr}"
[Unit]
Description=Murray daily host telemetry snapshot timer (04:50 + 15m jitter)

[Timer]
OnCalendar=*-*-* 04:50:00
RandomizedDelaySec=15m
Persistent=true
Unit=murray-daily-snapshot.service

[Install]
WantedBy=timers.target
EOF

  if [[ -n "${user}" && "${user}" != "root" ]] && id "${user}" >/dev/null 2>&1; then
    cat <<EOF > "${tmp_sudo}"
# Tightly scoped: operator may refresh the daily snapshot with full root telemetry.
# Unprivileged --now still works without this drop-in (degraded smartctl/ufw/journal).
${user} ALL=(root) NOPASSWD: /usr/local/sbin/murray-daily-snapshot.sh --now
${user} ALL=(root) NOPASSWD: /usr/local/sbin/murray-daily-snapshot.sh --fresh
EOF
  else
    : > "${tmp_sudo}"
  fi

  if is_dry_run; then
    rm -f "${tmp_svc}" "${tmp_tmr}" "${tmp_sudo}"
    log_dry "Instalaria ${SNAPSHOT_SBIN}, symlink ${SNAPSHOT_BIN}, units murray-daily-snapshot.{service,timer} y sudoers acotado."
    return 0
  fi

  install -d -m 0755 /usr/local/sbin /usr/local/bin
  install -m 0755 "${SNAPSHOT_SRC}" "${SNAPSHOT_SBIN}"
  ln -sfn "${SNAPSHOT_SBIN}" "${SNAPSHOT_BIN}"

  local reload_needed=0
  if [[ ! -f "${SNAPSHOT_SERVICE}" ]] || ! cmp -s "${tmp_svc}" "${SNAPSHOT_SERVICE}"; then
    install -m 0644 "${tmp_svc}" "${SNAPSHOT_SERVICE}"
    reload_needed=1
  fi
  if [[ ! -f "${SNAPSHOT_TIMER}" ]] || ! cmp -s "${tmp_tmr}" "${SNAPSHOT_TIMER}"; then
    install -m 0644 "${tmp_tmr}" "${SNAPSHOT_TIMER}"
    reload_needed=1
  fi
  rm -f "${tmp_svc}" "${tmp_tmr}"

  if [[ "${reload_needed}" -eq 1 ]]; then
    systemctl daemon-reload
  fi
  systemctl enable --now murray-daily-snapshot.timer

  if [[ -s "${tmp_sudo}" ]]; then
    local visudo_bin=""
    visudo_bin="$(command -v visudo 2>/dev/null || true)"
    if [[ -z "${visudo_bin}" && -x /usr/sbin/visudo ]]; then
      visudo_bin="/usr/sbin/visudo"
    fi
    if [[ -z "${visudo_bin}" ]]; then
      log_warn "visudo no esta disponible; se omite el drop-in sudoers de snapshot. --now unprivileged sigue disponible."
    elif "${visudo_bin}" -c -f "${tmp_sudo}" >/dev/null; then
      install -m 0440 "${tmp_sudo}" "${SNAPSHOT_SUDOERS}"
      if "${visudo_bin}" -c >/dev/null; then
        log_ok "sudoers ${SNAPSHOT_SUDOERS} instalado (solo --now/--fresh)."
      else
        rm -f "${SNAPSHOT_SUDOERS}"
        log_warn "visudo -c fallo tras instalar ${SNAPSHOT_SUDOERS}; se revirtio el drop-in."
      fi
    else
      log_warn "visudo -cf rechazo el drop-in de snapshot; --now unprivileged sigue disponible."
    fi
  fi
  rm -f "${tmp_sudo}"
  log_ok "murray-daily-snapshot instalado (timer 04:50 + 15m, Nice=19, idle IO)."
}

install_murray_ask() {
  local owner uid gid
  owner="$(resolve_owner)"
  uid="${owner#*:}"
  gid="${uid#*:}"
  uid="${uid%%:*}"

  if [[ ! -f "${ASK_PY_SRC}" || ! -f "${ASK_WRAP_SRC}" ]]; then
    die "Faltan ${ASK_PY_SRC} o ${ASK_WRAP_SRC}."
  fi

  if is_dry_run; then
    log_dry "Instalaria ${ASK_PY_DST}, ${ASK_WRAP_DST} (0755) y symlink ${ASK_BIN}."
    return 0
  fi

  install -d -m 0755 "${STACK_DIR}" /usr/local/bin
  install -m 0644 -o "${uid}" -g "${gid}" "${ASK_PY_SRC}" "${ASK_PY_DST}"
  install -m 0755 -o "${uid}" -g "${gid}" "${ASK_WRAP_SRC}" "${ASK_WRAP_DST}"
  ln -sfn "${ASK_WRAP_DST}" "${ASK_BIN}"
  log_ok "murray-ask instalado en ${ASK_BIN}."
}

install_murray_ask_api() {
  local owner user uid gid group ai_root
  owner="$(resolve_owner)"
  user="${owner%%:*}"
  uid="${owner#*:}"
  gid="${uid#*:}"
  uid="${uid%%:*}"
  group=""
  if command -v getent >/dev/null 2>&1; then
    group="$(getent group "${gid}" 2>/dev/null | cut -d: -f1 || true)"
  fi
  group="${group:-${user}}"
  ai_root="/srv/ai-kb"
  if [[ -f "${STACK_DIR}/.env" ]]; then
    ai_root="$(read_env_var "${STACK_DIR}/.env" "AI_ROOT" "/srv/ai-kb")"
  fi

  if [[ ! -f "${ASK_API_PY_SRC}" ]]; then
    die "Falta ${ASK_API_PY_SRC}."
  fi

  local tmp_sock tmp_svc
  tmp_sock="$(mktemp)"
  tmp_svc="$(mktemp)"

  cat <<EOF > "${tmp_sock}"
[Unit]
Description=Murray Ask HTTP/SSE API socket (0 MB idle)
Before=docker.service

[Socket]
ListenStream=/run/murray-llm/api/http.sock
SocketUser=${user}
SocketGroup=${group}
SocketMode=0660
DirectoryMode=0755
Accept=no

[Install]
WantedBy=sockets.target
EOF

  cat <<EOF > "${tmp_svc}"
[Unit]
Description=Murray Ask zero-idle HTTP/SSE API (socket-activated)
Requires=murray-ask-api.socket murray-llm-wake.socket
Wants=murray-diag.socket murray-demonioeh.socket
After=murray-ask-api.socket murray-llm-wake.socket murray-diag.socket murray-demonioeh.socket

[Service]
Type=simple
User=${user}
Group=${group}
Environment=AI_ROOT=${ai_root}
Environment=AI_BIND_ADDR=127.0.0.1
Environment=AI_PORT=11435
Environment=MURRAY_KB_DIR=/opt/stacks/media/kb
Environment=MURRAY_WAKE_SOCK=/run/murray-llm/wake/wake.sock
Environment=MURRAY_DIAG_SOCK=/run/murray-llm/diag/diag.sock
Environment=MURRAY_DEMONIOEH_SOCK=/run/murray-llm/demonioeh/exec.sock
Environment=QUIP_STATE_FILE=${ai_root}/sessions/.quip-idx
Environment=API_IDLE_EXIT_SEC=120
ExecStart=/opt/murray-kb-venv/bin/python -B /opt/stacks/media/murray-ask-api.py
Restart=no
MemoryMax=1G
MemorySwapMax=0
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ProtectHome=yes
ReadOnlyPaths=-${ai_root}/db -${ai_root}/models -${ai_root}/status -/opt/stacks/media/kb -/opt/murray-kb-venv -/opt/stacks/media/murray-ask.py -/opt/stacks/media/murray-ask-api.py
ReadWritePaths=-${ai_root}/sessions -/run/murray-llm/wake -/run/murray-llm/diag -/run/murray-llm/demonioeh
InaccessiblePaths=-/var/run/docker.sock -/run/docker.sock -/opt/stacks/media/.env -/opt/stacks/media/config -/etc/media-backup.env -/srv/media
EOF

  if is_dry_run; then
    rm -f "${tmp_sock}" "${tmp_svc}"
    log_dry "Instalaria ${ASK_API_PY_DST} (0644)."
    log_dry "Instalaria murray-ask-api.socket y murray-ask-api.service; habilitaria murray-ask-api.socket (service permanece inactive/0 MB)."
    return 0
  fi

  install -d -m 0755 "${STACK_DIR}"
  install -m 0644 -o "${uid}" -g "${gid}" "${ASK_API_PY_SRC}" "${ASK_API_PY_DST}"

  local reload_needed=0
  if [[ ! -f "${ASK_API_SOCKET}" ]] || ! cmp -s "${tmp_sock}" "${ASK_API_SOCKET}"; then
    install -m 0644 "${tmp_sock}" "${ASK_API_SOCKET}"
    reload_needed=1
  fi
  if [[ ! -f "${ASK_API_SERVICE}" ]] || ! cmp -s "${tmp_svc}" "${ASK_API_SERVICE}"; then
    install -m 0644 "${tmp_svc}" "${ASK_API_SERVICE}"
    reload_needed=1
  fi
  rm -f "${tmp_sock}" "${tmp_svc}"

  if [[ "${reload_needed}" -eq 1 ]]; then
    systemctl daemon-reload
  fi

  systemctl enable --now murray-ask-api.socket
  log_ok "murray-ask-api.py instalado; murray-ask-api.socket habilitado. El service permanece inactive (0 MB) hasta el primer request."
}

main() {
  if ! is_dry_run; then
    require_root
  fi
  log_info "Configurando host para murray-llm (directorios, ctl, systemd, 0 MB idle)..."

  create_ai_directories
  install_tmpfiles
  deploy_stack_ai_files
  deploy_scumm_portal
  deploy_curated_kb
  install_kb_runtime
  merge_env_ai_defaults
  install_systemd_units
  install_murray_diag_and_demonioeh
  install_daily_snapshot
  install_murray_ask
  install_murray_ask_api

  log_ok "Modulo 07 (local AI) finalizado. No se arranco murray-llm ni se descargaron modelos."
}

main "$@"
