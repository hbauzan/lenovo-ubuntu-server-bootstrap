#!/usr/bin/env python3
"""Deterministically write a KB lockfile from build artifacts."""
from __future__ import annotations

import argparse
import json
from pathlib import Path

from kb_common import EMBED_DIM, EMBED_MODEL_ID, EMBED_RUNTIME, SCHEMA_VERSION, repo_root, sha256_file, write_json


def parse_sha256sums(path: Path) -> dict[str, str]:
    mapping: dict[str, str] = {}
    if not path.is_file():
        return mapping
    for line in path.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        parts = line.split()
        if len(parts) >= 2:
            mapping[parts[-1].lstrip("*")] = parts[0]
    return mapping


def fallback_zst_sha256(sums: dict[str, str], zst_arg: str) -> str | None:
    if zst_arg:
        named = sums.get(Path(zst_arg).name)
        if named:
            return named
    for name, digest in sums.items():
        if Path(name).name.endswith(".sqlite.zst"):
            return digest
    return sums.get("manuals-bundle.sqlite.zst")


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--manifest", required=True)
    parser.add_argument("--harvest-meta", default="")
    parser.add_argument("--zst", default="")
    parser.add_argument("--sha256sums", default="")
    parser.add_argument("--release-tag", default="")
    parser.add_argument("--out", default=str(repo_root() / "kb-builder" / "manuals-lock.json"))
    args = parser.parse_args()

    manifest = json.loads(Path(args.manifest).read_text(encoding="utf-8"))
    harvest_meta = {}
    if args.harvest_meta:
        harvest_path = Path(args.harvest_meta)
        if harvest_path.is_file():
            harvest_meta = json.loads(harvest_path.read_text(encoding="utf-8"))

    zst_sha256 = None
    zst_bytes = 0
    if args.zst:
        zst_path = Path(args.zst)
        if zst_path.is_file():
            zst_sha256 = sha256_file(zst_path)
            zst_bytes = zst_path.stat().st_size
    sums = parse_sha256sums(Path(args.sha256sums)) if args.sha256sums else {}
    if not zst_sha256:
        zst_sha256 = fallback_zst_sha256(sums, args.zst)

    sources = {}
    for name, meta in (harvest_meta.get("sources") or {}).items():
        if isinstance(meta, dict) and meta.get("sha"):
            sources[name] = meta["sha"]

    lock = {
        "schema_version": SCHEMA_VERSION,
        "bundle_id": manifest.get("bundle_id") or "manuals-core",
        "release_tag": args.release_tag or None,
        "built_at_utc": manifest.get("built_at_utc"),
        "bundle_sha256": None,
        "zst_sha256": zst_sha256,
        "raw_bytes": int(manifest.get("raw_bytes") or 0),
        "db_bytes": int(manifest.get("db_bytes") or 0),
        "zst_bytes": zst_bytes,
        "total_docs": int(manifest.get("total_docs") or 0),
        "total_chunks": int(manifest.get("total_chunks") or 0),
        "embed_model_id": manifest.get("embed_model_id") or EMBED_MODEL_ID,
        "embed_runtime": EMBED_RUNTIME,
        "embed_dim": int(manifest.get("embed_dim") or EMBED_DIM),
        "sources": sources,
    }
    db_path = Path(manifest.get("db_path") or "")
    if db_path.is_file():
        lock["bundle_sha256"] = sha256_file(db_path)
    write_json(Path(args.out), lock)
    print(json.dumps({"wrote": args.out, "release_tag": lock["release_tag"], "zst_sha256": lock["zst_sha256"]}, indent=2))


if __name__ == "__main__":
    main()
