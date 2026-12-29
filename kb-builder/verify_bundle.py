#!/usr/bin/env python3
"""Offline verification: schema, 20 GB cap, BM25 flag recall, ES->EN vector recall."""
from __future__ import annotations

import argparse
import json
import re
import tempfile
from pathlib import Path

from build_index import build_local_state
from kb_common import (
    CANONICAL_SCOPES,
    HARD_CAP_BYTES,
    E5Embedder,
    connect_sqlite,
    ensure_embed_files,
    load_sqlite_vec,
    repo_root,
    serialize_f32,
)

BM25_TESTS = [
    ("vfs_fruit", ["samba", "fruit"]),
    ("netplan apply", ["netplan"]),
    ("memory_working_set_limit", ["qbittorrent", "working_set"]),
    ("tls internal on_demand", ["caddy", "tls", "on_demand"]),
    ("smartctl", ["smart"]),
]

VECTOR_TESTS = [
    (
        "evitar duplicar espacio en disco al mover descargas de torrents",
        ["hardlink", "atomic", "instant"],
    ),
    (
        "configurar aceleracion de video intel en contenedor",
        ["quicksync", "va-api", "vaapi", "intel"],
    ),
]

DOUBLED_PREFIX = re.compile(
    r"(?:manual:)?("
    + "|".join(CANONICAL_SCOPES + ["fandango3", "status"])
    + r")/\1/"
)


def fts_top(con, query: str, limit: int = 3) -> list[dict]:
    rows = con.execute(
        """
        SELECT c.chunk_id, c.scope, c.citation, c.content, c.heading_path
        FROM chunks_fts
        JOIN chunks c ON c.chunk_id = chunks_fts.rowid
        WHERE chunks_fts MATCH ?
        ORDER BY bm25(chunks_fts)
        LIMIT ?
        """,
        (query, limit),
    ).fetchall()
    return [dict(r) for r in rows]


def vec_top(con, embedder: E5Embedder, query: str, limit: int = 5) -> list[dict]:
    vec = serialize_f32(embedder.embed_query(query))
    rows = con.execute(
        """
        SELECT v.chunk_id, v.distance, c.scope, c.citation, c.content, c.heading_path
        FROM chunks_vec v
        JOIN chunks c ON c.chunk_id = v.chunk_id
        WHERE v.embedding MATCH ? AND k = ?
        ORDER BY v.distance
        """,
        (vec, limit),
    ).fetchall()
    return [dict(r) for r in rows]


def haystack(rows: list[dict]) -> str:
    return " ".join(
        f"{r.get('scope','')} {r.get('citation','')} {r.get('heading_path','')} {r.get('content','')}".lower()
        for r in rows
    )


def assert_citations(con) -> None:
    bad = []
    for row in con.execute("SELECT citation FROM chunks"):
        citation = row["citation"]
        if DOUBLED_PREFIX.search(citation) or "arr/arr/" in citation or "fandango3/fandango3/" in citation:
            bad.append(citation)
            if len(bad) >= 5:
                break
    if bad:
        raise SystemExit(f"doubled citation prefixes: {bad}")
    print("[verify] citation prefixes OK")


def verify_local_state_fixture() -> None:
    with tempfile.TemporaryDirectory(prefix="murray-local-state-fixture-") as tmp:
        root = Path(tmp)
        kb_dir = root / "kb"
        status_dir = root / "status"
        kb_dir.mkdir()
        status_dir.mkdir()
        (kb_dir / "INDEX.md").write_text("# Index\n\nCurated fandango3 fixture.\n", encoding="utf-8")
        day = status_dir / "2026-12-29.md"
        day.write_text("# Status\n\nunique-status-token-xyz telemetry.\n", encoding="utf-8")
        (status_dir / "latest.md").symlink_to(day.name)
        db_path = root / "local-state.sqlite"
        build_local_state(kb_dir, status_dir, db_path)

        if not db_path.is_file():
            raise SystemExit("local-state fixture did not produce sqlite")
        if db_path.with_name(db_path.name + ".tmp").exists():
            raise SystemExit("temporary sqlite leftover after atomic swap")
        if not (root / "local-state.manifest.json").is_file():
            raise SystemExit("missing local-state.manifest.json")
        if (root / ".local-harvest").exists():
            raise SystemExit("fixed .local-harvest directory should not be used")

        con = connect_sqlite(db_path)
        rels = [r["rel_path"] for r in con.execute("SELECT rel_path FROM documents")]
        if any(Path(rel).name == "latest.md" for rel in rels):
            raise SystemExit(f"latest.md was indexed: {rels}")
        token_hits = con.execute(
            "SELECT COUNT(*) AS n FROM chunks WHERE content LIKE '%unique-status-token-xyz%'"
        ).fetchone()["n"]
        if token_hits != 1:
            raise SystemExit(f"status symlink duplicated chunks: hits={token_hits}")
        citations = [r["citation"] for r in con.execute("SELECT citation FROM chunks")]
        if not any(c.startswith("[kb:") for c in citations):
            raise SystemExit(f"missing [kb:...] citation: {citations}")
        if not any(c.startswith("[status:2026-12-29#") for c in citations):
            raise SystemExit(f"missing [status:2026-12-29#...] citation: {citations}")
        if any("fandango3/fandango3/" in c or c.startswith("[manual:fandango3/") for c in citations):
            raise SystemExit(f"unexpected local-state citation: {citations}")
        assert_citations(con)
        con.close()
    print("[verify] local-state fixture PASS")


def verify(db_path: Path, harvest_dir: Path, model_dir: Path, require_vectors: bool) -> None:
    if not db_path.is_file():
        raise SystemExit(f"missing bundle {db_path}")
    if db_path.with_name(db_path.name + ".tmp").exists():
        raise SystemExit("temporary sqlite leftover after atomic swap")
    expected_manifest = db_path.parent / "manifest.json"
    if not expected_manifest.is_file():
        raise SystemExit(f"missing release manifest {expected_manifest}")

    con = connect_sqlite(db_path)
    tables = {r[0] for r in con.execute("SELECT name FROM sqlite_master WHERE type IN ('table','view')")}
    for required in ("bundle_meta", "documents", "chunks", "chunks_fts"):
        if required not in tables:
            raise SystemExit(f"missing table {required}")
    meta = {r["key"]: r["value"] for r in con.execute("SELECT key, value FROM bundle_meta")}
    if meta.get("schema_version") != "1":
        raise SystemExit(f"unexpected schema_version {meta.get('schema_version')}")

    raw_bytes = int(meta.get("raw_bytes") or 0)
    db_bytes = db_path.stat().st_size
    if raw_bytes + db_bytes >= HARD_CAP_BYTES:
        raise SystemExit("20 GB cap exceeded")

    scopes = {
        r["scope"]: r["n"]
        for r in con.execute("SELECT scope, COUNT(*) AS n FROM documents GROUP BY scope")
    }
    missing = [s for s in CANONICAL_SCOPES if scopes.get(s, 0) <= 0]
    if missing and meta.get("bundle_id") == "manuals-core":
        raise SystemExit(f"scopes with zero documents: {missing}")

    print(f"[verify] docs={meta.get('total_docs')} chunks={meta.get('total_chunks')} raw={raw_bytes} db={db_bytes}")
    print(f"[verify] scopes={json.dumps(scopes, sort_keys=True)}")
    assert_citations(con)

    for query, needles in BM25_TESTS:
        match = query if " " not in query else " ".join(query.split())
        try:
            rows = fts_top(con, match, 3)
        except Exception:
            rows = fts_top(con, " OR ".join(query.split()), 3)
        blob = haystack(rows)
        if not rows or not any(n in blob for n in needles):
            raise SystemExit(f"BM25 miss for {query!r}: top={rows[:3]}")
        print(f"[verify] BM25 PASS {query!r} -> {rows[0]['citation']}")

    if require_vectors:
        if "chunks_vec" not in tables:
            raise SystemExit("chunks_vec missing")
        load_sqlite_vec(con)
        onnx, tok = ensure_embed_files(model_dir)
        embedder = E5Embedder(onnx, tok)
        for query, needles in VECTOR_TESTS:
            rows = vec_top(con, embedder, query, 5)
            blob = haystack(rows)
            if not rows or not any(n in blob for n in needles):
                raise SystemExit(f"vector miss for {query!r}: top={rows[:5]}")
            print(f"[verify] VECTOR PASS {query!r} -> {rows[0]['citation']}")

    verify_local_state_fixture()
    print("[verify] PASS")


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--db", default=str(repo_root() / "kb-builder" / ".cache" / "out" / "manuals-bundle.sqlite"))
    parser.add_argument("--harvest", default=str(repo_root() / "kb-builder" / ".cache" / "harvest"))
    parser.add_argument("--model-dir", default=str(repo_root() / "kb-builder" / ".cache" / "models"))
    parser.add_argument("--no-vectors", action="store_true")
    args = parser.parse_args()
    verify(Path(args.db), Path(args.harvest), Path(args.model_dir), require_vectors=not args.no_vectors)


if __name__ == "__main__":
    main()
