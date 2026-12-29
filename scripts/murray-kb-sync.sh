#!/usr/bin/env bash
# ==============================================================================
# scripts/murray-kb-sync.sh — Fetch GitHub Release KB bundle and rebuild local-state
# ==============================================================================
set -euo pipefail
IFS=$'\n\t'

REPO_OWNER="${REPO_OWNER:-hbauzan}"
REPO_NAME="${REPO_NAME:-lenovo-ubuntu-server-bootstrap}"
AI_ROOT="${AI_ROOT:-/srv/ai-kb}"
STACK_DIR="${STACK_DIR:-/opt/stacks/media}"
KB_DIR="${KB_DIR:-${STACK_DIR}/kb}"
DB_DIR="${AI_ROOT}/db"
MODELS_DIR="${AI_ROOT}/models"
STAGING="${DB_DIR}/.staging"
HARD_CAP_BYTES=$((20 * 1024 * 1024 * 1024))
LOCAL_ONLY=0
PYTHON_BIN="${MURRAY_KB_PYTHON:-/opt/murray-kb-venv/bin/python}"
BUILD_INDEX="${STACK_DIR}/kb-builder/build_index.py"
if [[ ! -f "${BUILD_INDEX}" ]]; then
  SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  if [[ -f "${SCRIPT_DIR}/../kb-builder/build_index.py" ]]; then
    BUILD_INDEX="${SCRIPT_DIR}/../kb-builder/build_index.py"
  fi
fi

log() { printf '[murray-kb-sync] %s\n' "$*" >&2; }
die() { printf '[murray-kb-sync] ERROR: %s\n' "$*" >&2; exit 1; }

sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

download_verified_model() {
  local url="$1" dest="$2" sha="$3" bytes="$4"
  mkdir -p "${MODELS_DIR}"
  if [[ -f "${dest}" ]] && [[ "$(sha256_file "${dest}")" == "${sha}" ]]; then
    log "embed artifact already verified: $(basename "${dest}")"
    return 0
  fi
  local part="${dest}.part"
  curl -fL --retry 3 -C - -o "${part}" "${url}"
  local got_bytes got_sha
  got_bytes="$(wc -c < "${part}" | tr -d ' ')"
  got_sha="$(sha256_file "${part}")"
  if [[ "${got_bytes}" != "${bytes}" || "${got_sha}" != "${sha}" ]]; then
    rm -f "${part}"
    die "embed artifact checksum mismatch: ${dest}"
  fi
  mv -f "${part}" "${dest}"
}

rebuild_local_state() {
  [[ -x "${PYTHON_BIN}" ]] || PYTHON_BIN="$(command -v python3)"
  [[ -f "${BUILD_INDEX}" ]] || die "missing build_index.py"
  mkdir -p "${DB_DIR}"
  "${PYTHON_BIN}" "${BUILD_INDEX}" \
    --local-state \
    --kb-dir "${KB_DIR}" \
    --status-dir "${AI_ROOT}/status" \
    --db "${DB_DIR}/local-state.sqlite"
}

sync_release() {
  command -v zstd >/dev/null 2>&1 || die "zstd is required"
  mkdir -p "${STAGING}" "${DB_DIR}"
  local api="https://api.github.com/repos/${REPO_OWNER}/${REPO_NAME}/releases"
  local tag
  tag="$(curl -fsSL "${api}" | jq -r '[.[] | select(.tag_name | startswith("kb-v"))][0].tag_name // empty')"
  [[ -n "${tag}" ]] || die "no kb-v* GitHub Release found"
  log "using release ${tag}"

  local base="https://github.com/${REPO_OWNER}/${REPO_NAME}/releases/download/${tag}"
  curl -fL --retry 3 -o "${STAGING}/manuals-bundle.sqlite.zst" "${base}/manuals-bundle.sqlite.zst"
  curl -fL --retry 3 -o "${STAGING}/manifest.json" "${base}/manifest.json"
  curl -fL --retry 3 -o "${STAGING}/SHA256SUMS" "${base}/SHA256SUMS"

  (
    cd "${STAGING}"
    sha256sum -c SHA256SUMS
  )

  local uncompressed
  uncompressed="$(zstd -dc "${STAGING}/manuals-bundle.sqlite.zst" | wc -c | tr -d ' ')"
  if [[ "${uncompressed}" -ge "${HARD_CAP_BYTES}" ]]; then
    die "uncompressed bundle ${uncompressed} exceeds 20 GB cap"
  fi
  local avail_kb
  avail_kb="$(df -Pk "${DB_DIR}" | awk 'NR==2 {print $4}')"
  if [[ $(( avail_kb * 1024 )) -lt $(( uncompressed * 2 )) ]]; then
    die "need >= 2x uncompressed size free on ${DB_DIR}"
  fi

  zstd -d -f "${STAGING}/manuals-bundle.sqlite.zst" -o "${STAGING}/manuals-bundle.sqlite"
  mv -f "${STAGING}/manuals-bundle.sqlite" "${DB_DIR}/manuals-bundle.sqlite"
  mv -f "${STAGING}/manifest.json" "${DB_DIR}/manuals-manifest.json"
  rm -rf "${STAGING}"
  log "installed manuals-bundle.sqlite (${uncompressed} bytes uncompressed)"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --local-only) LOCAL_ONLY=1 ;;
    -h|--help)
      printf 'Usage: murray-kb-sync [--local-only]\n'
      exit 0
      ;;
    *) die "unknown option: $1" ;;
  esac
  shift
done

mkdir -p "${DB_DIR}" "${MODELS_DIR}" "${AI_ROOT}/status"

if [[ "${LOCAL_ONLY}" -eq 0 ]]; then
  sync_release
  download_verified_model \
    "https://huggingface.co/intfloat/multilingual-e5-small/resolve/main/onnx/model_O4.onnx" \
    "${MODELS_DIR}/multilingual-e5-small-model_O4.onnx" \
    "4654c156f3e4171abc9c716cdb771bf9116455d15ac1aab364aeeede0e3205b0" \
    "235052531"
  download_verified_model \
    "https://huggingface.co/intfloat/multilingual-e5-small/resolve/main/onnx/tokenizer.json" \
    "${MODELS_DIR}/multilingual-e5-small-tokenizer.json" \
    "0b44a9d7b51c3c62626640cda0e2c2f70fdacdc25bbbd68038369d14ebdf4c39" \
    "17082730"
fi

rebuild_local_state
log "local-state.sqlite rebuilt"
