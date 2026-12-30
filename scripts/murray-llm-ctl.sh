#!/usr/bin/env bash
# ==============================================================================
# scripts/murray-llm-ctl.sh — Dual-Profile lifecycle for murray-llm (llama-server)
# Subcommands: download-models, ensure-up, touch, status, stop, restore-media,
#              watchdog-tick
# Loopback only. Never mounts docker.sock into the LLM. Never prints secrets.
# --progress-json keeps stdout as NDJSON; logs stay on stderr.
# ==============================================================================
set -euo pipefail
IFS=$'\n\t'

SOURCE_PATH="${BASH_SOURCE[0]}"
if command -v readlink >/dev/null 2>&1; then
  SOURCE_PATH="$(readlink -f "${SOURCE_PATH}" 2>/dev/null || printf '%s' "${SOURCE_PATH}")"
fi
SCRIPT_DIR="$(cd "$(dirname "${SOURCE_PATH}")" && pwd)"

readonly RUN_DIR="${MURRAY_RUN_DIR:-/run/murray-llm}"
readonly LOCK_FILE="${RUN_DIR}/ctl.lock"
readonly ACTIVITY_FILE="${RUN_DIR}/last-activity"
readonly PROFILE_FILE="${RUN_DIR}/active-profile"
readonly STATE_DIR="${MURRAY_STATE_DIR:-/var/lib/murray-ai}"
readonly PAUSED_LIST="${STATE_DIR}/paused-containers.list"
readonly CONTAINER_NAME="murray-llm"
readonly MIN_FREE_DISK_GIB=30
readonly NORMAL_MEM_MIN_MIB=6656
readonly SOLO_MEM_MIN_MIB=15104
readonly HEALTH_TIMEOUT_SEC=360
readonly DEFAULT_NORMAL_TOTAL_SEC=30
readonly DEFAULT_NORMAL_LOAD_SEC=22
readonly DEFAULT_SOLO_TOTAL_SEC=170
readonly DEFAULT_SOLO_PAUSE_SEC=18
readonly DEFAULT_SOLO_LOAD_SEC=150

PROGRESS_JSON=0
PROGRESS_PROFILE=""
PROGRESS_START_EPOCH=""
PROGRESS_TOTAL_STEPS=0
PROGRESS_STEP_INDEX=0
EST_TOTAL_SEC=0
TIMING_FILE=""
LLM_EVIDENCE_MAX=""

log() {
  printf '[murray-llm-ctl] %s\n' "$*" >&2
}

progress_elapsed_sec() {
  local now
  now="$(date +%s)"
  if [[ -n "${PROGRESS_START_EPOCH}" && "${PROGRESS_START_EPOCH}" =~ ^[0-9]+$ ]]; then
    printf '%s\n' "$(( now - PROGRESS_START_EPOCH ))"
  else
    printf '0\n'
  fi
}

emit_progress_error() {
  local msg="$1"
  local elapsed
  elapsed="$(progress_elapsed_sec)"
  if command -v jq >/dev/null 2>&1; then
    jq -cn \
      --arg profile "${PROGRESS_PROFILE}" \
      --arg error "${msg}" \
      --argjson elapsed_sec "${elapsed}" \
      '{event:"error",ok:false,profile:$profile,error:$error,elapsed_sec:$elapsed_sec}'
  fi
}

die() {
  if [[ "${PROGRESS_JSON}" -eq 1 ]]; then
    emit_progress_error "$*"
  fi
  printf '[murray-llm-ctl] ERROR: %s\n' "$*" >&2
  exit 1
}

read_env_var() {
  local env_file="$1"
  local key="$2"
  local default_val="${3:-}"
  if [[ ! -r "${env_file}" ]]; then
    printf '%s\n' "${default_val}"
    return 0
  fi
  local val
  val="$(awk -F= -v k="${key}" '
    $0 ~ /^[[:space:]]*#/ || $0 ~ /^[[:space:]]*$/ { next }
    {
      lhs = $1
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", lhs)
      if (lhs == k) {
        rhs = substr($0, index($0, "=") + 1)
        gsub(/^[[:space:]]+|[[:space:]]+$/, "", rhs)
        gsub(/^["'\'']|["'\'']$/, "", rhs)
        val = rhs
      }
    }
    END { print val }
  ' "${env_file}")"
  if [[ -n "${val}" ]]; then
    printf '%s\n' "${val}"
  else
    printf '%s\n' "${default_val}"
  fi
}

detect_stack_dir() {
  if [[ -n "${STACK_DIR:-}" && -f "${STACK_DIR}/docker-compose.yml" ]]; then
    printf '%s\n' "${STACK_DIR}"
    return 0
  fi
  if [[ -f /opt/stacks/media/docker-compose.yml ]]; then
    printf '%s\n' "/opt/stacks/media"
    return 0
  fi
  if [[ -f "${SCRIPT_DIR}/../stacks/media/docker-compose.yml" ]]; then
    (cd "${SCRIPT_DIR}/../stacks/media" && pwd)
    return 0
  fi
  die "No se encontro docker-compose.yml (STACK_DIR o /opt/stacks/media)."
}

detect_models_sha_file() {
  local candidate
  for candidate in \
    "${MODELS_SHA256_FILE:-}" \
    "${STACK_DIR}/models.sha256" \
    "${SCRIPT_DIR}/models.sha256" \
    "/opt/stacks/media/models.sha256"; do
    if [[ -n "${candidate}" && -f "${candidate}" ]]; then
      printf '%s\n' "${candidate}"
      return 0
    fi
  done
  die "No se encontro models.sha256."
}

sha256_file() {
  local path="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "${path}" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "${path}" | awk '{print $1}'
  else
    die "Falta sha256sum/shasum para verificar GGUF."
  fi
}

file_size_bytes() {
  local path="$1"
  if stat -c '%s' "${path}" >/dev/null 2>&1; then
    stat -c '%s' "${path}"
  else
    stat -f '%z' "${path}"
  fi
}

ensure_runtime_dirs() {
  mkdir -p "${RUN_DIR}" "${STATE_DIR}"
}

acquire_lock() {
  ensure_runtime_dirs
  exec 9>"${LOCK_FILE}"
  if ! flock -w 180 9; then
    die "No se pudo adquirir ${LOCK_FILE} (otra invocacion sigue activa)."
  fi
}

load_config() {
  STACK_DIR="$(detect_stack_dir)"
  ENV_FILE="${STACK_DIR}/.env"
  AI_ROOT="${AI_ROOT:-$(read_env_var "${ENV_FILE}" "AI_ROOT" "/srv/ai-kb")}"
  AI_BIND_ADDR="${AI_BIND_ADDR:-$(read_env_var "${ENV_FILE}" "AI_BIND_ADDR" "127.0.0.1")}"
  AI_PORT="${AI_PORT:-$(read_env_var "${ENV_FILE}" "AI_PORT" "11435")}"
  LLM_MODEL_NORMAL="${LLM_MODEL_NORMAL:-$(read_env_var "${ENV_FILE}" "LLM_MODEL_NORMAL" "Qwen3-4B-Instruct-2507-Q4_K_M.gguf")}"
  LLM_MODEL_SOLO="${LLM_MODEL_SOLO:-$(read_env_var "${ENV_FILE}" "LLM_MODEL_SOLO" "Qwen3-30B-A3B-Instruct-2507-Q3_K_M.gguf")}"
  LLM_MEM_NORMAL="${LLM_MEM_NORMAL:-$(read_env_var "${ENV_FILE}" "LLM_MEM_NORMAL" "6g")}"
  LLM_MEM_SOLO="${LLM_MEM_SOLO:-$(read_env_var "${ENV_FILE}" "LLM_MEM_SOLO" "15872m")}"
  LLM_IDLE_TIMEOUT_MIN="${LLM_IDLE_TIMEOUT_MIN:-$(read_env_var "${ENV_FILE}" "LLM_IDLE_TIMEOUT_MIN" "10")}"
  LLM_SOLO_KEEP_PORTAL="${LLM_SOLO_KEEP_PORTAL:-$(read_env_var "${ENV_FILE}" "LLM_SOLO_KEEP_PORTAL" "1")}"
  LLM_LOAD_MODE="${LLM_LOAD_MODE:-$(read_env_var "${ENV_FILE}" "LLM_LOAD_MODE" "none")}"
  LLM_BATCH_SIZE="${LLM_BATCH_SIZE:-$(read_env_var "${ENV_FILE}" "LLM_BATCH_SIZE" "512")}"
  LLM_UBATCH_SIZE="${LLM_UBATCH_SIZE:-$(read_env_var "${ENV_FILE}" "LLM_UBATCH_SIZE" "256")}"
  LLM_EVIDENCE_MAX="${LLM_EVIDENCE_MAX:-$(read_env_var "${ENV_FILE}" "LLM_EVIDENCE_MAX" "1000")}"
  MODELS_DIR="${AI_ROOT}/models"
  MODELS_SHA_FILE="$(detect_models_sha_file)"
  HEALTH_URL="http://${AI_BIND_ADDR}:${AI_PORT}/health"
  TIMING_FILE="${STATE_DIR}/last-startup-timing.json"
}

json_int_or_default() {
  local raw="$1"
  local fallback="$2"
  if [[ "${raw}" =~ ^[0-9]+$ ]]; then
    printf '%s\n' "${raw}"
  else
    printf '%s\n' "${fallback}"
  fi
}

timing_file_valid() {
  [[ -n "${TIMING_FILE}" && -r "${TIMING_FILE}" ]] || return 1
  command -v jq >/dev/null 2>&1 || return 1
  jq -e 'type == "object"' "${TIMING_FILE}" >/dev/null 2>&1
}

read_timing_estimates_json() {
  local n_total="${DEFAULT_NORMAL_TOTAL_SEC}"
  local n_load="${DEFAULT_NORMAL_LOAD_SEC}"
  local s_total="${DEFAULT_SOLO_TOTAL_SEC}"
  local s_pause="${DEFAULT_SOLO_PAUSE_SEC}"
  local s_load="${DEFAULT_SOLO_LOAD_SEC}"

  if timing_file_valid; then
    n_total="$(json_int_or_default "$(jq -r '.normal.total_sec // empty' "${TIMING_FILE}")" "${DEFAULT_NORMAL_TOTAL_SEC}")"
    n_load="$(json_int_or_default "$(jq -r '.normal.load_sec // empty' "${TIMING_FILE}")" "${DEFAULT_NORMAL_LOAD_SEC}")"
    s_total="$(json_int_or_default "$(jq -r '.solo.total_sec // empty' "${TIMING_FILE}")" "${DEFAULT_SOLO_TOTAL_SEC}")"
    s_pause="$(json_int_or_default "$(jq -r '.solo.pause_sec // empty' "${TIMING_FILE}")" "${DEFAULT_SOLO_PAUSE_SEC}")"
    s_load="$(json_int_or_default "$(jq -r '.solo.load_sec // empty' "${TIMING_FILE}")" "${DEFAULT_SOLO_LOAD_SEC}")"
  fi

  jq -cn \
    --argjson n_total "${n_total}" \
    --argjson n_load "${n_load}" \
    --argjson s_total "${s_total}" \
    --argjson s_pause "${s_pause}" \
    --argjson s_load "${s_load}" \
    '{normal:{total_sec:$n_total,load_sec:$n_load},solo:{total_sec:$s_total,pause_sec:$s_pause,load_sec:$s_load}}'
}

load_profile_estimate() {
  local profile="$1"
  local estimates
  estimates="$(read_timing_estimates_json)"
  if [[ "${profile}" == "solo" ]]; then
    EST_TOTAL_SEC="$(printf '%s\n' "${estimates}" | jq -r '.solo.total_sec')"
  else
    EST_TOTAL_SEC="$(printf '%s\n' "${estimates}" | jq -r '.normal.total_sec')"
  fi
  EST_TOTAL_SEC="$(json_int_or_default "${EST_TOTAL_SEC}" "${DEFAULT_NORMAL_TOTAL_SEC}")"
}

record_startup_timing() {
  local profile="$1"
  local total_sec="$2"
  local pause_sec="$3"
  local load_sec="$4"
  local prev='{}'
  local tmp
  local merged

  mkdir -p "${STATE_DIR}"
  if timing_file_valid; then
    prev="$(cat "${TIMING_FILE}")"
  fi

  if ! command -v jq >/dev/null 2>&1; then
    log "WARN: jq ausente; no se actualiza ${TIMING_FILE}."
    return 0
  fi

  if [[ "${profile}" == "solo" ]]; then
    merged="$(jq -cn \
      --argjson prev "${prev}" \
      --argjson total_sec "${total_sec}" \
      --argjson pause_sec "${pause_sec}" \
      --argjson load_sec "${load_sec}" \
      --argjson n_total "${DEFAULT_NORMAL_TOTAL_SEC}" \
      --argjson n_load "${DEFAULT_NORMAL_LOAD_SEC}" \
      '{
        normal: ($prev.normal // {total_sec:$n_total, load_sec:$n_load}),
        solo: {total_sec:$total_sec, pause_sec:$pause_sec, load_sec:$load_sec}
      }')"
  else
    merged="$(jq -cn \
      --argjson prev "${prev}" \
      --argjson total_sec "${total_sec}" \
      --argjson load_sec "${load_sec}" \
      --argjson s_total "${DEFAULT_SOLO_TOTAL_SEC}" \
      --argjson s_pause "${DEFAULT_SOLO_PAUSE_SEC}" \
      --argjson s_load "${DEFAULT_SOLO_LOAD_SEC}" \
      '{
        normal: {total_sec:$total_sec, load_sec:$load_sec},
        solo: ($prev.solo // {total_sec:$s_total, pause_sec:$s_pause, load_sec:$s_load})
      }')"
  fi

  tmp="$(mktemp "${STATE_DIR}/last-startup-timing.XXXXXX")"
  printf '%s\n' "${merged}" > "${tmp}"
  chmod 0644 "${tmp}"
  mv -f "${tmp}" "${TIMING_FILE}"
}

progress_remaining_sec() {
  local elapsed="$1"
  local remaining=$(( EST_TOTAL_SEC - elapsed ))
  if [[ "${remaining}" -lt 0 ]]; then
    remaining=0
  fi
  printf '%s\n' "${remaining}"
}

progress_overtime_json() {
  local elapsed="$1"
  if [[ "${elapsed}" -ge "${EST_TOTAL_SEC}" ]]; then
    printf 'true\n'
  else
    printf 'false\n'
  fi
}

emit_progress_step() {
  local step_id="$1"
  local label="$2"
  local elapsed remaining overtime remaining_steps
  elapsed="$(progress_elapsed_sec)"
  remaining="$(progress_remaining_sec "${elapsed}")"
  overtime="$(progress_overtime_json "${elapsed}")"
  remaining_steps=$(( PROGRESS_TOTAL_STEPS - PROGRESS_STEP_INDEX ))
  jq -cn \
    --arg profile "${PROGRESS_PROFILE}" \
    --argjson step_index "${PROGRESS_STEP_INDEX}" \
    --argjson total_steps "${PROGRESS_TOTAL_STEPS}" \
    --argjson remaining_steps "${remaining_steps}" \
    --arg step_id "${step_id}" \
    --arg label "${label}" \
    --argjson elapsed_sec "${elapsed}" \
    --argjson est_total_sec "${EST_TOTAL_SEC}" \
    --argjson est_remaining_sec "${remaining}" \
    --argjson overtime "${overtime}" \
    '{event:"step",profile:$profile,step_index:$step_index,total_steps:$total_steps,remaining_steps:$remaining_steps,step_id:$step_id,label:$label,elapsed_sec:$elapsed_sec,est_total_sec:$est_total_sec,est_remaining_sec:$est_remaining_sec,overtime:$overtime}'
}

emit_progress_tick() {
  local code="$1"
  local elapsed remaining overtime
  elapsed="$(progress_elapsed_sec)"
  remaining="$(progress_remaining_sec "${elapsed}")"
  overtime="$(progress_overtime_json "${elapsed}")"
  jq -cn \
    --arg profile "${PROGRESS_PROFILE}" \
    --argjson step_index "${PROGRESS_TOTAL_STEPS}" \
    --argjson total_steps "${PROGRESS_TOTAL_STEPS}" \
    --argjson remaining_steps 1 \
    --arg step_id "wait_health" \
    --arg label "Esperando /health 200 (HTTP ${code})" \
    --arg health_http "${code}" \
    --argjson elapsed_sec "${elapsed}" \
    --argjson est_total_sec "${EST_TOTAL_SEC}" \
    --argjson est_remaining_sec "${remaining}" \
    --argjson overtime "${overtime}" \
    '{event:"tick",profile:$profile,step_index:$step_index,total_steps:$total_steps,remaining_steps:$remaining_steps,step_id:$step_id,label:$label,health_http:$health_http,elapsed_sec:$elapsed_sec,est_total_sec:$est_total_sec,est_remaining_sec:$est_remaining_sec,overtime:$overtime}'
}

emit_progress_done() {
  local model="$1"
  local already_running="$2"
  local elapsed
  elapsed="$(progress_elapsed_sec)"
  jq -cn \
    --arg profile "${PROGRESS_PROFILE}" \
    --arg model "${model}" \
    --argjson already_running "${already_running}" \
    --argjson elapsed_sec "${elapsed}" \
    '{event:"done",ok:true,profile:$profile,model:$model,already_running:$already_running,elapsed_sec:$elapsed_sec,remaining_steps:0,est_remaining_sec:0}'
}

progress_begin_step() {
  local step_id="$1"
  local label="$2"
  PROGRESS_STEP_INDEX=$(( PROGRESS_STEP_INDEX + 1 ))
  if [[ "${PROGRESS_JSON}" -eq 1 ]]; then
    emit_progress_step "${step_id}" "${label}"
  fi
}

compose() {
  (
    cd "${STACK_DIR}"
    docker compose "$@"
  )
}

container_status() {
  docker inspect -f '{{.State.Status}}' "${CONTAINER_NAME}" 2>/dev/null || printf 'missing'
}

container_running() {
  [[ "$(container_status)" == "running" ]]
}

health_code() {
  curl -sS -o /dev/null -w '%{http_code}' --max-time 3 "${HEALTH_URL}" 2>/dev/null || printf '000'
}

health_ok() {
  [[ "$(health_code)" == "200" ]]
}

mem_available_mib() {
  if [[ -r /proc/meminfo ]]; then
    awk '/MemAvailable:/ {printf "%d\n", $2/1024}' /proc/meminfo
  else
    printf '0\n'
  fi
}

free_disk_gib() {
  local target="$1"
  mkdir -p "${target}"
  df -Pk "${target}" | awk 'NR==2 {printf "%d\n", $4/1024/1024}'
}

touch_activity() {
  ensure_runtime_dirs
  date +%s > "${ACTIVITY_FILE}"
}

current_profile() {
  if [[ -r "${PROFILE_FILE}" ]]; then
    tr -d '[:space:]' < "${PROFILE_FILE}"
  elif container_running; then
    printf 'unknown\n'
  else
    printf 'stopped\n'
  fi
}

model_path_for_profile() {
  local profile="$1"
  case "${profile}" in
    normal) printf '%s/%s\n' "${MODELS_DIR}" "${LLM_MODEL_NORMAL}" ;;
    solo)   printf '%s/%s\n' "${MODELS_DIR}" "${LLM_MODEL_SOLO}" ;;
    *) die "Perfil desconocido: ${profile}" ;;
  esac
}

require_model() {
  local profile="$1"
  local path
  path="$(model_path_for_profile "${profile}")"
  if [[ ! -f "${path}" ]]; then
    die "Falta el modelo ${path}. Ejecuta: murray-llm-ctl download-models"
  fi
}

parse_sha_rows() {
  local want_role="${1:-}"
  awk -v role="${want_role}" '
    $0 ~ /^[[:space:]]*#/ || $0 ~ /^[[:space:]]*$/ { next }
    NF >= 5 {
      if (role == "" || $3 == role) print $1, $2, $3, $4, $5
    }
  ' "${MODELS_SHA_FILE}"
}

verify_model_file() {
  local path="$1"
  local expect_sha="$2"
  local expect_bytes="$3"
  local got_sha got_bytes
  [[ -f "${path}" ]] || return 1
  got_bytes="$(file_size_bytes "${path}")"
  [[ "${got_bytes}" == "${expect_bytes}" ]] || return 1
  got_sha="$(sha256_file "${path}")"
  [[ "${got_sha}" == "${expect_sha}" ]]
}

download_one() {
  local sha="$1" bytes="$2" role="$3" filename="$4" url="$5"
  local dest="${MODELS_DIR}/${filename}"
  local part="${dest}.part"

  mkdir -p "${MODELS_DIR}"
  if verify_model_file "${dest}" "${sha}" "${bytes}"; then
    log "Modelo ${role} ya verificado: ${filename}"
    return 0
  fi

  local free_gib
  free_gib="$(free_disk_gib "${MODELS_DIR}")"
  if [[ "${free_gib}" -lt "${MIN_FREE_DISK_GIB}" ]]; then
    die "Espacio libre insuficiente en ${MODELS_DIR}: ${free_gib} GiB (se requieren >= ${MIN_FREE_DISK_GIB} GiB)."
  fi

  log "Descargando ${role}: ${filename} (${bytes} bytes)"
  curl -fL --retry 3 -C - --output "${part}" "${url}"
  if ! verify_model_file "${part}" "${sha}" "${bytes}"; then
    rm -f "${part}"
    die "SHA256/tamano invalido para ${filename}. Archivo parcial eliminado."
  fi
  mv -f "${part}" "${dest}"
  log "Modelo ${role} verificado y movido a ${dest}"
}

cmd_download_models() {
  local mode="both"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --normal-only) mode="normal" ;;
      --solo-only) mode="solo" ;;
      *) die "Opcion desconocida para download-models: $1" ;;
    esac
    shift
  done

  local sha bytes role filename url
  local found=0
  while IFS=$' \t' read -r sha bytes role filename url; do
    [[ -n "${sha}" ]] || continue
    if [[ "${mode}" != "both" && "${role}" != "${mode}" ]]; then
      continue
    fi
    found=1
    download_one "${sha}" "${bytes}" "${role}" "${filename}" "${url}"
  done < <(parse_sha_rows)

  [[ "${found}" -eq 1 ]] || die "models.sha256 no contiene filas para mode=${mode}."

  log "Pre-pull pinned murray-llm image para operacion offline posterior"
  compose --profile ai pull murray-llm
}

paused_list_nonempty() {
  [[ -s "${PAUSED_LIST}" ]]
}

write_paused_list() {
  local tmp
  mkdir -p "${STATE_DIR}"
  tmp="$(mktemp "${STATE_DIR}/paused-containers.XXXXXX")"
  if [[ $# -gt 0 ]]; then
    printf '%s\n' "$@" > "${tmp}"
  else
    : > "${tmp}"
  fi
  mv -f "${tmp}" "${PAUSED_LIST}"
}

heavy_media_candidates() {
  local -a names=(
    jellyfin plex qbittorrent byparr prowlarr sonarr radarr lidarr bazarr samba portainer
  )
  if [[ "${LLM_SOLO_KEEP_PORTAL}" != "1" ]]; then
    names+=(scumm-portal)
  fi
  printf '%s\n' "${names[@]}"
}

list_running_heavy_media() {
  local name state
  while IFS= read -r name; do
    [[ -n "${name}" ]] || continue
    state="$(docker inspect -f '{{.State.Status}}' "${name}" 2>/dev/null || printf 'missing')"
    if [[ "${state}" == "running" ]]; then
      printf '%s\n' "${name}"
    fi
  done < <(heavy_media_candidates)
}

cmd_restore_media() {
  if [[ ! -f "${PAUSED_LIST}" ]]; then
    return 0
  fi
  local name state
  local failed=0
  while IFS= read -r name || [[ -n "${name}" ]]; do
    [[ -n "${name}" ]] || continue
    state="$(docker inspect -f '{{.State.Status}}' "${name}" 2>/dev/null || printf 'missing')"
    if [[ "${state}" == "missing" ]]; then
      log "restore-media: contenedor ${name} no existe; se omite."
      continue
    fi
    if [[ "${state}" == "running" ]]; then
      log "restore-media: ${name} ya esta running."
      continue
    fi
    log "restore-media: arrancando ${name}"
    if ! docker start "${name}" >/dev/null; then
      log "restore-media: fallo al arrancar ${name}"
      failed=1
    fi
  done < "${PAUSED_LIST}"

  if [[ "${failed}" -ne 0 ]]; then
    die "restore-media termino con errores; se conserva ${PAUSED_LIST}."
  fi
  rm -f "${PAUSED_LIST}"
  log "restore-media: stack de medios restaurado."
}

stop_llm_container() {
  if container_running || [[ "$(container_status)" == "exited" ]]; then
    compose --profile ai stop murray-llm >/dev/null || true
  fi
  rm -f "${PROFILE_FILE}"
}

cmd_stop() {
  stop_llm_container
  if paused_list_nonempty; then
    cmd_restore_media
  fi
  log "murray-llm detenido."
}

pause_heavy_media() {
  local -a running=()
  local name
  while IFS= read -r name; do
    [[ -n "${name}" ]] && running+=("${name}")
  done < <(list_running_heavy_media)

  if [[ "${#running[@]}" -eq 0 ]]; then
    write_paused_list
    log "solo: no habia contenedores pesados en ejecucion."
    return 0
  fi

  write_paused_list "${running[@]}"
  local joined=""
  printf -v joined '%s ' "${running[@]}"
  joined="${joined% }"
  log "solo: pausando ${joined}"
  docker stop -t 20 "${running[@]}" >/dev/null
  sleep 2
}

wait_for_health() {
  local waited=0
  local code
  while [[ "${waited}" -lt "${HEALTH_TIMEOUT_SEC}" ]]; do
    code="$(health_code)"
    if [[ "${PROGRESS_JSON}" -eq 1 ]]; then
      emit_progress_tick "${code}"
    fi
    if [[ "${code}" == "200" ]]; then
      log "health 200 tras ${waited}s"
      return 0
    fi
    log "esperando /health (HTTP ${code}, ${waited}/${HEALTH_TIMEOUT_SEC}s)"
    sleep 3
    waited=$(( waited + 3 ))
  done
  return 1
}

rendered_llm_image() {
  local image=""
  if command -v jq >/dev/null 2>&1; then
    image="$(compose --profile ai config --format json 2>/dev/null | jq -r '.services["murray-llm"].image // empty')"
  fi
  if [[ -z "${image}" ]]; then
    image="$(awk '
      $0 ~ /^[[:space:]]*murray-llm:[[:space:]]*$/ { in_svc=1; next }
      in_svc && $0 ~ /^[[:space:]]*[A-Za-z0-9_-]+:[[:space:]]*$/ { exit }
      in_svc && $1 == "image:" { print $2; exit }
    ' "${STACK_DIR}/docker-compose.yml")"
  fi
  printf '%s\n' "${image}"
}

ensure_llm_image_local() {
  local image
  image="$(rendered_llm_image)"
  if [[ -n "${image}" ]] && docker image inspect "${image}" >/dev/null 2>&1; then
    log "Imagen ${image} ya cacheada; ensure-up no hace pull."
    return 0
  fi
  log "Imagen murray-llm ausente localmente; pulling pinned image."
  if [[ "${PROGRESS_JSON}" -eq 1 ]]; then
    compose --profile ai pull murray-llm >&2
  else
    compose --profile ai pull murray-llm
  fi
}

start_llm_profile() {
  local profile="$1"
  local model mem
  case "${profile}" in
    normal)
      model="${LLM_MODEL_NORMAL}"
      mem="${LLM_MEM_NORMAL}"
      ;;
    solo)
      model="${LLM_MODEL_SOLO}"
      mem="${LLM_MEM_SOLO}"
      ;;
    *) die "Perfil desconocido: ${profile}" ;;
  esac

  ensure_llm_image_local

  log "Arrancando murray-llm profile=${profile} model=${model} mem=${mem}"
  (
    cd "${STACK_DIR}"
    export LLM_ACTIVE_MODEL="${model}"
    export LLM_MEM_LIMIT="${mem}"
    export LLM_LOAD_MODE="${LLM_LOAD_MODE}"
    export LLM_BATCH_SIZE="${LLM_BATCH_SIZE}"
    export LLM_UBATCH_SIZE="${LLM_UBATCH_SIZE}"
    if [[ "${PROGRESS_JSON}" -eq 1 ]]; then
      docker compose --profile ai up -d --force-recreate murray-llm >&2
    else
      docker compose --profile ai up -d --force-recreate murray-llm
    fi
  )
}

cmd_ensure_up() {
  local profile="normal"
  local force=0
  local progress=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --profile)
        [[ $# -ge 2 ]] || die "Falta valor para --profile"
        profile="$2"
        shift
        ;;
      --force) force=1 ;;
      --progress-json) progress=1 ;;
      *) die "Opcion desconocida para ensure-up: $1" ;;
    esac
    shift
  done
  [[ "${profile}" == "normal" || "${profile}" == "solo" ]] || die "Perfil invalido: ${profile}"

  PROGRESS_PROFILE="${profile}"
  if [[ "${progress}" -eq 1 ]]; then
    PROGRESS_JSON=1
    command -v jq >/dev/null 2>&1 || die "jq es obligatorio para --progress-json."
  fi
  if [[ -z "${PROGRESS_START_EPOCH}" ]]; then
    PROGRESS_START_EPOCH="$(date +%s)"
  fi

  require_model "${profile}"

  local active model_name
  active="$(current_profile)"
  if [[ "${profile}" == "solo" ]]; then
    model_name="${LLM_MODEL_SOLO}"
    PROGRESS_TOTAL_STEPS=4
  else
    model_name="${LLM_MODEL_NORMAL}"
    PROGRESS_TOTAL_STEPS=3
  fi

  if container_running && health_ok && [[ "${active}" == "${profile}" ]]; then
    touch_activity
    log "murray-llm ya healthy en profile=${profile}"
    if [[ "${PROGRESS_JSON}" -eq 1 ]]; then
      emit_progress_done "${model_name}" true
    fi
    return 0
  fi

  if [[ "${PROGRESS_JSON}" -eq 1 ]]; then
    load_profile_estimate "${profile}"
  fi

  if container_running; then
    log "Cambiando/reiniciando perfil activo=${active} -> ${profile}"
    stop_llm_container
    if [[ "${active}" == "solo" || "${profile}" == "normal" ]]; then
      cmd_restore_media
    fi
  fi

  if [[ "${profile}" == "normal" ]] && paused_list_nonempty; then
    log "normal: paused-containers.list presente con murray-llm detenido; restaurando media antes de MemAvailable."
    cmd_restore_media
  fi

  local avail
  local cold_started pause_started load_started
  local pause_sec=0 load_sec=0 total_sec=0
  cold_started="$(date +%s)"

  if [[ "${PROGRESS_JSON}" -eq 1 ]]; then
    progress_begin_step "check_mem" "Comprobando MemAvailable"
  fi

  avail="$(mem_available_mib)"
  if [[ "${profile}" == "normal" ]]; then
    if [[ "${avail}" -lt "${NORMAL_MEM_MIN_MIB}" && "${force}" -ne 1 ]]; then
      die "MemAvailable=${avail} MiB < ${NORMAL_MEM_MIN_MIB} MiB para profile normal. Reintenta con --force si sabes lo que haces."
    elif [[ "${avail}" -lt "${NORMAL_MEM_MIN_MIB}" ]]; then
      log "WARN: MemAvailable=${avail} MiB < ${NORMAL_MEM_MIN_MIB} MiB; --force activo."
    fi
  else
    if [[ "${PROGRESS_JSON}" -eq 1 ]]; then
      progress_begin_step "pause_media" "Pausando contenedores de medios"
    fi
    pause_started="$(date +%s)"
    pause_heavy_media
    pause_sec=$(( $(date +%s) - pause_started ))
    avail="$(mem_available_mib)"
    if [[ "${avail}" -lt "${SOLO_MEM_MIN_MIB}" && "${force}" -ne 1 ]]; then
      cmd_restore_media
      die "MemAvailable=${avail} MiB < ${SOLO_MEM_MIN_MIB} MiB para profile solo. Media restaurada."
    elif [[ "${avail}" -lt "${SOLO_MEM_MIN_MIB}" ]]; then
      log "WARN: MemAvailable=${avail} MiB < ${SOLO_MEM_MIN_MIB} MiB; --force activo."
    fi
  fi

  if [[ "${PROGRESS_JSON}" -eq 1 ]]; then
    progress_begin_step "start_container" "Arrancando murray-llm"
  fi
  load_started="$(date +%s)"
  if ! start_llm_profile "${profile}"; then
    if [[ "${profile}" == "solo" ]]; then
      cmd_restore_media
    fi
    die "Fallo al crear/arrancar murray-llm."
  fi

  if [[ "${PROGRESS_JSON}" -eq 1 ]]; then
    progress_begin_step "wait_health" "Esperando /health 200"
  fi
  if ! wait_for_health; then
    stop_llm_container
    if [[ "${profile}" == "solo" ]]; then
      cmd_restore_media
    fi
    die "murray-llm no alcanzo /health 200 en ${HEALTH_TIMEOUT_SEC}s."
  fi
  load_sec=$(( $(date +%s) - load_started ))
  total_sec=$(( $(date +%s) - cold_started ))

  printf '%s\n' "${profile}" > "${PROFILE_FILE}"
  touch_activity
  record_startup_timing "${profile}" "${total_sec}" "${pause_sec}" "${load_sec}"
  log "murray-llm listo en profile=${profile} -> ${HEALTH_URL}"
  if [[ "${PROGRESS_JSON}" -eq 1 ]]; then
    emit_progress_done "${model_name}" false
  fi
}

slots_busy() {
  local slots_url="http://${AI_BIND_ADDR}:${AI_PORT}/slots"
  if ! command -v jq >/dev/null 2>&1; then
    return 1
  fi
  local busy
  busy="$(curl -fsS --max-time 3 "${slots_url}" 2>/dev/null | jq '[.[]? | select(.is_processing == true)] | length' 2>/dev/null || printf '0')"
  [[ "${busy}" =~ ^[0-9]+$ && "${busy}" -gt 0 ]]
}

cmd_status() {
  local json=0
  local fast=0
  local arg
  for arg in "$@"; do
    case "${arg}" in
      --json) json=1 ;;
      --fast) fast=1 ;;
    esac
  done

  local state health profile model rss idle_age timeout_left paused now last
  local mem_avail evidence_max keep_portal timing_json
  state="$(container_status)"
  health="$(health_code)"
  profile="$(current_profile)"
  model=""
  if container_running; then
    model="$(docker inspect -f '{{range .Config.Cmd}}{{.}} {{end}}' "${CONTAINER_NAME}" 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="--model") {print $(i+1); exit}}')"
  fi
  if [[ "${fast}" -eq 1 ]]; then
    rss="skipped"
  else
    rss="$(docker stats --no-stream --format '{{.MemUsage}}' "${CONTAINER_NAME}" 2>/dev/null || printf 'n/a')"
  fi
  now="$(date +%s)"
  last=0
  if [[ -r "${ACTIVITY_FILE}" ]]; then
    last="$(tr -d '[:space:]' < "${ACTIVITY_FILE}")"
  fi
  if [[ "${last}" =~ ^[0-9]+$ && "${last}" -gt 0 ]]; then
    idle_age=$(( now - last ))
  else
    idle_age=-1
  fi
  timeout_left=$(( LLM_IDLE_TIMEOUT_MIN * 60 - idle_age ))
  if [[ "${idle_age}" -lt 0 ]]; then
    timeout_left=-1
  fi
  paused=""
  if [[ -f "${PAUSED_LIST}" ]]; then
    paused="$(paste -sd ',' "${PAUSED_LIST}" 2>/dev/null || true)"
  fi

  if [[ "${json}" -eq 1 ]]; then
    mem_avail="$(json_int_or_default "$(mem_available_mib)" "0")"
    evidence_max="$(json_int_or_default "${LLM_EVIDENCE_MAX}" "1000")"
    keep_portal=false
    if [[ "${LLM_SOLO_KEEP_PORTAL}" == "1" ]]; then
      keep_portal=true
    fi
    timing_json="$(read_timing_estimates_json)"
    jq -n \
      --arg state "${state}" \
      --arg health "${health}" \
      --arg profile "${profile}" \
      --arg model "${model}" \
      --arg rss "${rss}" \
      --argjson idle_age "${idle_age}" \
      --argjson timeout_left "${timeout_left}" \
      --arg paused "${paused}" \
      --arg health_url "${HEALTH_URL}" \
      --argjson mem_available_mib "${mem_avail}" \
      --argjson normal_mem_min_mib "${NORMAL_MEM_MIN_MIB}" \
      --argjson solo_mem_min_mib "${SOLO_MEM_MIN_MIB}" \
      --arg llm_model_normal "${LLM_MODEL_NORMAL}" \
      --arg llm_model_solo "${LLM_MODEL_SOLO}" \
      --arg llm_mem_normal "${LLM_MEM_NORMAL}" \
      --arg llm_mem_solo "${LLM_MEM_SOLO}" \
      --argjson llm_solo_keep_portal "${keep_portal}" \
      --argjson llm_evidence_max "${evidence_max}" \
      --argjson timing_estimates "${timing_json}" \
      '{state:$state, health_http:$health, profile:$profile, model:$model, rss:$rss, idle_age_sec:$idle_age, idle_timeout_remaining_sec:$timeout_left, paused_containers:$paused, health_url:$health_url, mem_available_mib:$mem_available_mib, normal_mem_min_mib:$normal_mem_min_mib, solo_mem_min_mib:$solo_mem_min_mib, llm_model_normal:$llm_model_normal, llm_model_solo:$llm_model_solo, llm_mem_normal:$llm_mem_normal, llm_mem_solo:$llm_mem_solo, llm_solo_keep_portal:$llm_solo_keep_portal, llm_evidence_max:$llm_evidence_max, timing_estimates:$timing_estimates}'
  else
    printf 'state=%s\n' "${state}"
    printf 'health_http=%s\n' "${health}"
    printf 'profile=%s\n' "${profile}"
    printf 'model=%s\n' "${model:-n/a}"
    printf 'rss=%s\n' "${rss}"
    printf 'idle_age_sec=%s\n' "${idle_age}"
    printf 'idle_timeout_remaining_sec=%s\n' "${timeout_left}"
    printf 'paused_containers=%s\n' "${paused:-none}"
    printf 'health_url=%s\n' "${HEALTH_URL}"
  fi
}

cmd_watchdog_tick() {
  if ! container_running; then
    if paused_list_nonempty; then
      log "watchdog: murray-llm detenido y hay paused-containers.list; restaurando media."
      cmd_restore_media
    fi
    return 0
  fi

  local now last age timeout
  now="$(date +%s)"
  last=0
  if [[ -r "${ACTIVITY_FILE}" ]]; then
    last="$(tr -d '[:space:]' < "${ACTIVITY_FILE}")"
  fi
  if [[ ! "${last}" =~ ^[0-9]+$ ]]; then
    last=0
  fi
  age=$(( now - last ))
  timeout=$(( LLM_IDLE_TIMEOUT_MIN * 60 ))
  if [[ "${last}" -eq 0 || "${age}" -ge "${timeout}" ]]; then
    if slots_busy; then
      log "watchdog: idle timeout alcanzado pero hay generacion en vuelo; se conserva el servicio."
      touch_activity
      return 0
    fi
    log "watchdog: idle ${age}s >= ${timeout}s; deteniendo murray-llm."
    cmd_stop
  fi
}

usage() {
  cat <<'EOF'
Uso: murray-llm-ctl <subcommand> [opciones]

  download-models [--normal-only|--solo-only]
  ensure-up [--profile normal|solo] [--force] [--progress-json]
  touch
  status [--json] [--fast]
  stop
  restore-media
  watchdog-tick
EOF
}

main() {
  local cmd="${1:-}"
  local arg
  [[ -n "${cmd}" ]] || { usage; exit 1; }
  shift || true

  if [[ "${cmd}" == "ensure-up" ]]; then
    PROGRESS_PROFILE="normal"
    local prev=""
    for arg in "$@"; do
      if [[ "${arg}" == "--progress-json" ]]; then
        PROGRESS_JSON=1
        PROGRESS_START_EPOCH="$(date +%s)"
      fi
      if [[ "${prev}" == "--profile" ]]; then
        PROGRESS_PROFILE="${arg}"
      fi
      prev="${arg}"
    done
  fi

  load_config

  case "${cmd}" in
    download-models)
      acquire_lock
      cmd_download_models "$@"
      ;;
    ensure-up)
      acquire_lock
      cmd_ensure_up "$@"
      ;;
    touch)
      acquire_lock
      touch_activity
      ;;
    status)
      cmd_status "$@"
      ;;
    stop)
      acquire_lock
      cmd_stop
      ;;
    restore-media)
      acquire_lock
      cmd_restore_media
      ;;
    watchdog-tick)
      acquire_lock
      cmd_watchdog_tick
      ;;
    -h|--help|help)
      usage
      ;;
    *)
      usage
      die "Subcomando desconocido: ${cmd}"
      ;;
  esac
}

main "$@"
