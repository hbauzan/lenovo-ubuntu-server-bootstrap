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
PYTHON_BIN="${MURRAY_KB_PYTHON:-python3}"

usage() {
  cat <<'EOF'
Usage: refresh-offline-kb.sh [--dry-run] [--remote] [--local] [--no-merge]
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    --remote) REMOTE=1 ;;
    --local) REMOTE=0 ;;
    --no-merge) NO_MERGE=1 ;;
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

cd "${REPO_ROOT}"
BRANCH="chore/kb-refresh-$(date -u +%Y%m%d-%H%M)"
TAG="kb-v$(date -u +%Y.%m.%d)"
OUT_DIR="${REPO_ROOT}/kb-builder/.cache/out"
ZST="${OUT_DIR}/manuals-bundle.sqlite.zst"
MANIFEST="${OUT_DIR}/manifest.json"
SUMS="${OUT_DIR}/SHA256SUMS"
HARVEST_META="${REPO_ROOT}/kb-builder/.cache/harvest/harvest-meta.json"

printf 'refresh-offline-kb plan\n'
printf '  repo: %s\n' "${REPO_ROOT}"
printf '  branch: %s\n' "${BRANCH}"
printf '  release: %s\n' "${TAG}"
printf '  mode: %s\n' "$([[ "${REMOTE}" -eq 1 ]] && printf remote || printf local)"
printf '  dry_run: %s\n' "${DRY_RUN}"

if [[ "${DRY_RUN}" -eq 1 ]]; then
  printf 'DRY-RUN: would verify clean tree, gh auth, build/verify bundle, publish Release,\n'
  printf 'DRY-RUN: write kb-builder/manuals-lock.json from manifest.json + SHA256SUMS,\n'
  printf 'DRY-RUN: commit only the lockfile if changed, push, open/merge PR, print murray-kb-sync.\n'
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

if [[ "${REMOTE}" -eq 1 ]]; then
  gh workflow run build-offline-kb.yml -f release_tag="${TAG}"
  gh run watch --exit-status
  gh release download "${TAG}" \
    --dir "${OUT_DIR}" \
    --pattern manuals-bundle.sqlite.zst \
    --pattern manifest.json \
    --pattern SHA256SUMS \
    --clobber
else
  "${PYTHON_BIN}" kb-builder/harvest_manuals.py
  "${PYTHON_BIN}" kb-builder/build_index.py
  "${PYTHON_BIN}" kb-builder/verify_bundle.py
  zstd -T0 -19 -f "${OUT_DIR}/manuals-bundle.sqlite" -o "${ZST}"
  (
    cd "${OUT_DIR}"
    sha256_write manuals-bundle.sqlite.zst manifest.json > SHA256SUMS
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
    --notes "Offline manuals Hybrid SQLite bundle"
fi

"${PYTHON_BIN}" kb-builder/write_lock.py \
  --manifest "${MANIFEST}" \
  --harvest-meta "${HARVEST_META}" \
  --zst "${ZST}" \
  --sha256sums "${SUMS}" \
  --release-tag "${TAG}" \
  --out "${REPO_ROOT}/kb-builder/manuals-lock.json"

git add kb-builder/manuals-lock.json
if [[ -z "$(git diff --cached --name-only)" ]]; then
  printf 'kb-builder/manuals-lock.json unchanged; skipping commit/PR.\n'
  git checkout main
  git branch -D "${BRANCH}" >/dev/null 2>&1 || true
  printf 'On fandango3 run: murray-kb-sync\n'
  exit 0
fi

git commit -m "$(cat <<'EOF'
chore(kb): refresh offline manuals lock

Murray anota el SHA del bundle nuevo sin meter un solo .sqlite al Git.
El kraken de manuales queda en GitHub Releases; el repo solo guarda el lock.

- Update kb-builder/manuals-lock.json with release tag, SHAs, sizes
- Keep binary bundles out of git history
EOF
)"

git push -u origin HEAD
gh pr create --fill --base main
if [[ "${NO_MERGE}" -eq 0 ]]; then
  gh pr merge --merge --delete-branch
  git checkout main
  git pull --ff-only origin main
fi

printf 'On fandango3 run: murray-kb-sync\n'
