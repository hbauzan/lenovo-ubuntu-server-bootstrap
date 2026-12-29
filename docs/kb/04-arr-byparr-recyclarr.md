# Arr stack, Byparr, qBittorrent, Recyclarr

- qBittorrent v5 WebUI `:8080`. Categories and save path `/data`. HDD tuning includes `memory_working_set_limit` (wired to 2048 MiB by `wire-arr-stack.sh`).
- Prowlarr `:9696` is the indexer hub. Byparr (`:8191` internal) solves Cloudflare challenges. Do not healthcheck Byparr with a live browser fetch.
- Sonarr `:8989`, Radarr `:7878`, Lidarr `:8686` use `/data` root folders and `copyUsingHardlinks=true`.
- Bazarr `:6767` pulls EN+ES subtitles.
- Recyclarr v8 runs on demand: `docker compose --profile tools run --rm recyclarr sync`. Config uses `!secret` references, never inline API keys.
- TRaSH Guides require a single filesystem so torrents and library can hardlink.
- 429 / Cloudflare: back off, confirm Byparr is healthy, then retry Prowlarr indexers. See `runbooks/prowlarr-429-byparr.md`.
