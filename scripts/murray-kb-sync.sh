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
HARD_CAP_BYTES="${HARD_CAP_BYTES:-$((20 * 1024 * 1024 * 1024))}"
LOCAL_ONLY=0
WITH_PYTHON=0
PYTHON_ONLY=0
SKIP_EMBED_MODELS="${SKIP_EMBED_MODELS:-0}"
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

usage() {
  printf 'Usage: murray-kb-sync [--local-only] [--with-python] [--python-only]\n'
}

sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

sha256_check() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum -c SHA256SUMS
  else
    shasum -a 256 -c SHA256SUMS
  fi
}

file_bytes() {
  wc -c < "$1" | tr -d ' '
}

sqlite_bytes_except() {
  local skip_name="$1"
  local total=0
  local path
  shopt -s nullglob
  for path in "${DB_DIR}"/*.sqlite; do
    if [[ "$(basename "${path}")" == "${skip_name}" ]]; then
      continue
    fi
    total=$((total + $(file_bytes "${path}")))
  done
  shopt -u nullglob
  printf '%s\n' "${total}"
}

assert_combined_cap() {
  local incoming="$1"
  local skip_name="$2"
  local others
  others="$(sqlite_bytes_except "${skip_name}")"
  if [[ $((incoming + others)) -ge "${HARD_CAP_BYTES}" ]]; then
    die "combined sqlite size $((incoming + others)) exceeds 20 GB cap"
  fi
}

assert_free_space() {
  local uncompressed="$1"
  local avail_kb
  avail_kb="$(df -Pk "${DB_DIR}" | awk 'NR==2 {print $4}')"
  if [[ $(( avail_kb * 1024 )) -lt $(( uncompressed * 2 )) ]]; then
    die "need >= 2x uncompressed size free on ${DB_DIR}"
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
  got_bytes="$(file_bytes "${part}")"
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

copy_release_dir() {
  local src_dir="$1"
  local zst_name="$2"
  [[ -d "${src_dir}" ]] || die "release dir missing: ${src_dir}"
  [[ -f "${src_dir}/${zst_name}" ]] || die "missing ${zst_name} in ${src_dir}"
  [[ -f "${src_dir}/manifest.json" ]] || die "missing manifest.json in ${src_dir}"
  [[ -f "${src_dir}/SHA256SUMS" ]] || die "missing SHA256SUMS in ${src_dir}"
  cp -f "${src_dir}/${zst_name}" "${STAGING}/${zst_name}"
  cp -f "${src_dir}/manifest.json" "${STAGING}/manifest.json"
  cp -f "${src_dir}/SHA256SUMS" "${STAGING}/SHA256SUMS"
}

fetch_release_assets() {
  local tag="$1"
  local zst_name="$2"
  local base="${RELEASE_BASE_URL:-https://github.com/${REPO_OWNER}/${REPO_NAME}/releases/download/${tag}}"
  curl -fL --retry 3 -o "${STAGING}/${zst_name}" "${base}/${zst_name}"
  curl -fL --retry 3 -o "${STAGING}/manifest.json" "${base}/manifest.json"
  curl -fL --retry 3 -o "${STAGING}/SHA256SUMS" "${base}/SHA256SUMS"
}

latest_release_tag() {
  local prefix="$1"
  local api="${API_URL:-https://api.github.com/repos/${REPO_OWNER}/${REPO_NAME}/releases}"
  command -v jq >/dev/null 2>&1 || die "jq is required"
  curl -fsSL "${api}" | jq -r --arg prefix "${prefix}" '[.[] | select(.tag_name | startswith($prefix))][0].tag_name // empty'
}

install_bundle() {
  local zst_name="$1"
  local sqlite_name="$2"
  local manifest_name="$3"
  local combined_cap="$4"
  local uncompressed
  uncompressed="$(zstd -q -dc "${STAGING}/${zst_name}" | wc -c | tr -d ' ')"
  if [[ "${uncompressed}" -ge "${HARD_CAP_BYTES}" ]]; then
    die "uncompressed bundle ${uncompressed} exceeds 20 GB cap"
  fi
  if [[ "${combined_cap}" -eq 1 ]]; then
    assert_combined_cap "${uncompressed}" "${sqlite_name}"
  fi
  assert_free_space "${uncompressed}"
  zstd -q -d -f "${STAGING}/${zst_name}" -o "${STAGING}/${sqlite_name}"
  mv -f "${STAGING}/${sqlite_name}" "${DB_DIR}/${sqlite_name}"
  mv -f "${STAGING}/manifest.json" "${DB_DIR}/${manifest_name}"
  log "installed ${sqlite_name} (${uncompressed} bytes uncompressed)"
}

sync_release() {
  command -v zstd >/dev/null 2>&1 || die "zstd is required"
  mkdir -p "${STAGING}" "${DB_DIR}"
  if [[ -n "${MANUALS_RELEASE_DIR:-}" ]]; then
    log "using local manuals release dir"
    copy_release_dir "${MANUALS_RELEASE_DIR}" "manuals-bundle.sqlite.zst"
  else
    local tag
    tag="$(latest_release_tag "kb-v")"
    [[ -n "${tag}" ]] || die "no kb-v* GitHub Release found"
    log "using release ${tag}"
    fetch_release_assets "${tag}" "manuals-bundle.sqlite.zst"
  fi

  (
    cd "${STAGING}"
    sha256_check
  )

  install_bundle "manuals-bundle.sqlite.zst" "manuals-bundle.sqlite" "manuals-manifest.json" 0
  rm -rf "${STAGING}"
}

sync_python_release() {
  command -v zstd >/dev/null 2>&1 || die "zstd is required"
  mkdir -p "${STAGING}" "${DB_DIR}"
  if [[ -n "${PYTHON_RELEASE_DIR:-}" ]]; then
    log "using local python release dir"
    copy_release_dir "${PYTHON_RELEASE_DIR}" "python-bundle.sqlite.zst"
  else
    local tag
    tag="$(latest_release_tag "python-v")"
    [[ -n "${tag}" ]] || die "no python-v* GitHub Release found"
    log "using release ${tag}"
    fetch_release_assets "${tag}" "python-bundle.sqlite.zst"
  fi

  (
    cd "${STAGING}"
    sha256_check
  )

  install_bundle "python-bundle.sqlite.zst" "python-bundle.sqlite" "python-manifest.json" 1
  rm -rf "${STAGING}"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --local-only) LOCAL_ONLY=1 ;;
    --with-python) WITH_PYTHON=1 ;;
    --python-only) PYTHON_ONLY=1 ;;
    -h|--help)
      usage
      exit 0
      ;;
    *) die "unknown option: $1" ;;
  esac
  shift
done

if [[ "${PYTHON_ONLY}" -eq 1 && "${WITH_PYTHON}" -eq 1 ]]; then
  die "use either --python-only or --with-python"
fi
if [[ "${PYTHON_ONLY}" -eq 1 && "${LOCAL_ONLY}" -eq 1 ]]; then
  die "--python-only cannot be combined with --local-only"
fi

mkdir -p "${DB_DIR}" "${MODELS_DIR}" "${AI_ROOT}/status"

SYNC_MANUALS=1
SYNC_PYTHON=0
if [[ "${LOCAL_ONLY}" -eq 1 ]]; then
  SYNC_MANUALS=0
fi
if [[ "${WITH_PYTHON}" -eq 1 ]]; then
  SYNC_PYTHON=1
fi
if [[ "${PYTHON_ONLY}" -eq 1 ]]; then
  SYNC_MANUALS=0
  SYNC_PYTHON=1
fi

if [[ "${SYNC_MANUALS}" -eq 1 ]]; then
  sync_release
fi
if [[ "${SYNC_PYTHON}" -eq 1 ]]; then
  sync_python_release
fi

if [[ "${LOCAL_ONLY}" -eq 0 && "${SKIP_EMBED_MODELS}" != "1" ]]; then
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
