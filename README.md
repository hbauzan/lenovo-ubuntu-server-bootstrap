# Lenovo Ideapad 320-15IKB — Ubuntu Server LTS Headless Bootstrap

Automatización modular e **idempotente** (`set -euo pipefail`) para convertir una instalación limpia de **Ubuntu Server LTS (minimized)** en un servidor casero *headless* liviano para Docker y streaming multimedia, optimizado para **24 GB de RAM** y un **HDD mecánico de 1 TB** (priorizando cero escrituras innecesarias en disco).

---

## Ejecución rápida (One-liner)

En una terminal SSH del servidor recién instalado (como usuario con `sudo`):

```bash
curl -fsSL https://raw.githubusercontent.com/hbauzan/lenovo-ubuntu-server-bootstrap/main/install.sh | sudo bash
```

> Al finalizar, reiniciá la sesión SSH (o ejecutá `newgrp docker`) para operar `docker` sin `sudo`.

---

## Qué hace cada componente

| Archivo | Responsabilidad | Idempotencia / Detalles |
| :--- | :--- | :--- |
| `install.sh` | Orquestador principal | Verifica `root` + Ubuntu, actualiza `apt`, instala base mínima (`curl`, `ca-certificates`, `gnupg`, `git`, `htop`, `iotop`, `ncdu`, `smartmontools`, `ufw`) con `--no-install-recommends`, clona el repo en `/tmp` si corrió por pipe y ejecuta los 4 módulos en orden. |
| `modules/01-remove-snaps.sh` | Eliminación total y bloqueo de Snap | Remueve snaps instalados, detiene/deshabilita unidades `snapd`, desmonta `/snap/*`, purga `snapd`, borra residuos (`/snap`, `/var/snap`, `/var/lib/snapd`, `/var/cache/snapd`, `/root/snap`, `/home/*/snap`) y fija `/etc/apt/preferences.d/nosnap.pref` con `Pin-Priority: -10`. |
| `modules/02-disable-bloat.sh` | Limpieza de servicios en segundo plano | Crea `/etc/cloud/cloud-init.disabled` y detiene/deshabilita `multipathd.socket`, `multipathd.service` y `apport.service` para ahorrar I/O y acelerar el arranque. |
| `modules/03-tune-memory-io.sh` | Tuning de RAM, `/dev/shm` y S.M.A.R.T. | Escribe `/etc/sysctl.d/99-homeserver.conf`, configura `/dev/shm` en `/etc/fstab` (por defecto `10G` en equipos con ≥20 GiB RAM) y habilita `smartd`/`smartmontools` para vigilar la salud del HDD. |
| `modules/04-setup-docker.sh` | Docker Engine oficial y layout | Instala `docker-ce`, `docker-ce-cli`, `containerd.io`, `docker-buildx-plugin` y `docker-compose-plugin` desde el repo oficial de Docker, activa rotación de logs (`10m` x `3`), agrega `$SUDO_USER` al grupo `docker`, crea `/opt/stacks` y `/srv/media/{downloads,movies,tv,config}` y despliega `stacks/media-base`. |
| `stacks/media-base/docker-compose.yml` | Stack base Portainer + Jellyfin / Plex | Configurado con `PUID`/`PGID`/`TZ`, `/dev/shm:/transcode` para transcodificación en RAM y `/dev/dri:/dev/dri` para aceleración Intel QuickSync. |

---

## Parámetros ajustables

### 1. Variables en tiempo de ejecución del bootstrap

| Variable | Default | Descripción |
| :--- | :--- | :--- |
| `SHM_SIZE` | `10G` (si RAM ≥ 20 GiB) | Tamaño máximo del `tmpfs` en `/dev/shm` (ej: `8G`, `12G`). |
| `REPO_BRANCH` | `main` | Rama del repositorio al ejecutar vía `curl \| sudo bash`. |
| `TARGET_USER` | `$SUDO_USER` | Usuario agregado al grupo `docker` y dueño de `/opt/stacks` y `/srv/media`. |

Ejemplo ajustando `/dev/shm` a 12 GB durante la ejecución:

```bash
curl -fsSL https://raw.githubusercontent.com/hbauzan/lenovo-ubuntu-server-bootstrap/main/install.sh | sudo SHM_SIZE=12G bash
```

### 2. Parámetros en `/etc/sysctl.d/99-homeserver.conf`

* `vm.swappiness = 10` — Evita enviar páginas a swap en el HDD mecánico mientras haya RAM disponible.
* `vm.vfs_cache_pressure = 50` — Retiene cachés de inodos y directorios en RAM para acelerar escaneos de biblioteca sin leer constantemente el disco.
* `vm.dirty_background_ratio = 5` / `vm.dirty_ratio = 10` — Evita acumulaciones gigantes de escritura sucia que bloquean el HDD mecánico al volcar varios GB de golpe.
* `fs.inotify.max_user_watches = 524288` — Soporta monitoreo en tiempo real de bibliotecas grandes en Plex/Jellyfin.

### 3. Variables del stack Docker (`/opt/stacks/media-base/.env`)

El módulo `04-setup-docker.sh` genera `/opt/stacks/media-base/.env` automáticamente en la primera corrida con tu `PUID` y `PGID` reales (preservándolo en corridas posteriores). Editá `TZ` o `PLEX_CLAIM` antes de levantar el stack:

```bash
nano /opt/stacks/media-base/.env
cd /opt/stacks/media-base
docker compose up -d
```

* **Jellyfin (default):** `docker compose up -d` levanta `portainer` (`https://<IP>:9443`) y `jellyfin` (`http://<IP>:8096`).
* **Plex (opcional):** `docker compose --profile plex up -d portainer plex` (`http://<IP>:32400/web`).
* **Transcodificación en RAM:** Dentro del panel de Jellyfin (*Dashboard → Playback → Transcoding*) o Plex (*Settings → Transcoder*), verificá que la ruta temporal sea `/transcode`.

---

## Recomendaciones post-instalación (Lenovo Ideapad 320-15IKB)

### Verificar Intel QuickSync (`/dev/dri`)

```bash
ls -la /dev/dri
# Deberías ver renderD128 y card0 (o card1)
```

### Evitar suspensión al cerrar la tapa de la laptop

Este script no modifica `systemd-logind` por defecto. Si vas a dejar la Lenovo funcionando con la tapa cerrada en un estante:

```bash
sudo mkdir -p /etc/systemd/logind.conf.d
printf '[Login]\nHandleLidSwitch=ignore\nHandleLidSwitchExternalPower=ignore\nHandleLidSwitchDocked=ignore\n' | sudo tee /etc/systemd/logind.conf.d/99-headless-lid.conf
sudo systemctl restart systemd-logind
```

### Habilitar firewall básico (`ufw`)

El paquete `ufw` ya queda instalado. Antes de activarlo, asegurate de permitir SSH y los puertos de tus servicios:

```bash
sudo ufw allow OpenSSH
sudo ufw allow 9443/tcp comment 'Portainer HTTPS'
sudo ufw allow 8096/tcp comment 'Jellyfin Web UI'
# sudo ufw allow 32400/tcp comment 'Plex Media Server'
sudo ufw enable
sudo ufw status verbose
```

### Revisar salud del HDD mecánico (S.M.A.R.T.)

```bash
sudo smartctl -H /dev/sda
sudo smartctl -A /dev/sda
```
