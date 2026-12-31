# fandango3 KB — Progressive Disclosure Index

Load only the files needed for the question. Combinable `-c` scopes are listed below.

All files under `docs/kb/` are indexed in `local-state.sqlite` under scope `fandango3`. The **Related Manual Scope(s)** column maps each curated doc to official manual scopes for Phase 4 auto-routing.

| File | Related Manual Scope(s) | Summary / When to Load | Key Triggers |
| :--- | :--- | :--- | :--- |
| `00-how-to-ask-murray.md` | `fandango3` | How to query Murray, Dual-Profile, handoffs, `--concise` | ask, `-c`, `--solo`, handoff |
| `01-hardware-and-os.md` | `ubuntu` | Ideapad 320-15IKB, i7-7500U, ignored 940MX, LVM, sysctl, Wi-Fi, lid, SMART | RAM, swap, SMART, lid |
| `02-network-mdns-ufw.md` | `ubuntu` | Static IP `192.168.1.200`, Netplan, Avahi, mDNS, UFW vs DOCKER-USER | wifi, mDNS, ufw, ssh |
| `03-docker-stack-and-hardlinks.md` | `docker` | Portable Compose vs Lenovo override, `/srv/media:/data`, ports, limits | compose, hardlink, profile |
| `04-arr-byparr-recyclarr.md` | `arr` | Prowlarr, Sonarr, Radarr, Lidarr, Bazarr, qBittorrent, Byparr, Recyclarr | 429, indexer, hardlink |
| `05-media-jellyfin-plex-samba.md` | `jellyfin` | Jellyfin QuickSync, optional Plex, Samba `vfs_fruit` | transcode, `/dev/dri`, SMB |
| `06-cockpit-backups-audit.md` | `cockpit` | Cockpit `:9090`, backups, `murray-info`, `audit.sh` | backup, audit, cockpit |
| `07-python-and-diagnostics.md` | `python-stdlib`, `python-sysadmin` | Python 3.14 stdlib-first, `/opt/murray-kb-venv`, atomic writes, `shell=False` | python, subprocess, sqlite3, venv |
| `runbooks/prowlarr-429-byparr.md` | `arr` | Cloudflare/429 backoff | 429, Byparr |
| `runbooks/jellyfin-password-reset.md` | `jellyfin` | ForgotPassword PIN reset | jellyfin password |
| `runbooks/wifi-and-mdns-recovery.md` | `ubuntu` | `wlp3s0` / `ideapad_laptop` / Avahi | wifi down, `.local` |
| `runbooks/hdd-io-and-oom-triage.md` | `ubuntu` | HDD saturation, qBittorrent working set, solo-mode | OOM, iowait, solo |

## Canonical combinable context scopes

`fandango3`, `status`, `ubuntu`, `docker`, `caddy`, `portainer`, `jellyfin`, `plex`, `qbittorrent`, `arr`, `recyclarr`, `byparr`, `samba`, `cockpit`, `python-stdlib`, `python-sysadmin`, `all`
