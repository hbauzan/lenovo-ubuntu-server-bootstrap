#!/usr/bin/env bash
# ==============================================================================
# Módulo 06: Backups livianos diarios (SQLite online + local 7d + Google Drive rclone)
# - Instala /usr/local/sbin/murray-backup-configs.sh
# - Crea plantilla /etc/media-backup.env.example y /etc/media-backup.env (si no existe)
# - Habilita systemd media-config-backup.service + media-config-backup.timer
# "El Tesoro de Big Whoop no se guarda en un solo disco mecánico sin réplica."
# ==============================================================================
set -euo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="${BOOTSTRAP_ROOT:-$(cd "${SCRIPT_DIR}/.." && pwd)}"
# shellcheck source=../lib/murray-ui.sh
source "${REPO_ROOT}/lib/murray-ui.sh"

readonly BACKUP_BIN="/usr/local/sbin/murray-backup-configs.sh"
readonly BACKUP_ENV_EXAMPLE="/etc/media-backup.env.example"
readonly BACKUP_ENV="/etc/media-backup.env"
readonly BACKUP_SERVICE="/etc/systemd/system/media-config-backup.service"
readonly BACKUP_TIMER="/etc/systemd/system/media-config-backup.timer"
readonly BACKUP_DIR="/srv/backups/configs"

install_backup_script() {
  local src="${REPO_ROOT}/scripts/backup-configs.sh"
  if [[ ! -f "${src}" ]]; then
    die "No se encontró el script de backup en ${src}."
  fi

  if is_dry_run; then
    log_dry "Instalaría ${src} en ${BACKUP_BIN} (0755)."
    return 0
  fi

  install -m 0755 "${src}" "${BACKUP_BIN}"
  log_ok "Script de backup instalado en ${BACKUP_BIN}."
}

install_backup_env_template() {
  local target_user
  target_user="$(detect_target_user)"

  local tmp_example
  tmp_example="$(mktemp)"
  cat <<EOF > "${tmp_example}"
# ==============================================================================
# /etc/media-backup.env — Configuración de backups diarios (BigWhoop)
# NUNCA commitear este archivo con llaves reales ni tokens.
# ==============================================================================

# Directorio raíz de stacks a respaldar
STACKS_ROOT=/opt/stacks

# Destino local de archivos .tar.gz (o .tar.gz.enc)
BACKUP_DIR=/srv/backups/configs

# Días de retención local y remota
RETENTION_DAYS=7

# Prefijo del nombre de archivo (usa hostname por defecto si se deja vacío)
BACKUP_PREFIX=

# Cifrado simétrico opcional con OpenSSL (AES-256-CBC + PBKDF2).
# Dejar vacío para .tar.gz sin cifrar; definir una clave fuerte para .tar.gz.enc
BACKUP_ENCRYPTION_KEY=

# Destino remoto rclone opcional (ej: gdrive:fandango-backups).
# Dejar vacío hasta configurar rclone vía 'rclone config' (ver README).
RCLONE_REMOTE=

# Usuario dueño del archivo ~/.config/rclone/rclone.conf (si no se ejecuta como root)
RCLONE_USER=${target_user:-root}
EOF

  if is_dry_run; then
    rm -f "${tmp_example}"
    log_dry "Crearía ${BACKUP_ENV_EXAMPLE} y (si falta) ${BACKUP_ENV} con permisos 0600."
    return 0
  fi

  install -m 0644 "${tmp_example}" "${BACKUP_ENV_EXAMPLE}"
  if [[ ! -f "${BACKUP_ENV}" ]]; then
    install -m 0600 "${tmp_example}" "${BACKUP_ENV}"
    log_ok "Archivo ${BACKUP_ENV} creado (0600). Editá RCLONE_REMOTE cuando conectes Google Drive."
  else
    chmod 0600 "${BACKUP_ENV}"
    log_ok "${BACKUP_ENV} ya existe (preservado)."
  fi
  rm -f "${tmp_example}"

  install -d -m 0750 "${BACKUP_DIR}"
  if [[ -n "${target_user}" ]]; then
    chown "$(id -u "${target_user}"):$(id -g "${target_user}")" "${BACKUP_DIR}"
  fi
}

install_systemd_units() {
  local tmp_svc tmp_tmr
  tmp_svc="$(mktemp)"
  tmp_tmr="$(mktemp)"

  cat <<EOF > "${tmp_svc}"
[Unit]
Description=BigWhoop Media Config Backup — Snapshots SQLite seguros y sync rclone
After=network-online.target docker.service
Wants=network-online.target

[Service]
Type=oneshot
EnvironmentFile=-${BACKUP_ENV}
ExecStart=${BACKUP_BIN}
Nice=15
IOSchedulingClass=idle
NoNewPrivileges=true
PrivateTmp=true
EOF

  cat <<'EOF' > "${tmp_tmr}"
[Unit]
Description=BigWhoop Daily Timer — Backup diario de configs y .env del media stack

[Timer]
OnCalendar=*-*-* 04:15:00
RandomizedDelaySec=20m
Persistent=true
Unit=media-config-backup.service

[Install]
WantedBy=timers.target
EOF

  if is_dry_run; then
    rm -f "${tmp_svc}" "${tmp_tmr}"
    log_dry "Instalaría y habilitaría media-config-backup.service y media-config-backup.timer."
    return 0
  fi

  local reload_needed=0
  if [[ ! -f "${BACKUP_SERVICE}" ]] || ! cmp -s "${tmp_svc}" "${BACKUP_SERVICE}"; then
    install -m 0644 "${tmp_svc}" "${BACKUP_SERVICE}"
    reload_needed=1
  fi
  if [[ ! -f "${BACKUP_TIMER}" ]] || ! cmp -s "${tmp_tmr}" "${BACKUP_TIMER}"; then
    install -m 0644 "${tmp_tmr}" "${BACKUP_TIMER}"
    reload_needed=1
  fi
  rm -f "${tmp_svc}" "${tmp_tmr}"

  if [[ "${reload_needed}" -eq 1 ]]; then
    systemctl daemon-reload
  fi

  systemctl enable --now media-config-backup.timer
  log_ok "Timer diario media-config-backup.timer activo (04:15 + jitter 20m, rotación 7d)."
}

main() {
  require_root
  log_info "Instalando sistema de backups diarios de configuración (local + Google Drive rclone)..."

  install_backup_script
  install_backup_env_template
  install_systemd_units

  log_ok "Módulo 06 (Config backups) finalizado."
}

main "$@"

