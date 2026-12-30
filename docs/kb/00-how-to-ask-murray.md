# How to ask Murray

To make Murray's life easier (and much faster on the 2-core i7-7500U), tell him which context scopes to load with `-c`. Combine any scopes (`-c ubuntu,portainer`, `-c arr,qbittorrent,status`), or pass `-c all` if you aren't sure.

## Combinable scopes

| Scope | Loads |
| :--- | :--- |
| `fandango3` | Curated host KB in `/opt/stacks/media/kb` |
| `status` | Daily sanitized host snapshots in `/srv/ai-kb/status` |
| `ubuntu` | Ubuntu Server, Netplan, systemd, man pages |
| `docker` | Docker Engine, Compose, LinuxServer docs |
| `caddy` | Caddy v2 / scumm-portal TLS |
| `portainer` | Portainer CE |
| `jellyfin` | Jellyfin + LinuxServer Jellyfin |
| `plex` | Optional Plex profile |
| `qbittorrent` | qBittorrent WebUI/API |
| `arr` | Servarr wiki, Bazarr, LinuxServer *arr images |
| `recyclarr` | Recyclarr + TRaSH Guides |
| `byparr` | Byparr Cloudflare solver |
| `samba` | Samba / `vfs_fruit` |
| `cockpit` | Cockpit host UI |
| `all` | Every available scope |

## Dual-Profile

- `normal` (default): `Qwen3-4B-Instruct-2507-Q4_K_M.gguf`, `mem_limit: 6g`, media stack stays up.
- `--solo`: pauses heavy media containers, loads `Qwen3-30B-A3B-Instruct-2507-Q3_K_M.gguf`, `LLM_MEM_LIMIT=15872m`. Media is restored on stop, idle timeout, or reboot.
- `--load-mode` defaults to `none` (`LLM_LOAD_MODE=none`): sequential RAM load, no mmap page-faults on the mechanical HDD.
- Default RAG evidence budget is `1000` tokens (`LLM_EVIDENCE_MAX`). Pass `--deep` (or `/deep` in `-i`) to raise it to `2000` tokens.

murray-llm listens only on `127.0.0.1:11435`. Idle timeout default is 10 minutes (`LLM_IDLE_TIMEOUT_MIN`).

## Persona and quiet modes

- Default persona: Murray (Rioplatense + Monkey Island).
- `--concise`: dry sysadmin answers.
- `--quiet-lore` / `--no-quips` / `MURRAY_SILENT_LORE=1`: silence stderr quips.

## Versioned handoffs

Handoffs live in `/srv/ai-kb/sessions/handoffs/` with `last-used.md` pointing at the latest file. Each file starts with `## SHORT CONTEXT` then `## EXTENDED CONTEXT`.

- `--list-handoffs`: count + short summaries
- `--resume short` / `--resume full`
- `--resume v000N:short` / `--resume v000N:full`
- `--save-handoff`: write a new immutable version
