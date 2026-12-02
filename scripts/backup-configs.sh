#!/usr/bin/env bash
# ==============================================================================
# scripts/backup-configs.sh — Backups livianos con SQLite online + rclone off-site
# - Respalda /opt/stacks (configs, .env, compose) excluyendo cachés/logs pesados
# - Usa `sqlite3 .backup` para snapshots consistentes en caliente sin corromper DBs
# - Cifrado opcional AES-256-CBC (PBKDF2) vía BACKUP_ENCRYPTION_KEY
# - Rotación local (7d) + subida y poda off-site en Google Drive vía rclone
# "Big Whoop vive en dos copias; solo un pirata novato confía en un único HDD."
# ==============================================================================
set -euo pipefail
IFS=$'\n\t'

if [[ -r /etc/media-backup.env ]]; then
  # Cargar solo asignaciones simples KEY=VALUE si no fueron inyectadas por systemd
  while IFS= read -r line || [[ -n "${line}" ]]; do
    [[ "${line}" =~ ^[[:space:]]*# || "${line}" =~ ^[[:space:]]*$ ]] && continue
    if [[ "${line}" =~ ^([A-Z0-9_]+)=(.*)$ ]]; then
      key="${BASH_REMATCH[1]}"
      val="${BASH_REMATCH[2]}"
      val="${val%\"}"
      val="${val#\"}"
      val="${val%\'}"
      val="${val#\'}"
      if [[ -z "${!key+x}" ]]; then
        export "${key}=${val}"
      fi
    fi
  done < /etc/media-backup.env
fi

STACKS_ROOT="${STACKS_ROOT:-/opt/stacks}"
BACKUP_DIR="${BACKUP_DIR:-/srv/backups/configs}"
RETENTION_DAYS="${RETENTION_DAYS:-7}"
BACKUP_PREFIX="${BACKUP_PREFIX:-$(hostname -s 2>/dev/null || hostname)}"
BACKUP_ENCRYPTION_KEY="${BACKUP_ENCRYPTION_KEY:-}"
RCLONE_REMOTE="${RCLONE_REMOTE:-}"
RCLONE_USER="${RCLONE_USER:-root}"
STATE_FILE="/var/lib/murray-bootstrap/last-backup.status"

STAGING_DIR=""
cleanup() {
  if [[ -n "${STAGING_DIR}" && -d "${STAGING_DIR}" ]]; then
    rm -rf "${STAGING_DIR}"
  fi
}
trap cleanup EXIT

log() {
  local lvl="$1"; shift
  printf '[%s] [MURRAY-BACKUP:%s] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${lvl}" "$*" >&2
}

is_sqlite_file() {
  local filepath="$1"
  [[ -f "${filepath}" && -r "${filepath}" ]] || return 1
  local header
  header="$(head -c 15 "${filepath}" 2>/dev/null || true)"
  [[ "${header}" == "SQLite format 3" ]]
}

resolve_rclone_conf() {
  if [[ -n "${RCLONE_CONFIG:-}" && -r "${RCLONE_CONFIG}" ]]; then
    printf '%s\n' "${RCLONE_CONFIG}"
    return 0
  fi
  if [[ "${RCLONE_USER}" != "root" ]]; then
    local user_home
    user_home="$(getent passwd "${RCLONE_USER}" 2>/dev/null | cut -d: -f6 || true)"
    if [[ -n "${user_home}" && -r "${user_home}/.config/rclone/rclone.conf" ]]; then
      printf '%s\n' "${user_home}/.config/rclone/rclone.conf"
      return 0
    fi
  fi
  if [[ -r /root/.config/rclone/rclone.conf ]]; then
    printf '%s\n' "/root/.config/rclone/rclone.conf"
    return 0
  fi
  printf '\n'
}

main() {
  if [[ ! -d "${STACKS_ROOT}" ]]; then
    log "ERROR" "No existe STACKS_ROOT (${STACKS_ROOT}); abortando backup."
    exit 1
  fi

  install -d -m 0750 "${BACKUP_DIR}"
  install -d -m 0755 "$(dirname "${STATE_FILE}")"

  STAGING_DIR="$(mktemp -d /tmp/murray-backup.XXXXXX)"
  local payload_dir="${STAGING_DIR}/stacks"
  install -d -m 0750 "${payload_dir}"

  log "INFO" "Copiando configuraciones livianas desde ${STACKS_ROOT} (excluyendo cachés, logs y portadas regenerables)..."

  # Copia selectiva vía tar pipe (disponible en todo Linux sin requerir rsync)
  (
    cd "${STACKS_ROOT}"
    tar -cf - \
      --exclude='*/MediaCover' \
      --exclude='*/MediaCover/*' \
      --exclude='*/cache' \
      --exclude='*/cache/*' \
      --exclude='*/Cache' \
      --exclude='*/Cache/*' \
      --exclude='*/logs' \
      --exclude='*/logs/*' \
      --exclude='*/Logs' \
      --exclude='*/Logs/*' \
      --exclude='*/transcodes' \
      --exclude='*/transcodes/*' \
      --exclude='*/transcoding-temp' \
      --exclude='*/metadata/library' \
      --exclude='*/metadata/People' \
      --exclude='*/data/metadata' \
      --exclude='*/data/keyframes' \
      --exclude='*/Sentry' \
      --exclude='*/Backups' \
      --exclude='*/backups' \
      --exclude='*.log' \
      --exclude='*.log.*' \
      --exclude='*.db' \
      --exclude='*.db-wal' \
      --exclude='*.db-shm' \
      --exclude='*.db-journal' \
      --exclude='*.sqlite' \
      --exclude='*.sqlite-wal' \
      --exclude='*.sqlite-shm' \
      --exclude='*.sqlite3' \
      --exclude='*.sqlite3-wal' \
      --exclude='*.sqlite3-shm' \
      .
  ) | (cd "${payload_dir}" && tar -xf -)

  # Snapshots seguros en caliente de todas las bases SQLite
  local sqlite_count=0
  if command -v sqlite3 >/dev/null 2>&1; then
    while IFS= read -r -d '' db_path; do
      local rel_path="${db_path#"${STACKS_ROOT}/"}"
      local dst_path="${payload_dir}/${rel_path}"
      install -d -m 0750 "$(dirname "${dst_path}")"
      if is_sqlite_file "${db_path}"; then
        if sqlite3 "${db_path}" ".timeout 10000" ".backup '${dst_path}'" 2>/dev/null; then
          sqlite_count=$(( sqlite_count + 1 ))
        else
          log "WARN" "sqlite3 .backup falló en ${rel_path}; realizando copia directa de respaldo."
          cp -a "${db_path}" "${dst_path}"
        fi
      else
        cp -a "${db_path}" "${dst_path}"
      fi
    done < <(find "${STACKS_ROOT}" \
      \( -path '*/cache/*' -o -path '*/Cache/*' -o -path '*/MediaCover/*' -o -path '*/logs/*' -o -path '*/Logs/*' -o -path '*/Backups/*' \) -prune \
      -o -type f \( -name '*.db' -o -name '*.sqlite' -o -name '*.sqlite3' \) -print0)
    log "INFO" "Snapshots SQLite online completados: ${sqlite_count} base(s)."
  else
    log "WARN" "sqlite3 no instalado; omitiendo snapshots online de bases de datos."
  fi

  local ts archive_raw archive_final
  ts="$(date -u +%Y%m%d-%H%M%SZ)"
  archive_raw="${BACKUP_DIR}/${BACKUP_PREFIX}-configs-${ts}.tar.gz"
  tar -czf "${archive_raw}" -C "${STAGING_DIR}" stacks
  chmod 0640 "${archive_raw}"
  archive_final="${archive_raw}"

  if [[ -n "${BACKUP_ENCRYPTION_KEY}" ]]; then
    if ! command -v openssl >/dev/null 2>&1; then
      log "ERROR" "BACKUP_ENCRYPTION_KEY definida pero falta 'openssl'."
      exit 1
    fi
    archive_final="${archive_raw}.enc"
    BACKUP_ENCRYPTION_KEY="${BACKUP_ENCRYPTION_KEY}" openssl enc -aes-256-cbc -pbkdf2 -iter 100000 -salt \
      -in "${archive_raw}" -out "${archive_final}" -pass env:BACKUP_ENCRYPTION_KEY
    chmod 0640 "${archive_final}"
    rm -f "${archive_raw}"
    log "INFO" "Archivo cifrado generado: ${archive_final}"
  else
    log "INFO" "Archivo generado: ${archive_final}"
  fi

  local archive_size
  archive_size="$(du -h "${archive_final}" | awk '{print $1}')"

  # Rotación local
  find "${BACKUP_DIR}" -maxdepth 1 -type f \
    \( -name "${BACKUP_PREFIX}-configs-*.tar.gz" -o -name "${BACKUP_PREFIX}-configs-*.tar.gz.enc" \) \
    -mtime "+${RETENTION_DAYS}" -delete

  # Sincronización off-site opcional con rclone (Google Drive / S3 / etc.)
  local remote_status="disabled"
  if [[ -n "${RCLONE_REMOTE}" ]]; then
    if ! command -v rclone >/dev/null 2>&1; then
      log "WARN" "RCLONE_REMOTE configurado (${RCLONE_REMOTE}) pero falta binario rclone."
      remote_status="missing-rclone"
    else
      local rclone_conf
      rclone_conf="$(resolve_rclone_conf)"
      if [[ -z "${rclone_conf}" ]]; then
        log "WARN" "RCLONE_REMOTE configurado (${RCLONE_REMOTE}) pero no se halló rclone.conf."
        remote_status="missing-config"
      else
        log "INFO" "Subiendo backup a ${RCLONE_REMOTE}..."
        rclone copy --config "${rclone_conf}" "${archive_final}" "${RCLONE_REMOTE}/"
        rclone delete --config "${rclone_conf}" --min-age "${RETENTION_DAYS}d" "${RCLONE_REMOTE}/" || true
        remote_status="synced:${RCLONE_REMOTE}"
        log "INFO" "Sync off-site y poda (>${RETENTION_DAYS}d) completados en ${RCLONE_REMOTE}."
      fi
    fi
  fi

  cat <<EOF > "${STATE_FILE}"
LAST_BACKUP_UTC=${ts}
ARCHIVE=${archive_final}
SIZE=${archive_size}
SQLITE_DBS=${sqlite_count}
REMOTE_STATUS=${remote_status}
EOF
  chmod 0644 "${STATE_FILE}"

  log "OK" "Backup completado (${archive_size}, ${sqlite_count} SQLite DBs, remote=${remote_status})."
}

main "$@"

