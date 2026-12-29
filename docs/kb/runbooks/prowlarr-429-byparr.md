# Runbook: Prowlarr 429 / Byparr

1. Confirm `byparr` is running and `/docs` responds. Do not use Byparr `/health` (it launches a browser).
2. In Prowlarr, confirm the Byparr indexer proxy exists and *arr apps are registered.
3. On HTTP 429 / Cloudflare, wait and retry. Do not hammer indexers.
4. If challenges persist, restart `byparr`, then re-run `sudo /opt/stacks/media/wire-arr-stack.sh`.
5. Check Prowlarr logs for the failing indexer name only; never paste API keys.
