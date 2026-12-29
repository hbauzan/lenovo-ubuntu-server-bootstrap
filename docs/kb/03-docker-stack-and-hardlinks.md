# Docker stack and hardlinks

- Portable file: `stacks/media/docker-compose.yml` (no `/dev/dri`).
- Lenovo override: `stacks/media/docker-compose.lenovo.yml` adds QuickSync devices and `/dev/shm:/transcode`.
- Lenovo `.env`: `COMPOSE_FILE=docker-compose.yml:docker-compose.lenovo.yml`.
- Media mount: `${MEDIA_ROOT:-/srv/media}:/data` so *arr imports can hardlink instead of copying.
- Config: `${CONFIG_ROOT:-/opt/stacks/media/config}`.
- Always-on services: `scumm-portal`, `portainer`, `jellyfin`, `qbittorrent`, `byparr`, `prowlarr`, `sonarr`, `radarr`, `lidarr`, `bazarr`, `samba`.
- Optional profiles: `plex`, `tools` (Recyclarr), `ai` (`murray-llm`, `restart: "no"`, 0 MB idle).
- `docker compose up -d` must **not** start `murray-llm`.
- Ports (homelab): portal 80/443, Portainer 9443, Jellyfin 8096, qBittorrent 8080, Prowlarr 9696, Sonarr 8989, Radarr 7878, Lidarr 8686, Bazarr 6767, Samba 445, Cockpit 9090.
- murray-llm: `127.0.0.1:11435`, models mounted read-only, no `docker.sock`.
