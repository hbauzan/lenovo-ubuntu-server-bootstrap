#!/usr/bin/env bash
# ==============================================================================
# scripts/refresh-offline-kb.sh — Operator macOS one-shot KB refresh
# AI agents MUST pass --dry-run unless the human explicitly runs this script.
# ==============================================================================
set -euo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
DRY_RUN=0
REMOTE=0
NO_MERGE=0
BUNDLE="manuals"
PYTHON_BIN="${MURRAY_KB_PYTHON:-python3}"

usage() {
  cat <<'EOF'
Usage: refresh-offline-kb.sh [--dry-run] [--remote] [--local] [--no-merge] [--bundle manuals|python]
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    --remote) REMOTE=1 ;;
    --local) REMOTE=0 ;;
    --no-merge) NO_MERGE=1 ;;
    --bundle)
      BUNDLE="${2:-}"
      [[ -n "${BUNDLE}" ]] || { printf 'missing value for --bundle\n' >&2; exit 1; }
      shift
      ;;
    -h|--help) usage; exit 0 ;;
    *) printf 'unknown option: %s\n' "$1" >&2; exit 1 ;;
  esac
  shift
done

need() { command -v "$1" >/dev/null 2>&1 || { printf 'missing tool: %s\n' "$1" >&2; exit 1; }; }

sha256_write() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$@"
  else
    shasum -a 256 "$@"
  fi
}

need git
need python3
need zstd
need gh

case "${BUNDLE}" in
  manuals|python) ;;
  *) printf 'unknown bundle: %s\n' "${BUNDLE}" >&2; exit 1 ;;
esac

cd "${REPO_ROOT}"
BRANCH="chore/kb-refresh-$(date -u +%Y%m%d-%H%M)"
if [[ "${BUNDLE}" == "python" ]]; then
  TAG="python-v$(date -u +%Y.%m.%d)"
  OUT_DIR="${REPO_ROOT}/kb-builder/.cache/out-python"
  HARVEST_DIR="${REPO_ROOT}/kb-builder/.cache/harvest-python"
  SRC_CACHE="${REPO_ROOT}/kb-builder/.cache/src-python"
  SQLITE_NAME="python-bundle.sqlite"
  ZST_NAME="python-bundle.sqlite.zst"
  MANIFEST_YML="${REPO_ROOT}/kb-builder/python-manifest.yml"
  LOCK_FILE="${REPO_ROOT}/kb-builder/python-lock.json"
  BUNDLE_ID="python-core"
  VERIFY_PROFILE="python"
  RELEASE_NOTES="Offline Python 3.14 Hybrid SQLite bundle"
  SYNC_HINT="murray-kb-sync --with-python"
  WORKFLOW="build-offline-kb.yml"
else
  TAG="kb-v$(date -u +%Y.%m.%d)"
  OUT_DIR="${REPO_ROOT}/kb-builder/.cache/out"
  HARVEST_DIR="${REPO_ROOT}/kb-builder/.cache/harvest"
  SRC_CACHE="${REPO_ROOT}/kb-builder/.cache/src"
  SQLITE_NAME="manuals-bundle.sqlite"
  ZST_NAME="manuals-bundle.sqlite.zst"
  MANIFEST_YML="${REPO_ROOT}/kb-builder/manuals-manifest.yml"
  LOCK_FILE="${REPO_ROOT}/kb-builder/manuals-lock.json"
  BUNDLE_ID="manuals-core"
  VERIFY_PROFILE="manuals"
  RELEASE_NOTES="Offline manuals Hybrid SQLite bundle"
  SYNC_HINT="murray-kb-sync"
  WORKFLOW="build-offline-kb.yml"
fi
ZST="${OUT_DIR}/${ZST_NAME}"
SQLITE="${OUT_DIR}/${SQLITE_NAME}"
MANIFEST="${OUT_DIR}/manifest.json"
SUMS="${OUT_DIR}/SHA256SUMS"
HARVEST_META="${HARVEST_DIR}/harvest-meta.json"
LOCK_REL="${LOCK_FILE#"${REPO_ROOT}/"}"

printf 'refresh-offline-kb plan\n'
printf '  repo: %s\n' "${REPO_ROOT}"
printf '  branch: %s\n' "${BRANCH}"
printf '  bundle: %s\n' "${BUNDLE}"
printf '  release: %s\n' "${TAG}"
printf '  manifest: %s\n' "${MANIFEST_YML}"
printf '  lock: %s\n' "${LOCK_REL}"
printf '  mode: %s\n' "$([[ "${REMOTE}" -eq 1 ]] && printf remote || printf local)"
printf '  dry_run: %s\n' "${DRY_RUN}"

if [[ "${DRY_RUN}" -eq 1 ]]; then
  printf 'DRY-RUN: would verify clean tree, gh auth, build/verify bundle, publish Release,\n'
  printf 'DRY-RUN: write %s from manifest.json + SHA256SUMS,\n' "${LOCK_REL}"
  printf 'DRY-RUN: harvest %s, build %s (%s), verify --profile %s,\n' "${MANIFEST_YML}" "${SQLITE_NAME}" "${BUNDLE_ID}" "${VERIFY_PROFILE}"
  printf 'DRY-RUN: commit only the lockfile if changed, push, open/merge PR, print %s.\n' "${SYNC_HINT}"
  printf 'DRY-RUN: no git mutations, no Release upload, no push.\n'
  exit 0
fi

if [[ -n "$(git status --porcelain)" ]]; then
  printf 'working tree is not clean\n' >&2
  exit 1
fi
gh auth status >/dev/null
git fetch origin main
git checkout main
git pull --ff-only origin main
git checkout -b "${BRANCH}"

mkdir -p "${OUT_DIR}"

if [[ "${REMOTE}" -eq 1 && "${BUNDLE}" == "python" ]]; then
  printf 'remote python bundle refresh is not wired in this block; run --bundle python without --remote\n' >&2
  exit 1
fi

if [[ "${REMOTE}" -eq 1 ]]; then
  gh workflow run "${WORKFLOW}" -f release_tag="${TAG}"
  gh run watch --exit-status
  gh release download "${TAG}" \
    --dir "${OUT_DIR}" \
    --pattern "${ZST_NAME}" \
    --pattern manifest.json \
    --pattern SHA256SUMS \
    --clobber
else
  "${PYTHON_BIN}" kb-builder/harvest_manuals.py \
    --manifest "${MANIFEST_YML}" \
    --out "${HARVEST_DIR}" \
    --cache "${SRC_CACHE}"
  "${PYTHON_BIN}" kb-builder/build_index.py \
    --harvest "${HARVEST_DIR}" \
    --db "${SQLITE}" \
    --bundle-id "${BUNDLE_ID}"
  "${PYTHON_BIN}" kb-builder/verify_bundle.py \
    --db "${SQLITE}" \
    --harvest "${HARVEST_DIR}" \
    --profile "${VERIFY_PROFILE}"
  zstd -T0 -19 -f "${SQLITE}" -o "${ZST}"
  (
    cd "${OUT_DIR}"
    sha256_write "${ZST_NAME}" manifest.json > SHA256SUMS
  )
fi

if [[ ! -f "${ZST}" || ! -f "${MANIFEST}" || ! -f "${SUMS}" ]]; then
  printf 'missing release artifacts in %s\n' "${OUT_DIR}" >&2
  exit 1
fi

# Release assets stay out of Git. Same-day reruns replace assets in place.
if gh release view "${TAG}" >/dev/null 2>&1; then
  gh release upload "${TAG}" "${ZST}" "${MANIFEST}" "${SUMS}" --clobber
else
  gh release create "${TAG}" "${ZST}" "${MANIFEST}" "${SUMS}" \
    --title "${TAG}" \
    --notes "${RELEASE_NOTES}"
fi

"${PYTHON_BIN}" kb-builder/write_lock.py \
  --manifest "${MANIFEST}" \
  --harvest-meta "${HARVEST_META}" \
  --zst "${ZST}" \
  --sha256sums "${SUMS}" \
  --release-tag "${TAG}" \
  --out "${LOCK_FILE}"

git add "${LOCK_REL}"
if [[ -z "$(git diff --cached --name-only)" ]]; then
  printf '%s unchanged; skipping commit/PR.\n' "${LOCK_REL}"
  git checkout main
  git branch -D "${BRANCH}" >/dev/null 2>&1 || true
  printf 'On fandango3 run: %s\n' "${SYNC_HINT}"
  exit 0
fi

if [[ "${BUNDLE}" == "python" ]]; then
  git commit -m "$(cat <<'EOF'
chore(kb): refresh offline python lock

Murray anota el SHA del bundle Python 3.14 sin meter un solo .sqlite al Git.
El kraken de stdlib queda en GitHub Releases; el repo solo guarda el lock.

- Update kb-builder/python-lock.json with release tag, SHAs, sizes
- Keep binary bundles out of git history
EOF
)"
else
  git commit -m "$(cat <<'EOF'
chore(kb): refresh offline manuals lock

Murray anota el SHA del bundle nuevo sin meter un solo .sqlite al Git.
El kraken de manuales queda en GitHub Releases; el repo solo guarda el lock.

- Update kb-builder/manuals-lock.json with release tag, SHAs, sizes
- Keep binary bundles out of git history
EOF
)"
fi

git push -u origin HEAD
gh pr create --fill --base main
if [[ "${NO_MERGE}" -eq 0 ]]; then
  gh pr merge --merge --delete-branch
  git checkout main
  git pull --ff-only origin main
fi

printf 'On fandango3 run: %s\n' "${SYNC_HINT}"
