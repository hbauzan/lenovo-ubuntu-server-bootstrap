#!/usr/bin/env bash
# ==============================================================================
# Módulo 05: Hardening bare-metal Lenovo Ideapad 320, Cockpit modular y UFW
# - Blacklist ideapad_laptop (falso hard-block rfkill) + netplan 0600
# - Servicio systemd wifi-hardening (desbloqueo /sys/class/rfkill + power_save off)
# - Tapa cerrada sin suspensión (logind drop-in) + Avahi mDNS + anuncio SMB
# - Cockpit modular (cockpit-ws/bridge/system/storaged + cockpit-files oficial)
#   STRICT: sin NetworkManager y sin cockpit-pcp
# - UFW en orden anti-lockout (OpenSSH primero; gestión restringida a LAN RFC1918)
# "Largo LaGrande cierra Scabb Island; acá cerramos los puertos antes del temporal."
# ==============================================================================
set -euo pipefail
IFS=$'\n\t'

export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="${BOOTSTRAP_ROOT:-$(cd "${SCRIPT_DIR}/.." && pwd)}"
# shellcheck source=../lib/murray-ui.sh
source "${REPO_ROOT}/lib/murray-ui.sh"

readonly BLACKLIST_FILE="/etc/modprobe.d/blacklist-ideapad.conf"
readonly WIFI_HELPER="/usr/local/sbin/murray-wifi-hardening.sh"
readonly WIFI_SERVICE="/etc/systemd/system/wifi-hardening.service"
readonly LOGIND_DROPIN="/etc/systemd/logind.conf.d/99-server-lid.conf"
readonly AVAHI_SMB_SERVICE="/etc/avahi/services/smb.service"

SKIP_BARE_METAL_HW="${SKIP_BARE_METAL_HW:-0}"
SKIP_UFW="${SKIP_UFW:-0}"

configure_ideapad_wifi_hardening() {
  if [[ "${SKIP_BARE_METAL_HW}" == "1" ]]; then
    log_info "SKIP_BARE_METAL_HW=1 activo (perfil VPS); omitiendo hardening físico de Wi-Fi/tapa."
    return 0
  fi

  # 1. Blacklist ideapad_laptop (evita falso hard-block rfkill en Ideapad 320)
  local tmp_bl
  tmp_bl="$(mktemp)"
  cat <<'EOF' > "${tmp_bl}"
# Evita falso bloqueo por hardware (rfkill hard-block) en Lenovo Ideapad 320-15IKB
blacklist ideapad_laptop
EOF

  local initramfs_dirty=0
  if [[ -f "${BLACKLIST_FILE}" ]] && cmp -s "${tmp_bl}" "${BLACKLIST_FILE}"; then
    rm -f "${tmp_bl}"
    log_ok "${BLACKLIST_FILE} ya está configurado."
  else
    if is_dry_run; then
      rm -f "${tmp_bl}"
      log_dry "Escribiría ${BLACKLIST_FILE} y ejecutaría update-initramfs -u."
    else
      install -d -m 0755 /etc/modprobe.d
      install -m 0644 "${tmp_bl}" "${BLACKLIST_FILE}"
      rm -f "${tmp_bl}"
      initramfs_dirty=1
      log_ok "Blacklist escrito en ${BLACKLIST_FILE}."
    fi
  fi

  if ! is_dry_run; then
    if lsmod 2>/dev/null | awk '{print $1}' | grep -Fxq "ideapad_laptop"; then
      log_info "Descargando módulo ideapad_laptop en caliente..."
      modprobe -r ideapad_laptop || log_warn "No se pudo descargar ideapad_laptop en vivo; aplicará tras reinicio."
    fi
    if [[ "${initramfs_dirty}" -eq 1 ]] && command -v update-initramfs >/dev/null 2>&1; then
      log_info "Actualizando initramfs para que ideapad_laptop nunca cargue en early boot..."
      update-initramfs -u
      log_ok "initramfs actualizado."
    fi
  fi

  # 2. Permisos estrictos 0600 en /etc/netplan/*.yaml
  shopt -s nullglob
  local -a netplan_files=(/etc/netplan/*.yaml /etc/netplan/*.yml)
  shopt -u nullglob
  if [[ "${#netplan_files[@]}" -gt 0 ]]; then
    if is_dry_run; then
      log_dry "Aplicaría chmod 600 a: $(join_spaces "${netplan_files[@]}")"
    else
      chmod 0600 "${netplan_files[@]}"
      log_ok "Permisos 0600 aplicados en /etc/netplan/*.yaml."
    fi
  fi

  # 3. Servicio systemd oneshot wifi-hardening (sin depender del binario rfkill)
  local wifi_iface
  wifi_iface="$(detect_wifi_iface)"
  if [[ -z "${wifi_iface}" ]]; then
    log_info "No se detectó interfaz Wi-Fi (¿VPS o ethernet puro?); omitiendo wifi-hardening.service."
    return 0
  fi

  log_info "Interfaz Wi-Fi detectada: ${wifi_iface}"
  if is_dry_run; then
    log_dry "Crearía ${WIFI_HELPER} y habilitaría wifi-hardening.service para ${wifi_iface}."
    return 0
  fi

  cat <<'EOF' > "${WIFI_HELPER}"
#!/usr/bin/env bash
# Desbloquea radios vía sysfs (sin requerir binario rfkill) y desactiva power_save Wi-Fi
set -euo pipefail

shopt -s nullglob
for soft_file in /sys/class/rfkill/rfkill*/soft; do
  if [[ -w "${soft_file}" ]]; then
    echo 0 > "${soft_file}" || true
  fi
done
shopt -u nullglob

if command -v iw >/dev/null 2>&1; then
  while IFS= read -r iface; do
    if [[ -n "${iface}" ]]; then
      iw dev "${iface}" set power_save off || true
    fi
  done < <(iw dev 2>/dev/null | awk '$1 == "Interface" {print $2}')
fi
EOF
  chmod 0755 "${WIFI_HELPER}"

  local tmp_unit
  tmp_unit="$(mktemp)"
  cat <<EOF > "${tmp_unit}"
[Unit]
Description=Murray Wi-Fi Hardening — Desbloqueo rfkill sysfs y power_save off
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=${WIFI_HELPER}
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF

  if [[ ! -f "${WIFI_SERVICE}" ]] || ! cmp -s "${tmp_unit}" "${WIFI_SERVICE}"; then
    install -m 0644 "${tmp_unit}" "${WIFI_SERVICE}"
    systemctl daemon-reload
  fi
  rm -f "${tmp_unit}"

  systemctl enable --now wifi-hardening.service
  log_ok "wifi-hardening.service activo (rfkill desbloqueado + power_save off en ${wifi_iface})."
}

configure_headless_lid() {
  if [[ "${SKIP_BARE_METAL_HW}" == "1" ]]; then
    return 0
  fi

  local tmp_lid
  tmp_lid="$(mktemp)"
  cat <<'EOF' > "${tmp_lid}"
[Login]
HandleLidSwitch=ignore
HandleLidSwitchExternalPower=ignore
HandleLidSwitchDocked=ignore
EOF

  if [[ -f "${LOGIND_DROPIN}" ]] && cmp -s "${tmp_lid}" "${LOGIND_DROPIN}"; then
    rm -f "${tmp_lid}"
    log_ok "Manejo de tapa headless ya configurado (${LOGIND_DROPIN})."
    return 0
  fi

  if is_dry_run; then
    rm -f "${tmp_lid}"
    log_dry "Escribiría ${LOGIND_DROPIN} y recargaría systemd-logind."
    return 0
  fi

  install -d -m 0755 /etc/systemd/logind.conf.d
  install -m 0644 "${tmp_lid}" "${LOGIND_DROPIN}"
  rm -f "${tmp_lid}"
  systemctl restart systemd-logind
  log_ok "Tapa cerrada configurada para ignorar suspensión (${LOGIND_DROPIN})."
}

configure_avahi_mdns() {
  if is_dry_run; then
    log_dry "Habilitaría avahi-daemon y escribiría anuncio SMB en ${AVAHI_SMB_SERVICE}."
    return 0
  fi

  if ! is_pkg_installed "avahi-daemon"; then
    ensure_apt_healthy
    apt-get update -qq
    apt-get install -y --no-install-recommends avahi-daemon
  fi

  install -d -m 0755 /etc/avahi/services
  local tmp_smb
  tmp_smb="$(mktemp)"
  cat <<'EOF' > "${tmp_smb}"
<?xml version="1.0" standalone='no'?>
<!DOCTYPE service-group SYSTEM "avahi-service.dtd">
<!-- Anuncio mDNS del host para macOS Finder (evita correr doble Avahi dentro de Docker) -->
<service-group>
  <name replace-wildcards="yes">%h</name>
  <service>
    <type>_smb._tcp</type>
    <port>445</port>
  </service>
  <service>
    <type>_device-info._tcp</type>
    <port>0</port>
    <txt-record>model=RackMac</txt-record>
  </service>
</service-group>
EOF

  local changed=0
  if [[ ! -f "${AVAHI_SMB_SERVICE}" ]] || ! cmp -s "${tmp_smb}" "${AVAHI_SMB_SERVICE}"; then
    install -m 0644 "${tmp_smb}" "${AVAHI_SMB_SERVICE}"
    changed=1
  fi
  rm -f "${tmp_smb}"

  systemctl enable --now avahi-daemon.service
  if [[ "${changed}" -eq 1 ]]; then
    systemctl reload-or-restart avahi-daemon.service
  fi
  log_ok "Avahi mDNS activo ($(hostname).local + anuncio _smb._tcp para macOS Finder)."
}

install_cockpit_modular() {
  # shellcheck source=/dev/null
  source /etc/os-release
  local codename="${UBUNTU_CODENAME:-${VERSION_CODENAME:-}}"
  local backports_target=""
  local -a cockpit_pkgs=(
    cockpit-ws
    cockpit-bridge
    cockpit-system
    cockpit-storaged
  )

  if is_dry_run; then
    log_dry "Instalaría Cockpit modular (--no-install-recommends, sin NetworkManager ni cockpit-pcp) + cockpit-files."
    return 0
  fi

  ensure_apt_healthy
  apt-get update -qq

  # Verificar disponibilidad de cockpit-files en backports (Ubuntu 24.04 noble-backports+)
  if [[ -n "${codename}" ]] && apt-cache policy -t "${codename}-backports" cockpit-files 2>/dev/null | grep -q 'Candidate: [0-9]'; then
    backports_target="${codename}-backports"
    cockpit_pkgs+=(cockpit-files)
    log_info "cockpit-files oficial detectado en ${backports_target}; instalando suite modular coherente."
  elif apt-cache policy cockpit-files 2>/dev/null | grep -q 'Candidate: [0-9]'; then
    cockpit_pkgs+=(cockpit-files)
    log_info "cockpit-files oficial disponible en repos base."
  else
    log_warn "cockpit-files no figura en repos APT de '${codename}'; instalando Cockpit base + storaged."
  fi

  local need_install=0
  local pkg
  for pkg in "${cockpit_pkgs[@]}"; do
    if ! is_pkg_installed "${pkg}"; then
      need_install=1
      break
    fi
  done

  if [[ "${need_install}" -eq 1 ]]; then
    if [[ -n "${backports_target}" ]]; then
      apt-get install -y --no-install-recommends -t "${backports_target}" "${cockpit_pkgs[@]}"
    else
      apt-get install -y --no-install-recommends "${cockpit_pkgs[@]}"
    fi
    log_ok "Cockpit modular instalado: $(join_spaces "${cockpit_pkgs[@]}")"
  else
    log_ok "Cockpit modular ya estaba instalado ($(join_spaces "${cockpit_pkgs[@]}"))."
  fi

  # Guardia explícita: confirmar que no se colaron NetworkManager ni cockpit-pcp
  if is_pkg_installed "network-manager"; then
    log_warn "ATENCIÓN: network-manager está instalado en el sistema (verificar que Netplan siga con systemd-networkd)."
  fi
  if is_pkg_installed "cockpit-pcp"; then
    log_warn "ATENCIÓN: cockpit-pcp detectado; removiéndolo para evitar escrituras continuas en el HDD..."
    apt-get purge -y cockpit-pcp
  fi

  # Deshabilitar cockpit.service fijo si existe; usar SOLO cockpit.socket (0 MB RAM idle)
  if unit_exists "cockpit.socket"; then
    systemctl enable --now cockpit.socket
    log_ok "cockpit.socket activo en puerto 9090 (activación bajo demanda = 0 MB RAM en reposo)."
  else
    log_warn "No se encontró cockpit.socket tras la instalación."
  fi
}

configure_ufw_firewall() {
  if [[ "${SKIP_UFW}" == "1" ]]; then
    log_info "SKIP_UFW=1 activo; omitiendo configuración de firewall."
    return 0
  fi

  if is_dry_run; then
    log_dry "Aplicaría reglas UFW anti-lockout (OpenSSH primero, media LAN RFC1918, habilitaría UFW)."
    return 0
  fi

  if ! is_pkg_installed "ufw"; then
    ensure_apt_healthy
    apt-get update -qq
    apt-get install -y --no-install-recommends ufw
  fi

  log_info "Configurando UFW en orden estricto anti-lockout..."

  # 1. SIEMPRE permitir SSH primero antes de cualquier default deny o enable
  ufw allow OpenSSH comment 'SSH remoto (anti-lockout)' >/dev/null

  # 2. Políticas base
  ufw default deny incoming >/dev/null
  ufw default allow outgoing >/dev/null

  # 3. mDNS y streaming multimedia (LAN)
  ufw allow 5353/udp comment 'Avahi mDNS' >/dev/null
  ufw allow 8096/tcp comment 'Jellyfin Web UI' >/dev/null
  ufw allow 32400/tcp comment 'Plex Media Server' >/dev/null

  # 4. Gestión interna, Samba y stack *arr acotados a subredes privadas RFC1918
  local -a lan_subnets=(
    "10.0.0.0/8"
    "172.16.0.0/12"
    "192.168.0.0/16"
  )
  local -a lan_tcp_rules=(
    "9090:Cockpit Web Console"
    "9443:Portainer HTTPS"
    "445:Samba SMB (macOS Finder)"
    "8080:qBittorrent WebUI"
    "9696:Prowlarr"
    "8989:Sonarr"
    "7878:Radarr"
    "8686:Lidarr"
    "6767:Bazarr"
  )

  local subnet entry port comment
  for subnet in "${lan_subnets[@]}"; do
    for entry in "${lan_tcp_rules[@]}"; do
      port="${entry%%:*}"
      comment="${entry#*:}"
      ufw allow from "${subnet}" to any port "${port}" proto tcp comment "${comment}" >/dev/null
    done
  done

  # 5. Validar que SSH figura en las reglas antes de habilitar
  if ! ufw show added 2>/dev/null | grep -Eq 'OpenSSH|22/tcp'; then
    die "Regla SSH ausente en UFW; abortando enable para evitar lockout."
  fi

  ufw --force enable >/dev/null
  log_ok "UFW activo con protección anti-lockout (SSH abierto, gestión acotada a RFC1918)."
}

main() {
  require_root
  log_info "Aplicando hardening de hardware Ideapad 320, Avahi, Cockpit modular y UFW..."

  configure_ideapad_wifi_hardening
  configure_headless_lid
  configure_avahi_mdns
  install_cockpit_modular
  configure_ufw_firewall

  log_ok "Módulo 05 (Hardware, Cockpit & UFW) finalizado."
}

main "$@"

