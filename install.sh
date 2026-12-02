#!/usr/bin/env bash
# ==============================================================================
# install.sh — Alias retrocompatible hacia murrayplagaimortal.sh
#
# Permite seguir usando el one-liner clásico:
#   curl -fsSL https://raw.githubusercontent.com/hbauzan/lenovo-ubuntu-server-bootstrap/main/install.sh | sudo bash
# delegando toda la orquestación al entrypoint principal murrayplagaimortal.sh.
# ==============================================================================
set -euo pipefail

REPO_OWNER="${REPO_OWNER:-hbauzan}"
REPO_NAME="${REPO_NAME:-lenovo-ubuntu-server-bootstrap}"
REPO_BRANCH="${REPO_BRANCH:-main}"

script_path="${BASH_SOURCE[0]:-}"
if [[ -n "${script_path}" && -f "${script_path}" ]]; then
  local_dir="$(cd "$(dirname "${script_path}")" && pwd)"
  if [[ -f "${local_dir}/murrayplagaimortal.sh" ]]; then
    exec bash "${local_dir}/murrayplagaimortal.sh" "$@"
  fi
fi

tmp_entry="$(mktemp /tmp/murrayplagaimortal.XXXXXX.sh)"
trap 'rm -f "${tmp_entry}"' EXIT

curl -fsSL "https://raw.githubusercontent.com/${REPO_OWNER}/${REPO_NAME}/${REPO_BRANCH}/murrayplagaimortal.sh" -o "${tmp_entry}"
exec bash "${tmp_entry}" "$@"
