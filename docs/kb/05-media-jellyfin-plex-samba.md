# Jellyfin, optional Plex, Samba

- Jellyfin `:8096` is the default media server.
- Lenovo override mounts `/dev/dri` plus host `render`/`video` GIDs and `/dev/shm:/transcode` so QuickSync/VA-API stays off the mechanical HDD.
- Plex is optional (`--profile plex`, port 32400) and uses the same QuickSync mounts when the Lenovo override is active.
- Samba `:445` uses `ghcr.io/servercontainers/samba` with `vfs objects = fruit streams_xattr` for macOS Finder. Connect with `smb://<host>.local/media`.
- Portal `scumm-portal` terminates TLS on 80/443 with Caddy `tls internal { on_demand }` in homelab mode.
