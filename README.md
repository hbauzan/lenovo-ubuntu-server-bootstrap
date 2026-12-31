# Lenovo Ideapad 320-15IKB — Zero-to-One Reproducible Home Server (Murray Edition)

> *«Un servidor sin idempotencia dura menos que una jarra de peltre con grog.»*

Bootstrap modular, **idempotente**, **auto-reparable** y **cloud-portable** (`set -euo pipefail`) para transformar una instalación limpia de **Ubuntu Server LTS (`minimized`)** en un servidor casero *headless* completo: **LVM al 100%**, cero Snap, hardware Lenovo endurecido, **Cockpit modular** sin `NetworkManager`, stack multimedia completo con **hardlinks atómicos**, cableado API automático (`*arr` + qBittorrent v5 + Byparr + Recyclarr v8 + Bazarr), **Samba optimizado para macOS Finder** y backups diarios SQLite online hacia local + Google Drive (`rclone`).

---

## 1. Ejecución rápida (One-liner re-entrante y auto-reparable)

Corrés esta línea desde SSH en la Lenovo (sirve tanto para **empezar de cero** como para **reparar si se colgó algo, se cortó la luz o faltó configurar un servicio**):

```bash
curl -fsSL https://raw.githubusercontent.com/hbauzan/lenovo-ubuntu-server-bootstrap/main/murrayplagaimortal.sh | sudo bash
```

*(El alias clásico `install.sh` sigue funcionando y delega directo a `murrayplagaimortal.sh`)*:

```bash
curl -fsSL https://raw.githubusercontent.com/hbauzan/lenovo-ubuntu-server-bootstrap/main/install.sh | sudo bash
```

### Qué hace al arrancar
1. **Autocuración previa:** adquiere lock exclusivo (`flock`) y repara cualquier `dpkg`/`apt` cortado (`dpkg --configure -a` + `apt-get install -f -y`).
2. **Tablero "Dónde Estamos":** inspecciona el estado real de los 9 bloques (`base-packages` + `00`..`07`: `[HECHO]`, `[PENDIENTE]`, `[REPARAR]`, `[LEGACY]`).
3. **Selector de modo (si detecta instalación previa):**
   * **`[0] Modo Catalejo` (`--info` / default si los 9/9 bloques están en `HECHO`):** solo lectura; reconstruye y muestra en vivo todos los accesos, puertos, credenciales (`.env`), estado del cableado `*arr`, hardware y backups sin modificar nada.
   * **`[1] Modo Plaga Inmortal` (default si falta algo por instalar/reparar):** repara/actualiza lo que falte, retira el viejo `media-base`, migra pelis/series viejas por rename atómico y **conserva tu `.env` y configs**.
   * **`[2] Modo Caldero Vudú` (`--fresh-configs`):** wipea contenedores, configs y `.env` viejos y re-arma/re-cablea todo de cero **conservando intactas tus pelis/series en `/srv/media`**.
   * **`[3] Modo Pollo Diablo` (`--wipe-all --confirm-bigwhoop`):** wipea TODO (configs + `/srv/media`) previa confirmación explícita `BIGWHOOP`.
4. **Wizard único de credenciales dedicadas (cero wizards manuales):** al crear el stack (o con `--set-credentials`) te pide un **usuario dedicado sin privilegios Linux/sudo** (por defecto `murray`, separado de tu cuenta SSH/Cockpit) y una contraseña única (mín. 12 caracteres, o autogenerada). Luego configura automáticamente **Jellyfin (+ bibliotecas), Portainer (+ entorno local), qBittorrent, Prowlarr, Sonarr, Radarr, Lidarr, Bazarr, Recyclarr y Samba SMB**, corre `audit.sh` y te muestra las URLs + credenciales.

### Flags útiles vía pipe

```bash
# Ver ficha completa de accesos, puertos y credenciales (read-only)
curl -fsSL https://raw.githubusercontent.com/hbauzan/lenovo-ubuntu-server-bootstrap/main/murrayplagaimortal.sh | sudo bash -s -- --info

# Igual pero ocultando contraseñas y API keys (seguro para compartir)
curl -fsSL https://raw.githubusercontent.com/hbauzan/lenovo-ubuntu-server-bootstrap/main/murrayplagaimortal.sh | sudo bash -s -- --info --no-secrets

# Simular sin tocar el sistema
curl -fsSL https://raw.githubusercontent.com/hbauzan/lenovo-ubuntu-server-bootstrap/main/murrayplagaimortal.sh | sudo bash -s -- --dry-run

# Reinstalar configs y stack de cero (abre wizard de credenciales dedicadas; conserva pelis/series en /srv/media)
curl -fsSL https://raw.githubusercontent.com/hbauzan/lenovo-ubuntu-server-bootstrap/main/murrayplagaimortal.sh | sudo bash -s -- --fresh-configs

# Cambiar el usuario/contraseña único de todas las apps y SMB sin borrar tus configs
curl -fsSL https://raw.githubusercontent.com/hbauzan/lenovo-ubuntu-server-bootstrap/main/murrayplagaimortal.sh | sudo bash -s -- --preserve --from 04 --set-credentials

# Solo sincronizar paquetes base faltantes (red/diagnóstico/core, sin tocar Docker ni configs)
curl -fsSL https://raw.githubusercontent.com/hbauzan/lenovo-ubuntu-server-bootstrap/main/murrayplagaimortal.sh | sudo bash -s -- --packages-only

# Simular sincronización de paquetes base sin mutar el sistema
curl -fsSL https://raw.githubusercontent.com/hbauzan/lenovo-ubuntu-server-bootstrap/main/murrayplagaimortal.sh | sudo bash -s -- --packages-only --dry-run

# Solo correr la auditoría read-only
curl -fsSL https://raw.githubusercontent.com/hbauzan/lenovo-ubuntu-server-bootstrap/main/murrayplagaimortal.sh | sudo bash -s -- --audit-only

# Correr únicamente un módulo puntual (ej: hardware + Cockpit + UFW)
curl -fsSL https://raw.githubusercontent.com/hbauzan/lenovo-ubuntu-server-bootstrap/main/murrayplagaimortal.sh | sudo bash -s -- --only 05
```

---

## 2. Recuperación de Wi-Fi tras instalación offline (Ideapad 320-15IKB)

En el Ideapad 320-15IKB el módulo `ideapad_laptop` suele disparar un falso *hard-block* de `rfkill` sobre la placa Intel Wireless-AC 3165 (`wlp3s0`). Si instalaste Ubuntu Server `minimized` offline y todavía no tenés internet para correr el one-liner:

```bash
# 1. Descargar el culpable y desbloquear radios vía sysfs (no requiere binario rfkill)
sudo modprobe -r ideapad_laptop
for f in /sys/class/rfkill/rfkill*/soft; do echo 0 | sudo tee "$f"; done

# 2. Configurar Netplan con permisos 0600 (ajustá SSID y clave)
sudo tee /etc/netplan/50-wifi.yaml >/dev/null <<'EOF'
network:
  version: 2
  renderer: networkd
  wifis:
    wlp3s0:
      dhcp4: true
      access-points:
        "TU_SSID_WIFI":
          password: "TU_PASSWORD_WIFI"
EOF
sudo chmod 600 /etc/netplan/50-wifi.yaml
sudo netplan apply

# 3. Confirmar salida a internet y disparar murrayplagaimortal.sh
ip -4 a show wlp3s0 && ping -c 2 1.1.1.1
```

Una vez online, `murrayplagaimortal.sh` (Módulo `05`) deja el blacklist permanente en `/etc/modprobe.d/blacklist-ideapad.conf`, reconstruye `initramfs` y activa `wifi-hardening.service` (`power_save off` en cada arranque).

---

## 3. Arquitectura y componentes

| Componente | Responsabilidad |
| :--- | :--- |
| `murrayplagaimortal.sh` / `install.sh` | Orquestador principal re-entrante, tablero pre-flight, lock + reparación `dpkg`/`apt`, 3 modos de reinstalación, arranque del stack, cableado API y auditoría final. |
| `modules/00-storage-lvm.sh` | Detecta extents libres en el Volume Group raíz de Ubuntu (~830 GB sin asignar por defecto) y expande con `lvextend -l +100%FREE -r` en vivo. |
| `modules/01-remove-snaps.sh` | Purga completa de `snapd`, desmonta `/snap/*`, limpia residuos y crea `/etc/apt/preferences.d/nosnap.pref` (`Pin-Priority: -10`). |
| `modules/02-disable-bloat.sh` | Crea `/etc/cloud/cloud-init.disabled`, enmascara dinámicamente las units `cloud-init*`, detiene `multipathd` y `apport`, y ejecuta `systemctl reset-failed`. |
| `modules/03-tune-memory-io.sh` | Aplica `/etc/sysctl.d/99-homeserver.conf`, dimensiona `/dev/shm` de forma segura (50% de RAM usable con tope `10G` → `9G` en `18Gi` reales; overridable con `SHM_SIZE`), remonta en caliente y activa `smartd`. |
| `modules/04-setup-docker.sh` | Instala Docker CE oficial, rotación de logs (`10m` x `3`), layout unificado `/srv/media/{torrents,library}/{movies,tv,music}` (hardlinks), migración de `media-base`, `.env` + `samba.env` y MOTD zero-cost de Murray. |
| `modules/05-hardware-cockpit.sh` | Blacklist `ideapad_laptop` + `update-initramfs`, `wifi-hardening.service`, tapa cerrada sin suspensión, `avahi-daemon` + `/etc/avahi/services/smb.service`, alias mDNS del portal (`avahi-publish -a`, sin `hostnamectl`), **Cockpit modular** (`cockpit-ws`, `cockpit-bridge`, `cockpit-system`, `cockpit-storaged`, `cockpit-files` sin `NetworkManager` ni `cockpit-pcp`) y **UFW** anti-lockout (SSH primero; :80/:443 solo RFC1918). |
| `modules/06-config-backups.sh` | Instala `/usr/local/sbin/murray-backup-configs.sh`, `/etc/media-backup.env` (`0600`) y el timer diario `media-config-backup.timer` (04:15 + jitter 20m). |
| `stacks/media/` | Core 100% cloud-portable (`docker-compose.yml`) + override bare-metal Lenovo (`docker-compose.lenovo.yml` con `/dev/dri`, `RENDER_GID`/`VIDEO_GID` y `/dev/shm:/transcode`) + Recyclarr v8 (`recyclarr/recyclarr.yml`). |
| `scripts/wire-arr-stack.sh` | Cableado API idempotente: qBittorrent v5 (PBKDF2 + tuning libtorrent v2 HDD + categorías), Prowlarr → Byparr (`cloudflare`) + `*arr` (`fullSync`) + trackers públicos, `*arr` → qBittorrent + root folders + hardlinks, Bazarr (EN+ES + proveedores gratis), Recyclarr v8 `sync`. |
| `scripts/backup-configs.sh` | Snapshots seguros SQLite online (`sqlite3 .backup`), exclusión de cachés/portadas pesadas, cifrado simétrico OpenSSL opcional, rotación local 7d y sync/poda `rclone`. |
| `scripts/audit.sh` | Auditoría read-only de disco, LVM, `/dev/shm`, S.M.A.R.T., Wi-Fi/rfkill, QuickSync, ausencia de bloat, UFW, Cockpit, salud de contenedores, backups y APIs internas. |
| `scripts/murray-info.sh` | Comando global `murray-info` (`/usr/local/bin/murray-info`): ficha técnica 100% read-only que reconstruye accesos, puertos, credenciales (`.env`), API keys, cableado `*arr` y estado de backups (soporta `--no-secrets` y `--show-api-keys`). |

### Servicios y puertos del stack (`media_net`)

| Servicio | Puerto | Notas |
| :--- | :---: | :--- |
| **scumm-portal** *(Workbench 1.3)* | `80` / `443` | Launcher estático. HTTP responde 301 a HTTPS. CA interna de Caddy por defecto |
| **Jellyfin** | `8096` | Streaming default con QuickSync + `/transcode` en RAM (`/dev/shm`) |
| **Plex** *(perfil `plex`)* | `32400` | Opcional: `docker compose --profile plex up -d plex` |
| **Portainer CE LTS** | `9443` | Gestión visual Docker HTTPS |
| **Cockpit** *(host socket)* | `9090` | 0 MB RAM idle; Storage (`udisks2`) + Files (`cockpit-files`) |
| **qBittorrent v5** | `8080` | Libtorrent v2 `SimplePreadPwrite`, `MemoryWorkingSetLimit=2048`, categorías `movies`/`tv`/`music` |
| **Prowlarr** | `9696` | Hub de indexers conectado a Byparr + Sonarr/Radarr/Lidarr |
| **Byparr** | *(interno `8191`)* | Drop-in FlareSolverr para Cloudflare Turnstile (`shm_size: 1gb`) |
| **Sonarr / Radarr / Lidarr** | `8989` / `7878` / `8686` | Hardlinks forzados (`copyUsingHardlinks: true`) sobre `/data` |
| **Bazarr** | `6767` | Perfil `English + Spanish` + `gestdown`, `podnapisi`, `yifysubtitles`, `tvsubtitles` |
| **Recyclarr v8** *(perfil `tools`)* | *(on-demand)* | TRaSH Guides v8 1080p sin Remuxes (`docker compose run --rm recyclarr sync`) |
| **Samba** | `445` | `ghcr.io/servercontainers/samba` con `vfs_fruit` + `streams_xattr` para macOS Finder |

### Portal Workbench

`scumm-portal` entra en el mismo `docker compose up -d` que el resto, sin profile. **[1] Plaga Inmortal** lo instala y refresca `/opt/stacks/media/scumm-portal/` en un host que ya existe. **[2] Caldero Vudú** y **[3] Pollo Diablo** no tienen nada que ver con habilitarlo.

La interfaz emula **Amiga Workbench 1.3 (1988)** en 4 tintas estrictas (`#0055AA`, `#FFFFFF`, `#000000`, `#FF8800`) y puntero `Sprite 0` rojo-coral a `2×`:
- **Escritorio limpio:** arranca con el disco `fandango3`, que contiene `System` (`Cockpit`, `Portainer`), `Utilities` (`Clock` analógico/digital en vivo), `Media` con calaverita (`Jellyfin`, `Plex`, `Bazarr`, `Samba`), `Pirate` con calaverita (`qBittorrent`, `Prowlarr`, `Sonarr`, `Radarr`, `Lidarr`), **`Murray`** (calavera Workbench 1.3) y `Trashcan`.
- **Murray AI:** doble clic en `fandango3 → Murray` abre la ventana 4-pen. El LLM y `murray-ask-api` siguen en **0 MB** hasta que confirmás el arranque. El flujo es Offline / Pre-Flight / progreso de wake con ETA / chat + handoffs + `[Sleep]`. El proxy es el mismo `:443` de `scumm-portal` (`murray-ask-api.socket`); no hay puertos UFW nuevos.
- **Multi-ventana y persistencia:** el clic enfoca sin alterar el Z-order (`To-Back` / `To-Front` dedicados), y el estado de ventanas, íconos y modo de `Clock` se guarda automáticamente en `localStorage` (`scumm-portal-wb13-v2`).
- **Menú contextual (clic derecho):** incluye `Special → Restart`, que limpia el snapshot y ejecuta la secuencia **Guru Meditation → mano Kickstart 1.3 → AmigaDOS → escritorio limpio**.

En el homelab, UFW deja entrar a `:80` y `:443` solo desde RFC1918 (`10/8`, `172.16/12`, `192.168/16`). Eso no contiene el portal en un VPS: Docker publica los puertos en `nat PREROUTING` / `DOCKER-USER` y se salta ufw. Ahí el cerrojo es el firewall de la nube, y `PORTAL_MDNS=0`.

TLS por defecto es la CA interna de Caddy (`TLS_MODE=internal`), sin secretos nuevos. El certificado raíz queda en el volumen de datos, no en tmpfs:

```text
${CONFIG_ROOT}/scumm-portal/data/caddy/pki/authorities/local/root.crt
```

En macOS, copiá ese `root.crt` una vez y agregalo al llavero de inicio de sesión. Si rotás el volumen, la CA cambia y hay que confiar la nueva. Un nombre `.local` no puede obtener un certificado público. Para `threepwood.uy` (u otro dominio real) hace falta `TLS_MODE=acme` más `PORTAL_DOMAIN` y `ACME_EMAIL`; si falta el dominio o el mail, el contenedor sale con una línea de log en vez de servir un certificado roto.

Los íconos abren `http(s)://<el-hostname-de-la-página>:<puerto>/`. `fandango3.local` y `murray.local` son alias mDNS, no un `hostnamectl set-hostname`.

---

## 4. Operación diaria (Wiring, Auditoría y Recyclarr)

```bash
# Ver ficha completa de URLs, puertos y credenciales (sin sudo ni curl)
murray-info
murray-info --no-secrets

# Re-ejecutar cableado API completo (idempotente)
sudo /opt/stacks/media/wire-arr-stack.sh

# Correr auditoría read-only de salud del host + stack
sudo /opt/stacks/media/audit.sh

# Re-sincronizar perfiles TRaSH Guides v8 manualmente
cd /opt/stacks/media && docker compose --profile tools run --rm recyclarr sync
```

> **Tip Bazarr (opcional):** Para cobertura máxima en español latino/castellano, creá una cuenta gratuita en [opensubtitles.com](https://www.opensubtitles.com) y agregala en `Bazarr → Settings → Providers → OpenSubtitles.com`.

---

## 5. Montar `/srv/media` en macOS Finder

1. En **macOS Finder**, presioná **`Cmd + K`** (*Conectarse al servidor*).
2. Ingresá:
   ```text
   smb://<hostname>.local/media
   ```
   *(o usá la IP LAN de la Lenovo si tu router bloquea mDNS).*
3. Iniciá sesión con **`MEDIA_USER`** y **`MEDIA_PASS`** definidos en `/opt/stacks/media/.env`.
4. La carpeta ya está optimizada con `vfs_fruit` + `streams_xattr` y permisos `PUID/PGID` alineados con `*arr` y qBittorrent.

---

## 6. Discos USB externos y Caddy SATA en Cockpit

Cockpit corre activado por socket (`cockpit.socket` = **0 MB RAM en reposo**):
1. Abrí `https://<hostname>.local:9090` e iniciá sesión con tu usuario Linux (`sudo`).
2. En **Storage** (`cockpit-storaged`) podés inspeccionar, formatear y montar discos externos USB o un segundo disco en el *optical-bay SATA caddy* (con soporte `ext4`, `ntfs-3g` y `exfatprogs` ya instalados).
3. En **Files** (`cockpit-files`) podés explorar, mover o copiar archivos localmente en el disco sin cuellos de botella por red ni problemas de *mount propagation* de Docker.

---

## 7. Backups diarios a Google Drive (`rclone` headless desde macOS)

El timer `media-config-backup.timer` ya genera backups diarios locales en `/srv/backups/configs/` con rotación de 7 días y snapshots SQLite seguros. Para sumar subida automática a Google Drive desde un servidor *headless*:

### Paso 1 — Obtener token OAuth en tu Mac (con navegador)
```bash
# En macOS (si no tenés rclone: brew install rclone)
rclone authorize "drive"
```
Logueate con tu cuenta de Google en el navegador y copiá el bloque JSON completo que imprime la terminal (`{"access_token":...}`).

### Paso 2 — Configurar el remote en la Lenovo por SSH
```bash
rclone config
# n) New remote -> name: gdrive
# Storage -> drive (Google Drive)
# client_id / client_secret -> Enter (vacío)
# scope -> 1 (Full access) o 3 (drive.file)
# service_account_file -> Enter
# Edit advanced config? -> n
# Use web browser to automatically authenticate? -> n   <-- CLAVE EN HEADLESS
# Pegá el JSON de 'rclone authorize "drive"' de tu Mac
# Configure as Shared Drive? -> n -> y -> q

# Probar conectividad
rclone mkdir gdrive:fandango-backups
rclone lsd gdrive:
```

### Paso 3 — Activar sync off-site (y cifrado opcional)
Editá `/etc/media-backup.env`:
```bash
sudo nano /etc/media-backup.env
```
Definí:
```dotenv
RCLONE_REMOTE=gdrive:fandango-backups
# Opcional: cifrado AES-256-CBC (PBKDF2) antes de subir a Drive
BACKUP_ENCRYPTION_KEY=tu_clave_maestra_larga_y_segura
```

Dispará una prueba inmediata y verificá:
```bash
sudo systemctl start media-config-backup.service
sudo journalctl -u media-config-backup.service -n 30 --no-pager
```

### Cómo restaurar un backup cifrado (`.tar.gz.enc`)
```bash
openssl enc -d -aes-256-cbc -pbkdf2 -iter 100000 \
  -in /srv/backups/configs/<archivo>.tar.gz.enc \
  -out /tmp/restore.tar.gz
tar -xzf /tmp/restore.tar.gz -C /tmp/restore-staging
```

---

## 8. Migración de `stacks/media/` a un VPS en la Nube

El archivo `stacks/media/docker-compose.yml` no contiene ni una sola referencia al hardware de la Lenovo (`/dev/dri`, `/dev/shm` o Wi-Fi). Para migrar el stack entero a un VPS (Hetzner, AWS, GCP, etc.):

1. Copiá `stacks/media/` (sin `docker-compose.lenovo.yml`) y tu último backup de configs al VPS.
2. En el `.env` del VPS cambiá únicamente estas dos líneas:
   ```dotenv
   COMPOSE_FILE=docker-compose.yml
   BIND_ADDR=127.0.0.1
   ```
3. Exponé los servicios que necesites vía reverse proxy (Caddy/Traefik) o túnel privado (WireGuard/Tailscale).
4. Levantá con `docker compose up -d` y corré `wire-arr-stack.sh`. Cero cambios al Compose base.
5. El portal no sigue a `BIND_ADDR`. En el VPS poné `PORTAL_MDNS=0` y, si el firewall de la nube es el cerrojo, `EDGE_BIND_IP` en la IP pública o en `0.0.0.0`. ufw no lo contiene. Un `.local` no saca certificado público; para el dominio real, `TLS_MODE=acme`.

*(Si corrés `murrayplagaimortal.sh` en un VPS Ubuntu, podés pasar `KEEP_CLOUD_INIT=1 SKIP_BARE_METAL_HW=1 ENABLE_LENOVO_OVERRIDE=0` para respetar `cloud-init` y omitir el hardening físico de la laptop).*

---

## 9. Asistente local Option A (`murray-ask`)

Murray habla por SSH (`murray-ask`) y también desde el portal Workbench 1.3 (`fandango3 → Murray`). El módulo 07 deja `murray-ask` en `/usr/local/bin` y publica `/api/ask/*` en el `:443` ya existente de `scumm-portal`. El LLM (`murray-llm`) y `murray-ask-api.service` siguen en **0 MB** hasta que los invocás: abrir la ventana solo consulta `GET /api/ask/preflight`; `[Levantar Murray]` es explícito. La GUI replica el CLI: perfil `normal` (4B) o `solo` (30B-A3B), contextos combinables, `[Deep]` / `--deep`, persona Murray/Concise, y handoffs versionados compartidos (`murray-ask --list-handoffs`). `[Sleep]` devuelve ambos procesos a 0 MB.

```bash
# Ver scopes y chunks de los SQLite instalados
murray-ask --contexts

# Pregunta one-shot (perfil normal Qwen3-4B-Instruct-2507; el media stack sigue arriba)
murray-ask -c fandango3,arr "¿por qué Prowlarr a veces tira 429?"

# Contexto RAG mas profundo (evidence_max=2000; default 1000)
murray-ask --deep -c fandango3,arr "¿por qué Prowlarr a veces tira 429?"

# Modo seco, sin quips
murray-ask --concise --quiet-lore -c ubuntu,samba "¿qué hace vfs_fruit?"

# Full power 30B (pausa el media pesado; --stop lo restaura)
murray-ask --solo --concise -c fandango3 "resumí la arquitectura de hardlinks"
murray-ask --stop

# Handoffs versionados
murray-ask --list-handoffs
murray-ask --resume short "seguí desde el último contexto"

# KB offline de Python 3.14 (opt-in; scopes python-stdlib y python-sysadmin)
murray-kb-sync --with-python
murray-ask -c python-stdlib "¿cómo pongo timeout en subprocess.run?"

# Diagnóstico determinista read-only (no despierta el LLM)
sudo murray-diag --domain arr --pretty

# El mismo diagnóstico como contexto de una pregunta (esta sí usa el LLM)
murray-ask --diag arr "¿por qué falla Prowlarr?"
```

`-c` acepta scopes combinables (`ubuntu,portainer`, `arr,status`, `all`). Si lo omitís, Murray auto-rutea con `/opt/stacks/media/kb/INDEX.md`. `--fresh` refresca el snapshot diario sin sudo. Los handoffs viven en `/srv/ai-kb/sessions/handoffs/` con `last-used.md` apuntando al último `v000N-...md`.

**Diagnóstico (`murray-diag`, `[Diag]` en el portal):** reporta el estado de host, red, disco, Docker, `*arr`, media y portal en JSON, con los secretos redactados. CLI y portal lo consultan por `murray-diag.socket` (0 MB idle).

**Murray Super Demonioeh (`murray-demonioeh`, opt-in):** le permite a Murray proponer o ejecutar scripts Python **como root**. Viene apagado (`LLM_DEMONIOEH_ENABLED=0` en `/opt/stacks/media/.env`); con `1` se puede armar desde `murray-ask -i` (`/demonioeh arm supervised`) o desde el portal.

- `supervised` pide tu aprobación para cada script; `unchained` ejecuta sin preguntar.
- El armado vence solo: 30 minutos por defecto, 2 horas como máximo. `/demonioeh disarm` lo corta antes.
- Los circuit breakers frenan patrones de lockout SSH/red, formateo de discos y borrado masivo. Son chequeos de patrones, no un sandbox: leé el script antes de aprobarlo.
- Cada ejecución queda en `/var/lib/murray-ai/demonioeh/audit.jsonl`. `/demonioeh rollback <run_id>` restaura solo los archivos que el script declaró como `backup_targets`.
