# Runbook: HDD I/O and OOM triage

1. Check `iostat`, `free -h`, and `docker stats --no-stream`. Mechanical HDD saturates easily.
2. qBittorrent working set is capped (`memory_working_set_limit=2048`). Do not raise it without measuring RAM.
3. Jellyfin transcode belongs in `/dev/shm`, not on `/srv/media`.
4. If RAM is tight, use `murray-llm-ctl ensure-up --profile solo` so heavy media containers pause. Stop with `murray-llm-ctl stop` to restore them.
5. Never dump multi-GB KV caches to disk. LLM idle watchdog returns the host to 0 MB AI RSS.
6. If swap grows during inference, stop murray-llm and inspect `MemAvailable` before retrying.
