#!/usr/bin/env bash
# ==============================================================================
# Módulo 05: Hardening bare-metal Lenovo Ideapad 320, Cockpit modular y UFW
# - Blacklist ideapad_laptop (falso hard-block rfkill) + nouveau/nvidiafb (940MX) + netplan 0600
# - Servicio systemd wifi-hardening (desbloqueo /sys/class/rfkill + power_save off)
# - Tapa cerrada sin suspensión (logind drop-in) + Avahi mDNS + anuncio SMB
# - Cockpit modular (cockpit-ws/bridge/system/storaged + cockpit-files oficial)
#   STRICT: sin NetworkManager y sin cockpit-pcp
# - UFW en orden anti-lockout (OpenSSH primero; portal :80/:443 y gestión en RFC1918)
# - Alias mDNS del portal (avahi-publish -a). Nunca hostnamectl set-hostname.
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
readonly NOUVEAU_BLACKLIST_FILE="/etc/modprobe.d/blacklist-nouveau.conf"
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

  # 1b. Blacklist nouveau/nvidiafb (aísla NVIDIA 940MX para evitar cuelgues PCIe/DMAR
  #     en kernels nuevos, manteniendo Intel HD 620 i915 activa para QuickSync)
  local tmp_nv
  tmp_nv="$(mktemp)"
  cat <<'EOF' > "${tmp_nv}"
# Ignora la NVIDIA GeForce 940MX (01:00.0) en Lenovo Ideapad 320-15IKB.
# Evita DMAR faults y hang PCIe (timer: stalled at ffffffffffffffff) de nouveau.
# Mantiene Intel HD 620 (i915 / /dev/dri) activa para QuickSync.
blacklist nouveau
blacklist nvidiafb
blacklist rivafb
options nouveau modeset=0
install nouveau /bin/false
install nvidiafb /bin/false
EOF

  if [[ -f "${NOUVEAU_BLACKLIST_FILE}" ]] && cmp -s "${tmp_nv}" "${NOUVEAU_BLACKLIST_FILE}"; then
    rm -f "${tmp_nv}"
    log_ok "${NOUVEAU_BLACKLIST_FILE} ya está configurado."
  else
    if is_dry_run; then
      rm -f "${tmp_nv}"
      log_dry "Escribiría ${NOUVEAU_BLACKLIST_FILE} y ejecutaría update-initramfs -u -k all."
    else
      install -d -m 0755 /etc/modprobe.d
      install -m 0644 "${tmp_nv}" "${NOUVEAU_BLACKLIST_FILE}"
      rm -f "${tmp_nv}"
      initramfs_dirty=1
      log_ok "Blacklist escrito en ${NOUVEAU_BLACKLIST_FILE}."
    fi
  fi

  if ! is_dry_run; then
    if grep -Fxq "ideapad_laptop" <<<"$(lsmod 2>/dev/null | awk '{print $1}')"; then
      log_info "Descargando módulo ideapad_laptop en caliente..."
      modprobe -r ideapad_laptop || log_warn "No se pudo descargar ideapad_laptop en vivo; aplicará tras reinicio."
    fi
    if grep -Fxq "nouveau" <<<"$(lsmod 2>/dev/null | awk '{print $1}')"; then
      log_info "Descargando módulo nouveau en caliente..."
      modprobe -r nouveau || log_warn "No se pudo descargar nouveau en vivo; aplicará tras reinicio."
    fi
    if [[ "${initramfs_dirty}" -eq 1 ]] && command -v update-initramfs >/dev/null 2>&1; then
      log_info "Actualizando initramfs para todos los kernels instalados..."
      update-initramfs -u -k all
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
    log_dry "Habilitaría avahi-daemon, anuncio SMB y alias mDNS del portal (avahi-publish -a, sin hostnamectl)."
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
  configure_portal_mdns_aliases
}

# IPv4 de la LAN (RFC1918). Una IP pública de VPS no cuenta: mDNS no sale de la red.
portal_lan_ipv4() {
  local ip cand
  ip="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i <= NF; i++) if ($i == "src") { print $(i + 1); exit }}' || true)"
  is_rfc1918() {
    local addr="$1" second
    [[ "${addr}" =~ ^10\. ]] && return 0
    [[ "${addr}" =~ ^192\.168\. ]] && return 0
    if [[ "${addr}" =~ ^172\.([0-9]+)\. ]]; then
      second="${BASH_REMATCH[1]}"
      [[ "${second}" -ge 16 && "${second}" -le 31 ]] && return 0
    fi
    return 1
  }
  if is_rfc1918 "${ip:-}"; then
    printf '%s\n' "${ip}"
    return 0
  fi
  while read -r cand; do
    cand="${cand%%/*}"
    if is_rfc1918 "${cand}"; then
      printf '%s\n' "${cand}"
      return 0
    fi
  done < <(ip -4 -o addr show scope global 2>/dev/null | awk '{ print $4 }')
  return 1
}

configure_portal_mdns_aliases() {
  local env_file="/opt/stacks/media/.env"
  local portal_mdns="auto"
  local portal_names="fandango3.local,murray.local"
  local unit="/etc/systemd/system/scumm-mdns-alias.service"
  local helper="/usr/local/sbin/scumm-mdns-alias.sh"

  if [[ -r "${env_file}" ]]; then
    portal_mdns="$(read_env_var "${env_file}" "PORTAL_MDNS" "auto")"
    portal_names="$(read_env_var "${env_file}" "PORTAL_MDNS_NAMES" "fandango3.local,murray.local")"
  fi
  [[ -z "${portal_mdns}" ]] && portal_mdns="auto"
  [[ -z "${portal_names}" ]] && portal_names="fandango3.local,murray.local"
  portal_names="${portal_names//[[:space:]]/}"
  if [[ ! "${portal_names}" =~ ^[A-Za-z0-9.,-]+$ ]]; then
    log_warn "PORTAL_MDNS_NAMES inválido ('${portal_names}'); uso fandango3.local,murray.local."
    portal_names="fandango3.local,murray.local"
  fi

  disable_alias_unit() {
    if [[ -f "${unit}" ]]; then
      systemctl disable --now scumm-mdns-alias.service >/dev/null 2>&1 || true
    fi
  }

  if [[ "${portal_mdns}" == "0" ]]; then
    disable_alias_unit
    log_info "PORTAL_MDNS=0; alias .local apagados. scumm-portal sigue en :80/:443."
    return 0
  fi

  if ! is_pkg_installed "avahi-daemon" || ! systemctl is-active --quiet avahi-daemon.service; then
    disable_alias_unit
    log_info "Sin avahi-daemon activo; no publico alias .local. El portal igual escucha."
    return 0
  fi

  local lan_ip short short_local name kept=""
  lan_ip="$(portal_lan_ipv4 || true)"
  if [[ -z "${lan_ip}" ]]; then
    disable_alias_unit
    log_info "Sin IPv4 RFC1918; scumm-mdns-alias.service queda disabled (VPS). El contenedor sigue."
    return 0
  fi

  short="$(hostname -s 2>/dev/null || hostname)"
  short_local="$(printf '%s.local' "${short}" | tr '[:upper:]' '[:lower:]')"
  IFS=',' read -r -a raw_names <<< "${portal_names}"
  for name in "${raw_names[@]}"; do
    name="$(printf '%s' "${name}" | tr '[:upper:]' '[:lower:]')"
    [[ -z "${name}" ]] && continue
    if [[ "${name}" == "${short_local}" ]]; then
      log_info "No republico ${name}: es el hostname y Avahi ya lo anuncia."
      continue
    fi
    kept+="${kept:+,}${name}"
  done
  if [[ -z "${kept}" ]]; then
    disable_alias_unit
    log_info "PORTAL_MDNS_NAMES no agrega nada al hostname; alias unit disabled."
    return 0
  fi

  if ! is_pkg_installed "avahi-utils"; then
    ensure_apt_healthy
    apt-get update -qq
    apt-get install -y --no-install-recommends avahi-utils
  fi

  local tmp_helper
  tmp_helper="$(mktemp)"
  cat <<'EOF' > "${tmp_helper}"
#!/usr/bin/env bash
# Publica A records extra. No llama a hostnamectl. Se queda en foreground.
set -euo pipefail

is_rfc1918() {
  local addr="$1" second
  [[ "${addr}" =~ ^10\. ]] && return 0
  [[ "${addr}" =~ ^192\.168\. ]] && return 0
  if [[ "${addr}" =~ ^172\.([0-9]+)\. ]]; then
    second="${BASH_REMATCH[1]}"
    [[ "${second}" -ge 16 && "${second}" -le 31 ]] && return 0
  fi
  return 1
}

primary_lan_ip() {
  local ip cand
  ip="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i <= NF; i++) if ($i == "src") { print $(i + 1); exit }}' || true)"
  if is_rfc1918 "${ip:-}"; then
    printf '%s\n' "${ip}"
    return 0
  fi
  while read -r cand; do
    cand="${cand%%/*}"
    if is_rfc1918 "${cand}"; then
      printf '%s\n' "${cand}"
      return 0
    fi
  done < <(ip -4 -o addr show scope global 2>/dev/null | awk '{ print $4 }')
  return 1
}

lan_ip="$(primary_lan_ip || true)"
if [[ -z "${lan_ip}" ]]; then
  printf '%s\n' "scumm-mdns: sin IPv4 RFC1918; no publico alias." >&2
  exit 1
fi

short="$(hostname -s 2>/dev/null || hostname)"
short_local="$(printf '%s.local' "${short}" | tr '[:upper:]' '[:lower:]')"
names="${PORTAL_MDNS_NAMES:-fandango3.local,murray.local}"

pids=()
cleanup() {
  local pid
  for pid in ${pids[@]+"${pids[@]}"}; do
    kill "${pid}" 2>/dev/null || true
  done
}
trap cleanup EXIT INT TERM

count=0
IFS=',' read -r -a raw <<< "${names}"
for name in "${raw[@]}"; do
  name="$(printf '%s' "${name}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
  [[ -z "${name}" ]] && continue
  if [[ "${name}" == "${short_local}" ]]; then
    printf '%s\n' "scumm-mdns: omito ${name} (Avahi ya lo publica como hostname)." >&2
    continue
  fi
  avahi-publish -f -a "${name}" "${lan_ip}" &
  pids+=("$!")
  count=$((count + 1))
done

if [[ "${count}" -eq 0 ]]; then
  printf '%s\n' "scumm-mdns: ningun alias distinto del hostname." >&2
  exit 0
fi

wait -n
exit 1
EOF

  if [[ ! -f "${helper}" ]] || ! cmp -s "${tmp_helper}" "${helper}"; then
    install -d -m 0755 /usr/local/sbin
    install -m 0755 "${tmp_helper}" "${helper}"
  fi
  rm -f "${tmp_helper}"

  local tmp_unit changed=0
  tmp_unit="$(mktemp)"
  cat <<EOF > "${tmp_unit}"
[Unit]
Description=SCUMM mDNS aliases — A records .local sin hostnamectl
After=network-online.target avahi-daemon.service
Wants=network-online.target avahi-daemon.service

[Service]
Type=simple
Environment=PORTAL_MDNS_NAMES=${kept}
ExecStart=${helper}
Restart=on-failure
RestartSec=15
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict

[Install]
WantedBy=multi-user.target
EOF

  if [[ ! -f "${unit}" ]] || ! cmp -s "${tmp_unit}" "${unit}"; then
    install -m 0644 "${tmp_unit}" "${unit}"
    changed=1
  fi
  rm -f "${tmp_unit}"

  if [[ "${changed}" -eq 1 ]]; then
    systemctl daemon-reload
  fi
  systemctl enable --now scumm-mdns-alias.service
  if [[ "${changed}" -eq 1 ]]; then
    systemctl restart scumm-mdns-alias.service
  fi
  log_ok "Alias mDNS activos (${kept} -> ${lan_ip}) sin tocar el hostname."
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
    "80:Workbench portal HTTP"
    "443:Workbench portal HTTPS"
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

