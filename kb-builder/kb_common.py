#!/usr/bin/env python3
"""Shared Phase 2 helpers: caps, SQLite schema, sqlite-vec, e5 ONNX embeddings."""
from __future__ import annotations

import hashlib
import json
import os
import sqlite3
import struct
import sys
import urllib.request
from pathlib import Path
from typing import Iterable

HARD_CAP_BYTES = 20 * 1024 * 1024 * 1024
SCHEMA_VERSION = "1"
EMBED_MODEL_ID = "intfloat/multilingual-e5-small"
EMBED_DIM = 384
EMBED_QUANT = "float32"
EMBED_RUNTIME = "onnxruntime-cpu"
ONNX_FILENAME = "multilingual-e5-small-model_O4.onnx"
TOKENIZER_FILENAME = "multilingual-e5-small-tokenizer.json"
ONNX_URL = "https://huggingface.co/intfloat/multilingual-e5-small/resolve/main/onnx/model_O4.onnx"
TOKENIZER_URL = "https://huggingface.co/intfloat/multilingual-e5-small/resolve/main/onnx/tokenizer.json"
ONNX_SHA256 = "4654c156f3e4171abc9c716cdb771bf9116455d15ac1aab364aeeede0e3205b0"
TOKENIZER_SHA256 = "0b44a9d7b51c3c62626640cda0e2c2f70fdacdc25bbbd68038369d14ebdf4c39"
ONNX_BYTES = 235052531
TOKENIZER_BYTES = 17082730

CANONICAL_SCOPES = [
    "ubuntu",
    "docker",
    "caddy",
    "portainer",
    "jellyfin",
    "plex",
    "qbittorrent",
    "byparr",
    "arr",
    "recyclarr",
    "samba",
    "cockpit",
]


def repo_root() -> Path:
    return Path(__file__).resolve().parent.parent


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def download_verified(url: str, dest: Path, sha256: str, expected_bytes: int) -> None:
    dest.parent.mkdir(parents=True, exist_ok=True)
    if dest.is_file() and dest.stat().st_size == expected_bytes and sha256_file(dest) == sha256:
        return
    tmp = dest.with_suffix(dest.suffix + ".part")
    req = urllib.request.Request(url, headers={"User-Agent": "murray-kb-builder"})
    with urllib.request.urlopen(req, timeout=120) as resp, tmp.open("wb") as out:
        while True:
            chunk = resp.read(1024 * 1024)
            if not chunk:
                break
            out.write(chunk)
    if tmp.stat().st_size != expected_bytes or sha256_file(tmp) != sha256:
        tmp.unlink(missing_ok=True)
        raise SystemExit(f"SHA256/size mismatch for {dest.name}")
    tmp.replace(dest)


def ensure_embed_files(model_dir: Path) -> tuple[Path, Path]:
    onnx = model_dir / ONNX_FILENAME
    tok = model_dir / TOKENIZER_FILENAME
    download_verified(ONNX_URL, onnx, ONNX_SHA256, ONNX_BYTES)
    download_verified(TOKENIZER_URL, tok, TOKENIZER_SHA256, TOKENIZER_BYTES)
    return onnx, tok


def connect_sqlite(path: Path | str) -> sqlite3.Connection:
    con = sqlite3.connect(str(path))
    con.row_factory = sqlite3.Row
    con.execute("PRAGMA foreign_keys=ON")
    return con


def load_sqlite_vec(con: sqlite3.Connection) -> None:
    try:
        import sqlite_vec
    except ImportError as exc:
        raise SystemExit("sqlite-vec is required: pip install sqlite-vec==0.1.9") from exc
    if not hasattr(con, "enable_load_extension"):
        raise SystemExit("Python sqlite3 lacks enable_load_extension; use Homebrew/system Python with extension support")
    con.enable_load_extension(True)
    sqlite_vec.load(con)
    con.enable_load_extension(False)


def serialize_f32(vec: list[float]) -> bytes:
    return struct.pack(f"{len(vec)}f", *vec)


def create_schema(con: sqlite3.Connection, with_vectors: bool) -> None:
    con.executescript(
        """
        CREATE TABLE bundle_meta (
          key TEXT PRIMARY KEY,
          value TEXT NOT NULL
        );
        CREATE TABLE documents (
          doc_id INTEGER PRIMARY KEY,
          bundle_id TEXT NOT NULL,
          scope TEXT NOT NULL,
          source_name TEXT NOT NULL,
          rel_path TEXT NOT NULL,
          title TEXT NOT NULL,
          source_ref TEXT NOT NULL,
          UNIQUE(bundle_id, scope, rel_path)
        );
        CREATE TABLE chunks (
          chunk_id INTEGER PRIMARY KEY,
          doc_id INTEGER NOT NULL REFERENCES documents(doc_id) ON DELETE CASCADE,
          scope TEXT NOT NULL,
          heading_path TEXT NOT NULL,
          chunk_index INTEGER NOT NULL,
          token_est INTEGER NOT NULL,
          content TEXT NOT NULL,
          citation TEXT NOT NULL
        );
        CREATE VIRTUAL TABLE chunks_fts USING fts5(
          heading_path,
          content,
          scope UNINDEXED,
          citation UNINDEXED,
          content='chunks',
          content_rowid='chunk_id',
          tokenize='unicode61 remove_diacritics 2'
        );
        CREATE TRIGGER chunks_ai AFTER INSERT ON chunks BEGIN
          INSERT INTO chunks_fts(rowid, heading_path, content, scope, citation)
          VALUES (new.chunk_id, new.heading_path, new.content, new.scope, new.citation);
        END;
        CREATE TRIGGER chunks_ad AFTER DELETE ON chunks BEGIN
          INSERT INTO chunks_fts(chunks_fts, rowid, heading_path, content, scope, citation)
          VALUES ('delete', old.chunk_id, old.heading_path, old.content, old.scope, old.citation);
        END;
        CREATE TRIGGER chunks_au AFTER UPDATE ON chunks BEGIN
          INSERT INTO chunks_fts(chunks_fts, rowid, heading_path, content, scope, citation)
          VALUES ('delete', old.chunk_id, old.heading_path, old.content, old.scope, old.citation);
          INSERT INTO chunks_fts(rowid, heading_path, content, scope, citation)
          VALUES (new.chunk_id, new.heading_path, new.content, new.scope, new.citation);
        END;
        """
    )
    if with_vectors:
        load_sqlite_vec(con)
        con.execute(
            f"""
            CREATE VIRTUAL TABLE chunks_vec USING vec0(
              chunk_id INTEGER PRIMARY KEY,
              scope TEXT PARTITION KEY,
              embedding float[{EMBED_DIM}]
            )
            """
        )


class E5Embedder:
    def __init__(self, onnx_path: Path, tokenizer_path: Path):
        import numpy as np
        import onnxruntime as ort
        from tokenizers import Tokenizer

        self.np = np
        self.tokenizer = Tokenizer.from_file(str(tokenizer_path)).compile()
        self.session = ort.InferenceSession(str(onnx_path), providers=["CPUExecutionProvider"])
        self.input_names = {i.name for i in self.session.get_inputs()}

    def _encode_batch(self, texts: list[str]) -> list[list[float]]:
        np = self.np
        encoded = [self.tokenizer.encode(t) for t in texts]
        max_len = min(512, max((len(e.ids) for e in encoded), default=1))
        ids = np.zeros((len(texts), max_len), dtype=np.int64)
        mask = np.zeros((len(texts), max_len), dtype=np.int64)
        types = np.zeros((len(texts), max_len), dtype=np.int64)
        for i, enc in enumerate(encoded):
            tok_ids = list(enc.ids)[:max_len]
            tok_mask = list(enc.attention_mask)[:max_len]
            n = len(tok_ids)
            ids[i, :n] = tok_ids
            mask[i, :n] = tok_mask
            if getattr(enc, "type_ids", None):
                types[i, :n] = list(enc.type_ids)[:max_len]
        feeds = {}
        if "input_ids" in self.input_names:
            feeds["input_ids"] = ids
        if "attention_mask" in self.input_names:
            feeds["attention_mask"] = mask
        if "token_type_ids" in self.input_names:
            feeds["token_type_ids"] = types
        outputs = self.session.run(None, feeds)
        hidden = outputs[0]
        mask_f = mask.astype(np.float32)[:, :, None]
        summed = (hidden * mask_f).sum(axis=1)
        counts = np.clip(mask_f.sum(axis=1), 1e-9, None)
        pooled = summed / counts
        norms = np.linalg.norm(pooled, axis=1, keepdims=True)
        pooled = pooled / np.clip(norms, 1e-12, None)
        return pooled.astype(np.float32).tolist()

    def embed_passages(self, texts: list[str], batch_size: int = 16) -> list[list[float]]:
        out: list[list[float]] = []
        prefixed = [f"passage: {t}" for t in texts]
        for i in range(0, len(prefixed), batch_size):
            out.extend(self._encode_batch(prefixed[i : i + batch_size]))
        return out

    def embed_query(self, text: str) -> list[float]:
        return self._encode_batch([f"query: {text}"])[0]


def token_est(text: str) -> int:
    return max(1, (len(text) + 3) // 4)


def chunk_markdown(text: str, max_tokens: int = 500, overlap_tokens: int = 50) -> list[tuple[str, str]]:
    lines = text.splitlines()
    sections: list[tuple[str, list[str]]] = []
    heading = "root"
    buf: list[str] = []
    in_fence = False
    for line in lines:
        if line.strip().startswith("```"):
            in_fence = not in_fence
        if not in_fence and line.startswith("#"):
            if buf:
                sections.append((heading, buf))
            heading = line.lstrip("#").strip() or heading
            buf = [line]
        else:
            buf.append(line)
    if buf:
        sections.append((heading, buf))

    chunks: list[tuple[str, str]] = []
    max_chars = max_tokens * 4
    overlap_chars = overlap_tokens * 4
    for heading_path, body_lines in sections:
        body = "\n".join(body_lines).strip()
        if not body:
            continue
        if token_est(body) <= max_tokens:
            chunks.append((heading_path, body))
            continue
        start = 0
        while start < len(body):
            end = min(len(body), start + max_chars)
            piece = body[start:end].strip()
            if piece:
                chunks.append((heading_path, piece))
            if end >= len(body):
                break
            start = max(end - overlap_chars, start + 1)
    return chunks


def dir_bytes(path: Path) -> int:
    total = 0
    if not path.exists():
        return 0
    for p in path.rglob("*"):
        if p.is_file():
            total += p.stat().st_size
    return total


def write_json(path: Path, data: object) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(data, indent=2, sort_keys=True) + "\n", encoding="utf-8")


def assert_cap(raw_bytes: int, db_bytes: int) -> None:
    total = raw_bytes + db_bytes
    if total >= HARD_CAP_BYTES:
        raise SystemExit(f"HARD CAP exceeded: raw+db={total} >= {HARD_CAP_BYTES}")
