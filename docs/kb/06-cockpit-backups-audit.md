# Cockpit, backups, audit

- Cockpit listens on `:9090` via `cockpit.socket` (0 MB idle). Installed without NetworkManager and without cockpit-pcp.
- Daily config backup: `media-config-backup.timer` at 04:15 plus jitter. Script `/usr/local/sbin/murray-backup-configs.sh`. Secrets stay in `/etc/media-backup.env` (never commit).
- Read-only inventory: `murray-info` / `murray-info --no-secrets`.
- Read-only health: `sudo /opt/stacks/media/audit.sh`.
- Bootstrap re-entry: `murrayplagaimortal.sh` modules `00`–`07`. Module `07-local-ai.sh` installs murray-llm lifecycle, KB files, and `murray-kb-sync`.
