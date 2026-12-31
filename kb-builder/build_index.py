#!/usr/bin/env python3
"""Build a canonical Hybrid SQLite bundle (FTS5 + sqlite-vec)."""
from __future__ import annotations

import argparse
import json
import os
import tempfile
from datetime import datetime, timezone
from pathlib import Path

from kb_common import (
    EMBED_DIM,
    EMBED_MODEL_ID,
    EMBED_QUANT,
    SCHEMA_VERSION,
    E5Embedder,
    assert_cap,
    chunk_markdown,
    connect_sqlite,
    create_schema,
    dir_bytes,
    ensure_embed_files,
    repo_root,
    serialize_f32,
    token_est,
    write_json,
)

TEXT_SUFFIXES = {".md", ".mdx", ".txt", ".markdown", ".rst"}


def iter_docs(root: Path) -> list[Path]:
    docs = []
    for path in sorted(root.rglob("*")):
        if path.is_symlink():
            continue
        if path.is_file() and path.suffix.lower() in TEXT_SUFFIXES and path.name != "harvest-meta.json":
            docs.append(path)
    return docs


def infer_scope(path: Path, harvest_root: Path, default_scope: str) -> str:
    try:
        rel = path.relative_to(harvest_root)
        if rel.parts:
            return rel.parts[0]
    except ValueError:
        pass
    return default_scope


def inner_rel_path(rel: str, scope: str) -> str:
    prefix = f"{scope}/"
    if rel.startswith(prefix):
        return rel[len(prefix) :]
    return rel


def format_citation(scope: str, inner_rel: str, heading: str) -> str:
    if scope == "fandango3":
        return f"[kb:{inner_rel}#{heading}]"
    if scope == "status":
        return f"[status:{Path(inner_rel).stem}#{heading}]"
    return f"[manual:{scope}/{inner_rel}#{heading}]"


def manifest_path_for(db_path: Path, bundle_id: str) -> Path:
    if bundle_id == "local-state":
        return db_path.parent / "local-state.manifest.json"
    return db_path.parent / "manifest.json"


def indexed_scopes(db_path: Path) -> list[str]:
    con = connect_sqlite(db_path)
    try:
        rows = con.execute("SELECT DISTINCT scope FROM documents ORDER BY scope").fetchall()
        return [str(row["scope"]) for row in rows]
    finally:
        con.close()


def build_bundle(
    harvest_dir: Path,
    db_path: Path,
    bundle_id: str,
    model_dir: Path,
    with_vectors: bool,
    default_scope: str = "ubuntu",
) -> dict:
    db_path.parent.mkdir(parents=True, exist_ok=True)
    tmp_db = db_path.with_name(db_path.name + ".tmp")
    if tmp_db.exists():
        tmp_db.unlink()

    con = connect_sqlite(tmp_db)
    create_schema(con, with_vectors=with_vectors)

    embedder = None
    if with_vectors:
        onnx, tok = ensure_embed_files(model_dir)
        embedder = E5Embedder(onnx, tok)

    docs = iter_docs(harvest_dir)
    total_chunks = 0
    pending_texts: list[str] = []
    pending_ids: list[tuple[int, str]] = []

    def flush_vectors() -> None:
        nonlocal pending_texts, pending_ids
        if not embedder or not pending_texts:
            return
        vectors = embedder.embed_passages(pending_texts, batch_size=16)
        for (chunk_id, scope), vec in zip(pending_ids, vectors):
            con.execute(
                "INSERT INTO chunks_vec(chunk_id, scope, embedding) VALUES (?, ?, ?)",
                (chunk_id, scope, serialize_f32(vec)),
            )
        pending_texts = []
        pending_ids = []

    inserted_docs = 0
    try:
        for doc_path in docs:
            text = doc_path.read_text(encoding="utf-8", errors="replace")
            if not text.strip():
                continue
            scope = infer_scope(doc_path, harvest_dir, default_scope)
            rel = doc_path.relative_to(harvest_dir).as_posix()
            inner_rel = inner_rel_path(rel, scope)
            title = doc_path.stem
            for line in text.splitlines():
                if line.startswith("#"):
                    title = line.lstrip("#").strip() or title
                    break
            cur = con.execute(
                """
                INSERT INTO documents(bundle_id, scope, source_name, rel_path, title, source_ref)
                VALUES (?, ?, ?, ?, ?, ?)
                """,
                (bundle_id, scope, inner_rel.split("/")[0] if "/" in inner_rel else bundle_id, rel, title, "harvest"),
            )
            doc_id = int(cur.lastrowid)
            inserted_docs += 1
            chunks = chunk_markdown(text)
            for idx, (heading, content) in enumerate(chunks):
                citation = format_citation(scope, inner_rel, heading)
                cur = con.execute(
                    """
                    INSERT INTO chunks(doc_id, scope, heading_path, chunk_index, token_est, content, citation)
                    VALUES (?, ?, ?, ?, ?, ?, ?)
                    """,
                    (doc_id, scope, heading, idx, token_est(content), content, citation),
                )
                chunk_id = int(cur.lastrowid)
                total_chunks += 1
                if with_vectors:
                    pending_texts.append(content[:4000])
                    pending_ids.append((chunk_id, scope))
                    if len(pending_texts) >= 32:
                        flush_vectors()
            if total_chunks and total_chunks % 500 == 0:
                print(f"[build] chunks={total_chunks}", flush=True)
                con.commit()
        flush_vectors()

        raw_bytes = dir_bytes(harvest_dir)
        meta = {
            "schema_version": SCHEMA_VERSION,
            "bundle_id": bundle_id,
            "built_at_utc": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
            "embed_model_id": EMBED_MODEL_ID if with_vectors else "",
            "embed_dim": str(EMBED_DIM if with_vectors else 0),
            "embed_quant": EMBED_QUANT if with_vectors else "",
            "total_docs": str(inserted_docs),
            "total_chunks": str(total_chunks),
            "raw_bytes": str(raw_bytes),
            "sources_json": json.dumps({"harvest_dir": str(harvest_dir)}),
        }
        for key, value in meta.items():
            con.execute("INSERT INTO bundle_meta(key, value) VALUES (?, ?)", (key, value))
        con.commit()
        con.execute("VACUUM")
        con.close()
        con = None

        db_bytes = tmp_db.stat().st_size
        con = connect_sqlite(tmp_db)
        con.execute("INSERT OR REPLACE INTO bundle_meta(key, value) VALUES ('db_bytes', ?)", (str(db_bytes),))
        con.commit()
        con.close()
        con = None
        db_bytes = tmp_db.stat().st_size
        assert_cap(raw_bytes, db_bytes)
        os.chmod(tmp_db, 0o644)
        tmp_db.replace(db_path)
    except Exception:
        if con is not None:
            con.close()
        if tmp_db.exists():
            tmp_db.unlink()
        raise

    result = {
        "bundle_id": bundle_id,
        "db_path": str(db_path),
        "raw_bytes": raw_bytes,
        "db_bytes": db_path.stat().st_size,
        "total_docs": inserted_docs,
        "total_chunks": total_chunks,
        "scopes": indexed_scopes(db_path),
        "schema_version": SCHEMA_VERSION,
        "embed_model_id": EMBED_MODEL_ID if with_vectors else None,
        "embed_dim": EMBED_DIM if with_vectors else 0,
        "built_at_utc": meta["built_at_utc"],
    }
    write_json(manifest_path_for(db_path, bundle_id), result)
    print(json.dumps(result, indent=2), flush=True)
    return result


def _copy_markdown_tree(src_dir: Path, dest_root: Path, skip_latest: bool = False) -> None:
    if not src_dir.exists():
        return
    for path in src_dir.rglob("*.md"):
        if path.is_symlink() or (skip_latest and path.name == "latest.md"):
            continue
        dest = dest_root / path.relative_to(src_dir)
        dest.parent.mkdir(parents=True, exist_ok=True)
        dest.write_text(path.read_text(encoding="utf-8", errors="replace"), encoding="utf-8")


def build_local_state(kb_dir: Path, status_dir: Path, db_path: Path) -> dict:
    with tempfile.TemporaryDirectory(prefix="murray-local-harvest-") as staging_name:
        staging = Path(staging_name)
        _copy_markdown_tree(kb_dir, staging / "fandango3")
        if status_dir.exists():
            status_dest = staging / "status"
            status_dest.mkdir(parents=True, exist_ok=True)
            for path in status_dir.glob("*.md"):
                if path.is_symlink() or path.name == "latest.md":
                    continue
                dest = status_dest / path.name
                dest.write_text(path.read_text(encoding="utf-8", errors="replace"), encoding="utf-8")
        return build_bundle(
            staging,
            db_path,
            "local-state",
            Path("/tmp"),
            with_vectors=False,
            default_scope="fandango3",
        )


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--harvest", default=str(repo_root() / "kb-builder" / ".cache" / "harvest"))
    parser.add_argument("--db", default=str(repo_root() / "kb-builder" / ".cache" / "out" / "manuals-bundle.sqlite"))
    parser.add_argument("--model-dir", default=str(repo_root() / "kb-builder" / ".cache" / "models"))
    parser.add_argument("--bundle-id", default="manuals-core")
    parser.add_argument("--no-vectors", action="store_true")
    parser.add_argument("--local-state", action="store_true")
    parser.add_argument("--kb-dir", default=str(repo_root() / "docs" / "kb"))
    parser.add_argument("--status-dir", default="/srv/ai-kb/status")
    args = parser.parse_args()
    if args.local_state:
        build_local_state(Path(args.kb_dir), Path(args.status_dir), Path(args.db))
    else:
        build_bundle(
            Path(args.harvest),
            Path(args.db),
            args.bundle_id,
            Path(args.model_dir),
            with_vectors=not args.no_vectors,
        )


if __name__ == "__main__":
    main()
