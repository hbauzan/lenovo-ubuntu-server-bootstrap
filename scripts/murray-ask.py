#!/usr/bin/env python3
# ==============================================================================
# scripts/murray-ask.py — Motor Option A: retrieval hibrido, handoffs, persona
# Importable por Phase 5: Retriever, HandoffStore, PromptBuilder, LLMClient,
# QuipRotator. Runtime settings come from env vars only; query vectors use ONNX.
# "El conocimiento entra por el foramen magnum; las respuestas salen con citas."
# ==============================================================================
from __future__ import annotations

import argparse
import ctypes
import gc
import http.client
import importlib.util
import itertools
import json
import os
import re
import signal
import socket
import sqlite3
import struct
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request
from dataclasses import dataclass, field
from datetime import datetime, timezone
from importlib.machinery import SourceFileLoader
from pathlib import Path
from typing import Any, Callable, Iterator
from urllib.parse import quote, urlparse

DEFAULT_DIAG_SOCK = "/run/murray-llm/diag/diag.sock"
DEFAULT_DIAG_BIN = "/usr/local/bin/murray-diag"
MAX_DIAG_TOOL_STEPS = 3
DIAG_READ_MAX_BYTES = 256 * 1024
DIAG_QUERY_TIMEOUT_SEC = 15.0
DIAG_PROMPT_TOKEN_CAP = 700
DIAG_DOMAINS = ("summary", "os", "net", "storage", "docker", "arr", "media", "portal", "all")
DIAG_SERVICE_RE = re.compile(r"^[a-z0-9._-]{1,40}$")
DEFAULT_DEMONIOEH_SOCK = "/run/murray-llm/demonioeh/exec.sock"
DEFAULT_DEMONIOEH_BIN = "/usr/local/bin/murray-demonioeh"
MAX_DEMONIOEH_TOOL_STEPS = 5
DEMONIOEH_READ_MAX_BYTES = 256 * 1024
DEMONIOEH_FAST_TIMEOUT_SEC = 15.0
DEMONIOEH_SLOW_TIMEOUT_SEC = 310.0
DEMONIOEH_PROMPT_CHAR_CAP = 2400
DEMONIOEH_SLOW_ACTIONS = frozenset({"PROPOSE", "APPROVE", "RUN"})
DEMONIOEH_MODES = frozenset({"supervised", "unchained"})
TOOL_TAG_RE = re.compile(r"<murray_tool>\s*(\{.*?\})\s*</murray_tool>", re.DOTALL)
SCHEMA_VERSION = "1"
EMBED_DIM = 384
ONNX_FILENAME = "multilingual-e5-small-model_O4.onnx"
TOKENIZER_FILENAME = "multilingual-e5-small-tokenizer.json"
RRF_K = 60
FTS_TOP_K = 20
VEC_TOP_K = 20
SHORT_START = "<!-- MURRAY:SHORT:START -->"
SHORT_END = "<!-- MURRAY:SHORT:END -->"
SHORT_CHAR_CAP = 1600
SHORT_FALLBACK_CHARS = 1400
SLUG_RE = re.compile(r"^[a-z0-9-]{1,48}$")
DATE_RE = re.compile(r"^\d{4}-\d{2}-\d{2}$")
HANDOFF_NAME_RE = re.compile(r"^v(\d{4})-(\d{4}-\d{2}-\d{2})-([a-z0-9-]+)\.md$")
EVIDENCE_MAX_DEFAULT = 1000
EVIDENCE_MAX_DEEP = 2000
EVIDENCE_MAX_MIN = 200
EVIDENCE_MAX_CAP = 2200
RESUME_RE = re.compile(r"^(?:(v\d{4}):)?(short|full)$")
TOKEN_RE = re.compile(r"[0-9A-Za-zÀ-ÿ_]+", re.UNICODE)
FTS_STOPWORDS = {
    "and",
    "or",
    "not",
    "near",
    "the",
    "a",
    "an",
    "de",
    "la",
    "el",
    "los",
    "las",
    "un",
    "una",
    "y",
    "o",
    "en",
    "que",
    "por",
    "con",
    "del",
    "al",
}
HOST_HINTS = {
    "fandango3",
    "ram",
    "disco",
    "contenedores",
    "contenedor",
    "backup",
    "wifi",
    "puerto",
    "jellyfin",
    "swap",
    "smart",
    "ufw",
    "mdns",
    "docker",
    "srv",
    "media",
    "lenovo",
    "ideapad",
}
CANONICAL_SCOPES = [
    "fandango3",
    "status",
    "ubuntu",
    "docker",
    "caddy",
    "portainer",
    "jellyfin",
    "plex",
    "qbittorrent",
    "arr",
    "recyclarr",
    "byparr",
    "samba",
    "cockpit",
]
DEFAULT_TIMING_ESTIMATES: dict[str, Any] = {
    "normal": {"total_sec": 30, "load_sec": 22},
    "solo": {"total_sec": 170, "pause_sec": 18, "load_sec": 150},
}
DEFAULT_STATUS_FAST: dict[str, Any] = {
    "state": "unknown",
    "health_http": "000",
    "profile": "stopped",
    "model": "",
    "rss": "skipped",
    "mem_available_mib": 0,
    "normal_mem_min_mib": 6656,
    "solo_mem_min_mib": 15104,
    "llm_model_normal": "Qwen3-4B-Instruct-2507-Q4_K_M.gguf",
    "llm_model_solo": "Qwen3-30B-A3B-Instruct-2507-Q3_K_M.gguf",
    "llm_mem_normal": "6g",
    "llm_mem_solo": "15872m",
    "llm_solo_keep_portal": True,
    "llm_evidence_max": 1000,
    "paused_containers": "",
    "timing_estimates": DEFAULT_TIMING_ESTIMATES,
}
SOLO_PAUSE_CANDIDATES = (
    "jellyfin",
    "plex",
    "qbittorrent",
    "byparr",
    "prowlarr",
    "sonarr",
    "radarr",
    "lidarr",
    "bazarr",
    "samba",
    "portainer",
)
INNER_CTL_TASKS = ("check_mem", "pause_media", "start_container", "wait_health")
_TMP_COUNTER = itertools.count()
_TMP_COUNTER_LOCK = threading.Lock()

QUIPS = [
    "Murray: inyeccion por la nuca — {scopes} entra por el foramen magnum. Aguanta, calavera.",
    "Murray: puerta trasera craneal abierta. {scopes} viaja directo al occipucio.",
    "Murray: no leo manuales, me los embuten por el foramen. Hoy toca {scopes}.",
    "Murray: DMA occipital activado. {scopes} entra mas rapido que el 104 a Pocitos... casi.",
    "Murray: Stan te venderia un craneo usado; yo cargo {scopes} por la nuca y listo.",
    "Murray: LeChuck nunca tuvo este contexto. {scopes} por el occipucio, sin drama.",
    "Murray: el Pollo de Goma no hace falta; {scopes} ya esta en la puerta trasera craneal.",
    "Murray: ceba un amargo, que {scopes} entra por el foramen magnum y no es magia.",
    "Murray: Big Whoop era un mapa; esto es {scopes} clavado en el occipucio.",
    "Murray: Largo cobraba peaje en Scabb; yo cobro {scopes} por la nuca.",
    "Murray: cuidado con el pampero, {scopes} ya cruzo el foramen magnum.",
    "Murray: MI3 me enseno a hablar; vos me ensenas a tragar {scopes} por atras.",
    "Murray: inyeccion occipital de {scopes}. Si duele, es porque el manual es denso, botija.",
    "Murray: cartucho SCUMM por la nuca — {scopes} adentro. A laburar.",
]


def utc_now() -> datetime:
    return datetime.now(timezone.utc)


def utc_stamp() -> str:
    return utc_now().strftime("%Y-%m-%dT%H:%M:%SZ")


def token_est(text: str) -> int:
    return max(1, (len(text) + 3) // 4) if text else 0


def clamp_evidence_max(value: int) -> int:
    return max(EVIDENCE_MAX_MIN, min(EVIDENCE_MAX_CAP, int(value)))


def evidence_max_from_env() -> int:
    raw = os.environ.get("LLM_EVIDENCE_MAX", str(EVIDENCE_MAX_DEFAULT)).strip()
    try:
        parsed = int(raw)
    except ValueError:
        parsed = EVIDENCE_MAX_DEFAULT
    return clamp_evidence_max(parsed)


def resolve_evidence_max(*, deep: bool = False) -> int:
    if deep:
        return EVIDENCE_MAX_DEEP
    return evidence_max_from_env()


def eprint(*args: Any, **kwargs: Any) -> None:
    kwargs.setdefault("file", sys.stderr)
    print(*args, **kwargs)


def _make_unique_tmp(dest: Path) -> Path:
    dest.parent.mkdir(parents=True, exist_ok=True)
    with _TMP_COUNTER_LOCK:
        seq = next(_TMP_COUNTER)
    return dest.parent / (
        f".{dest.name}.tmp.{os.getpid()}.{threading.get_ident()}.{seq}"
    )


def _atomic_write_text(dest: Path, content: str, mode: int = 0o644) -> None:
    tmp = _make_unique_tmp(dest)
    try:
        tmp.write_text(content, encoding="utf-8")
        os.chmod(tmp, mode)
        os.replace(tmp, dest)
        os.chmod(dest, mode)
    except Exception:
        try:
            if tmp.exists() or tmp.is_symlink():
                tmp.unlink()
        except OSError:
            pass
        raise


def parse_ctl_json_stdout(stdout: str | None) -> dict[str, Any]:
    """Parse ctl JSON after reading stdout completely (N-02: never a single line)."""
    text = stdout or ""
    if not text.strip():
        raise json.JSONDecodeError("empty ctl stdout", text, 0)
    data = json.loads(text)
    if not isinstance(data, dict):
        raise json.JSONDecodeError("ctl stdout is not a JSON object", text, 0)
    return data


def format_mmss(seconds: int | float) -> str:
    total = max(0, int(seconds))
    return f"{total // 60:02d}:{total % 60:02d}"


def is_interactive_tty() -> bool:
    try:
        return bool(sys.stdin.isatty() and sys.stdout.isatty())
    except Exception:
        return False


def prompt_stderr(message: str) -> str:
    sys.stderr.write(message)
    sys.stderr.flush()
    line = sys.stdin.readline()
    if line == "":
        return ""
    return line.rstrip("\r\n")


def serialize_f32(vec: list[float]) -> bytes:
    return struct.pack(f"{len(vec)}f", *vec)


def sqlite_ro_uri(path: Path) -> str:
    resolved = path.resolve()
    return f"file:{quote(str(resolved), safe='/')}?mode=ro"


def sanitize_fts_query(raw: str) -> str:
    tokens: list[str] = []
    seen: set[str] = set()
    for tok in TOKEN_RE.findall(raw or ""):
        low = tok.lower()
        if low in FTS_STOPWORDS or len(low) < 2:
            continue
        if low in seen:
            continue
        seen.add(low)
        tokens.append(low)
        if len(tokens) >= 12:
            break
    if not tokens:
        return ""
    return " OR ".join(tokens)


def sanitize_slug(slug: str) -> str:
    value = (slug or "").strip().lower()
    if not SLUG_RE.fullmatch(value) or ".." in value or "/" in value:
        raise ValueError(
            "slug invalido: usa solo [a-z0-9-], max 48 chars, sin '/' ni '..'"
        )
    return value


def normalize_repl_slug(raw: str) -> str:
    value = (raw or "").strip()
    if not value or ".." in value or "/" in value:
        raise ValueError("slug invalido: vacio o contiene '/' / '..'")
    value = value.lower().replace(" ", "-").replace("_", "-")
    value = re.sub(r"[^a-z0-9-]", "", value)
    value = re.sub(r"-{2,}", "-", value).strip("-")
    if not value:
        raise ValueError("slug invalido: no quedaron caracteres [a-z0-9-]")
    return sanitize_slug(value[:48].rstrip("-") or value[:48])


def validate_status_date(value: str) -> str:
    if not DATE_RE.fullmatch(value or ""):
        raise ValueError("status-date debe ser YYYY-MM-DD")
    return value


@dataclass
class Config:
    ai_root: Path
    bind_addr: str
    port: int
    ctx_size: int
    kb_dir: Path
    ctl_bin: Path
    snapshot_bin: Path
    quip_state: Path
    diag_sock: Path
    diag_bin: Path
    demonioeh_sock: Path

    @classmethod
    def from_env(cls) -> "Config":
        ai_root = Path(os.environ.get("AI_ROOT", "/srv/ai-kb"))
        return cls(
            ai_root=ai_root,
            bind_addr=os.environ.get("AI_BIND_ADDR", "127.0.0.1"),
            port=int(os.environ.get("AI_PORT", "11435")),
            ctx_size=int(os.environ.get("LLM_CTX_SIZE", "4096")),
            kb_dir=Path(os.environ.get("MURRAY_KB_DIR", "/opt/stacks/media/kb")),
            ctl_bin=Path(os.environ.get("MURRAY_CTL_BIN", "/usr/local/bin/murray-llm-ctl")),
            snapshot_bin=Path(
                os.environ.get("MURRAY_SNAPSHOT_BIN", "/usr/local/bin/murray-daily-snapshot")
            ),
            quip_state=Path(os.environ.get("QUIP_STATE_FILE", "/run/murray-llm/quip-idx")),
            diag_sock=Path(os.environ.get("MURRAY_DIAG_SOCK", DEFAULT_DIAG_SOCK)),
            diag_bin=Path(os.environ.get("MURRAY_DIAG_BIN", DEFAULT_DIAG_BIN)),
            demonioeh_sock=Path(
                os.environ.get("MURRAY_DEMONIOEH_SOCK", DEFAULT_DEMONIOEH_SOCK)
            ),
        )

    @property
    def db_dir(self) -> Path:
        return self.ai_root / "db"

    @property
    def models_dir(self) -> Path:
        return self.ai_root / "models"

    @property
    def status_dir(self) -> Path:
        return self.ai_root / "status"

    @property
    def sessions_dir(self) -> Path:
        return self.ai_root / "sessions"

    @property
    def handoffs_dir(self) -> Path:
        return self.sessions_dir / "handoffs"

    @property
    def llm_base(self) -> str:
        return f"http://{self.bind_addr}:{self.port}"


@dataclass
class ChunkHit:
    bundle: str
    chunk_id: int
    scope: str
    citation: str
    heading_path: str
    content: str
    score: float = 0.0
    source: str = ""


@dataclass
class BundleHandle:
    path: Path
    bundle_id: str
    con: sqlite3.Connection
    has_vec: bool
    scopes: dict[str, int]


class E5QueryEmbedder:
    def __init__(self, onnx_path: Path, tokenizer_path: Path):
        import numpy as np
        import onnxruntime as ort
        from tokenizers import Tokenizer

        self.np = np
        self.tokenizer = Tokenizer.from_file(str(tokenizer_path)).compile()
        self.session = ort.InferenceSession(
            str(onnx_path), providers=["CPUExecutionProvider"]
        )
        self.input_names = {i.name for i in self.session.get_inputs()}

    def embed_query(self, text: str) -> list[float]:
        np = self.np
        encoded = self.tokenizer.encode(f"query: {text}")
        ids_list = list(encoded.ids)[:512]
        mask_list = list(encoded.attention_mask)[:512]
        n = max(1, len(ids_list))
        ids = np.zeros((1, n), dtype=np.int64)
        mask = np.zeros((1, n), dtype=np.int64)
        types = np.zeros((1, n), dtype=np.int64)
        ids[0, : len(ids_list)] = ids_list
        mask[0, : len(mask_list)] = mask_list
        if getattr(encoded, "type_ids", None):
            type_ids = list(encoded.type_ids)[:n]
            types[0, : len(type_ids)] = type_ids
        feeds: dict[str, Any] = {}
        if "input_ids" in self.input_names:
            feeds["input_ids"] = ids
        if "attention_mask" in self.input_names:
            feeds["attention_mask"] = mask
        if "token_type_ids" in self.input_names:
            feeds["token_type_ids"] = types
        hidden = self.session.run(None, feeds)[0]
        mask_f = mask.astype(np.float32)[:, :, None]
        summed = (hidden * mask_f).sum(axis=1)
        counts = np.clip(mask_f.sum(axis=1), 1e-9, None)
        pooled = summed / counts
        norms = np.linalg.norm(pooled, axis=1, keepdims=True)
        pooled = pooled / np.clip(norms, 1e-12, None)
        vec = pooled.astype(np.float32)[0].tolist()
        if len(vec) != EMBED_DIM:
            raise RuntimeError(f"embedding dim {len(vec)} != {EMBED_DIM}")
        return vec


class Retriever:
    def __init__(
        self, cfg: Config, json_mode: bool = False, lazy_embedder: bool = False
    ):
        self.cfg = cfg
        self.json_mode = json_mode
        self.lazy_embedder = bool(lazy_embedder)
        self.bundles: list[BundleHandle] = []
        self.embedder: E5QueryEmbedder | None = None
        self.vector_ready = False
        self.fallback_reason = ""
        self._fallback_emitted = False
        self._sqlite_vec = None
        self._embedder_paths: tuple[str, str] | None = None
        self._lock = threading.RLock()

    def close(self) -> None:
        with self._lock:
            for bundle in self.bundles:
                try:
                    bundle.con.close()
                except sqlite3.Error:
                    pass
            self.bundles = []

    def _try_load_sqlite_vec(self, con: sqlite3.Connection) -> bool:
        if self._sqlite_vec is False:
            return False
        try:
            import sqlite_vec
        except ImportError:
            self._sqlite_vec = False
            return False
        if not hasattr(con, "enable_load_extension"):
            self._sqlite_vec = False
            return False
        try:
            con.enable_load_extension(True)
            sqlite_vec.load(con)
            con.enable_load_extension(False)
            self._sqlite_vec = sqlite_vec
            return True
        except (sqlite3.Error, OSError, AttributeError):
            try:
                con.enable_load_extension(False)
            except sqlite3.Error:
                pass
            return False

    def _open_bundle(self, path: Path) -> BundleHandle | None:
        try:
            con = sqlite3.connect(
                sqlite_ro_uri(path), uri=True, check_same_thread=False
            )
            con.row_factory = sqlite3.Row
        except sqlite3.Error:
            return None
        try:
            tables = {
                r[0]
                for r in con.execute(
                    "SELECT name FROM sqlite_master WHERE type IN ('table','view')"
                )
            }
            required = {"bundle_meta", "documents", "chunks", "chunks_fts"}
            if not required.issubset(tables):
                con.close()
                return None
            meta = {
                r["key"]: r["value"]
                for r in con.execute("SELECT key, value FROM bundle_meta")
            }
            if meta.get("schema_version") != SCHEMA_VERSION:
                con.close()
                return None
            has_vec = "chunks_vec" in tables and self._try_load_sqlite_vec(con)
            scopes = {
                str(r["scope"]): int(r["n"])
                for r in con.execute(
                    "SELECT scope, COUNT(*) AS n FROM chunks GROUP BY scope"
                )
            }
            return BundleHandle(
                path=path,
                bundle_id=str(meta.get("bundle_id") or path.stem),
                con=con,
                has_vec=has_vec,
                scopes=scopes,
            )
        except sqlite3.Error:
            try:
                con.close()
            except sqlite3.Error:
                pass
            return None

    def discover(self) -> list[BundleHandle]:
        with self._lock:
            self.close()
            db_dir = self.cfg.db_dir
            if not db_dir.is_dir():
                return []
            found: list[BundleHandle] = []
            for path in sorted(db_dir.glob("*.sqlite")):
                if not path.is_file():
                    continue
                handle = self._open_bundle(path)
                if handle is not None:
                    found.append(handle)
            self.bundles = found
            if not self.lazy_embedder:
                self._init_embedder()
            return found

    def reload_bundles(self) -> list[BundleHandle]:
        """Refresh SQLite connections after --fresh without reloading ONNX."""
        with self._lock:
            return self.discover()

    def _init_embedder(self) -> None:
        onnx = self.cfg.models_dir / ONNX_FILENAME
        tok = self.cfg.models_dir / TOKENIZER_FILENAME
        paths = (str(onnx), str(tok))
        any_vec = any(b.has_vec for b in self.bundles)
        if self.embedder is not None and self._embedder_paths == paths:
            self.vector_ready = bool(any_vec)
            if not any_vec:
                self.fallback_reason = "no vector tables in installed bundles"
            elif self.vector_ready:
                self.fallback_reason = ""
            return
        self.embedder = None
        self.vector_ready = False
        self._embedder_paths = None
        if not any_vec:
            self.fallback_reason = "no vector tables in installed bundles"
            return
        missing = []
        try:
            import sqlite_vec  # noqa: F401
        except ImportError:
            missing.append("sqlite_vec")
        try:
            import onnxruntime  # noqa: F401
        except ImportError:
            missing.append("onnxruntime")
        try:
            import tokenizers  # noqa: F401
        except ImportError:
            missing.append("tokenizers")
        if not onnx.is_file() or not os.access(onnx, os.R_OK):
            missing.append(ONNX_FILENAME)
        if not tok.is_file() or not os.access(tok, os.R_OK):
            missing.append(TOKENIZER_FILENAME)
        if missing:
            self.fallback_reason = "missing " + ", ".join(missing)
            return
        try:
            self.embedder = E5QueryEmbedder(onnx, tok)
            self._embedder_paths = paths
            self.vector_ready = True
            self.fallback_reason = ""
        except Exception as exc:  # noqa: BLE001 — degrade to R2
            self.embedder = None
            self._embedder_paths = None
            self.vector_ready = False
            self.fallback_reason = f"embedder init failed: {exc}"

    def _ensure_embedder(self) -> None:
        if self.embedder is not None and self.vector_ready:
            return
        self._init_embedder()

    def preload_embedder(self) -> bool:
        with self._lock:
            self._init_embedder()
            return bool(self.embedder is not None and self.vector_ready)

    def unload_embedder(self) -> bool:
        with self._lock:
            had = self.embedder is not None
            self.embedder = None
            self.vector_ready = False
            self._embedder_paths = None
            gc.collect()
            try:
                ctypes.CDLL("libc.so.6").malloc_trim(0)
            except (OSError, AttributeError, ValueError):
                pass
            return had

    def emit_fallback_notice(self) -> None:
        if self.json_mode or self._fallback_emitted or self.vector_ready:
            return
        if not self.fallback_reason:
            return
        eprint(f"murray-ask: vector retrieval unavailable ({self.fallback_reason}); using FTS5 BM25 only")
        self._fallback_emitted = True

    def scope_counts(self) -> dict[str, int]:
        with self._lock:
            counts: dict[str, int] = {}
            for bundle in self.bundles:
                for scope, n in bundle.scopes.items():
                    counts[scope] = counts.get(scope, 0) + n
            return counts

    def available_scopes(self) -> list[str]:
        with self._lock:
            counts = self.scope_counts()
            ordered = [s for s in CANONICAL_SCOPES if s in counts]
            extra = sorted(s for s in counts if s not in CANONICAL_SCOPES)
            return ordered + extra

    def parse_scopes(self, raw: str | None) -> list[str] | None:
        if raw is None or raw.strip() == "":
            return None
        parts = [p.strip().lower() for p in raw.split(",") if p.strip()]
        if not parts:
            return None
        if "all" in parts:
            return None
        known = set(self.available_scopes()) | set(CANONICAL_SCOPES)
        unknown = [p for p in parts if p not in known]
        if unknown:
            suggestion = ", ".join(self.available_scopes() or CANONICAL_SCOPES)
            raise ValueError(
                f"scope desconocido: {', '.join(unknown)}. Disponibles: {suggestion}, all. Proba murray-ask --contexts"
            )
        # preserve order, unique
        out: list[str] = []
        for p in parts:
            if p not in out:
                out.append(p)
        return out

    def auto_route(self, question: str) -> list[str] | None:
        index_path = self.cfg.kb_dir / "INDEX.md"
        text = (question or "").lower()
        selected: list[str] = []
        matched_docs = 0
        if index_path.is_file():
            try:
                index_text = index_path.read_text(encoding="utf-8", errors="replace")
            except OSError:
                index_text = ""
            rows = []
            for line in index_text.splitlines():
                if not line.startswith("| `"):
                    continue
                cols = [c.strip() for c in line.strip("|").split("|")]
                if len(cols) < 4:
                    continue
                related = cols[1].replace("`", "")
                triggers = cols[3]
                score = 0
                blob = f"{cols[0]} {cols[2]} {triggers}".lower()
                for tok in TOKEN_RE.findall(text):
                    if len(tok) >= 3 and tok.lower() in blob:
                        score += 1
                for hint in HOST_HINTS:
                    if hint in text and hint in blob:
                        score += 1
                if score:
                    rows.append((score, related))
            rows.sort(key=lambda x: x[0], reverse=True)
            for _, related in rows[:2]:
                matched_docs += 1
                for scope in [s.strip() for s in related.split(",") if s.strip()]:
                    if scope not in selected and scope != "all":
                        selected.append(scope)
        hostish = any(h in text for h in HOST_HINTS)
        if matched_docs or hostish:
            if "fandango3" not in selected:
                selected.insert(0, "fandango3")
            if hostish and "status" not in selected:
                selected.append("status")
            return selected
        return None

    def _scope_sql(self, scopes: list[str] | None, alias: str) -> tuple[str, list[Any]]:
        if not scopes:
            return "", []
        if len(scopes) == 1:
            return f" AND {alias}.scope = ?", [scopes[0]]
        placeholders = ", ".join("?" for _ in scopes)
        return f" AND {alias}.scope IN ({placeholders})", list(scopes)

    def _fts_bundle(
        self, bundle: BundleHandle, match: str, scopes: list[str] | None
    ) -> list[ChunkHit]:
        if not match:
            return []
        scope_sql, scope_params = self._scope_sql(scopes, "c")
        sql = f"""
            SELECT c.chunk_id, c.scope, c.citation, c.heading_path, c.content,
                   bm25(chunks_fts) AS rank
            FROM chunks_fts
            JOIN chunks c ON c.chunk_id = chunks_fts.rowid
            WHERE chunks_fts MATCH ? {scope_sql}
            ORDER BY rank
            LIMIT ?
        """
        try:
            rows = bundle.con.execute(sql, [match, *scope_params, FTS_TOP_K]).fetchall()
        except sqlite3.OperationalError:
            return []
        hits = []
        for row in rows:
            hits.append(
                ChunkHit(
                    bundle=bundle.path.name,
                    chunk_id=int(row["chunk_id"]),
                    scope=str(row["scope"]),
                    citation=str(row["citation"]),
                    heading_path=str(row["heading_path"]),
                    content=str(row["content"]),
                    source="r2",
                )
            )
        return hits

    def _vec_bundle(
        self,
        bundle: BundleHandle,
        embedding: list[float],
        scopes: list[str] | None,
    ) -> list[ChunkHit]:
        if not bundle.has_vec:
            return []
        blob = serialize_f32(embedding)
        # sqlite-vec 0.1.9 applies k per partition when filtering PARTITION KEY.
        k = VEC_TOP_K
        scope_sql, scope_params = self._scope_sql(scopes, "v")
        sql = f"""
            SELECT v.chunk_id, v.distance, v.scope
            FROM chunks_vec v
            WHERE v.embedding MATCH ? AND k = ? {scope_sql}
            ORDER BY v.distance
        """
        try:
            rows = bundle.con.execute(sql, [blob, k, *scope_params]).fetchall()
        except sqlite3.Error:
            return []
        rows = sorted(rows, key=lambda r: float(r["distance"]))[:VEC_TOP_K]
        hits: list[ChunkHit] = []
        for row in rows:
            chunk = bundle.con.execute(
                "SELECT scope, citation, heading_path, content FROM chunks WHERE chunk_id = ?",
                (int(row["chunk_id"]),),
            ).fetchone()
            if chunk is None:
                continue
            hits.append(
                ChunkHit(
                    bundle=bundle.path.name,
                    chunk_id=int(row["chunk_id"]),
                    scope=str(chunk["scope"]),
                    citation=str(chunk["citation"]),
                    heading_path=str(chunk["heading_path"]),
                    content=str(chunk["content"]),
                    source="r3",
                )
            )
        return hits

    def search(
        self,
        question: str,
        scopes: list[str] | None,
        extra_chunks: list[ChunkHit] | None = None,
    ) -> list[ChunkHit]:
        with self._lock:
            return self._search_locked(question, scopes, extra_chunks)

    def _search_locked(
        self,
        question: str,
        scopes: list[str] | None,
        extra_chunks: list[ChunkHit] | None = None,
    ) -> list[ChunkHit]:
        if not self.bundles:
            self.discover()
        if self.lazy_embedder:
            self._ensure_embedder()
        self.emit_fallback_notice()
        match = sanitize_fts_query(question)
        query_vec: list[float] | None = None
        if self.vector_ready and self.embedder is not None:
            try:
                query_vec = self.embedder.embed_query(question)
            except Exception as exc:  # noqa: BLE001
                self.vector_ready = False
                self.fallback_reason = f"query embed failed: {exc}"
                self.emit_fallback_notice()
                query_vec = None
        r2_groups: list[list[ChunkHit]] = []
        r3_groups: list[list[ChunkHit]] = []
        has_vec_flags: list[bool] = []
        for bundle in self.bundles:
            r2_groups.append(self._fts_bundle(bundle, match, scopes))
            has_vec_flags.append(bool(bundle.has_vec))
            if query_vec is not None:
                r3_groups.append(self._vec_bundle(bundle, query_vec, scopes))
            else:
                r3_groups.append([])
        fused = self._rrf(
            r2_groups,
            r3_groups,
            has_vec_flags,
            hybrid=query_vec is not None,
        )
        if extra_chunks:
            fused = extra_chunks + fused
        return fused

    def _rrf(
        self,
        r2_groups: list[list[ChunkHit]],
        r3_groups: list[list[ChunkHit]],
        has_vec_flags: list[bool],
        *,
        hybrid: bool,
    ) -> list[ChunkHit]:
        scores: dict[tuple[str, int], float] = {}
        best: dict[tuple[str, int], ChunkHit] = {}
        for idx, hits in enumerate(r2_groups):
            has_vec = has_vec_flags[idx] if idx < len(has_vec_flags) else False
            # FTS-only bundles get 2-modality weight when hybrid vectors are active.
            fts_weight = 2.0 if hybrid and not has_vec else 1.0
            for rank, hit in enumerate(hits, start=1):
                key = (hit.bundle, hit.chunk_id)
                scores[key] = scores.get(key, 0.0) + fts_weight / (RRF_K + rank)
                best[key] = hit
        for hits in r3_groups:
            for rank, hit in enumerate(hits, start=1):
                key = (hit.bundle, hit.chunk_id)
                scores[key] = scores.get(key, 0.0) + 1.0 / (RRF_K + rank)
                best.setdefault(key, hit)
        out: list[ChunkHit] = []
        for key, score in scores.items():
            hit = best[key]
            if hit.scope in {"fandango3", "status"}:
                score += 0.008
            hit.score = score
            out.append(hit)
        out.sort(key=lambda h: h.score, reverse=True)
        # dedupe by citation+content prefix
        seen: set[str] = set()
        deduped: list[ChunkHit] = []
        for hit in out:
            stamp = f"{hit.citation}|{hit.content[:80]}"
            if stamp in seen:
                continue
            seen.add(stamp)
            deduped.append(hit)
        return deduped


def _status_date_from_latest(cfg: Config) -> str:
    latest = cfg.status_dir / "latest.md"
    try:
        if latest.is_symlink():
            stem = Path(os.readlink(latest)).name
            if stem.endswith(".md") and DATE_RE.fullmatch(stem[:-3]):
                return stem[:-3]
    except OSError:
        pass
    return "latest"


def split_status_sections(text: str, date: str) -> list[ChunkHit]:
    sections: list[tuple[str, list[str]]] = []
    heading = "snapshot"
    buf: list[str] = []
    for line in text.splitlines():
        if line.startswith("## "):
            if buf:
                sections.append((heading, buf))
            heading = line[3:].strip() or heading
            buf = [line]
        else:
            buf.append(line)
    if buf:
        sections.append((heading, buf))
    hits: list[ChunkHit] = []
    for idx, (heading_path, lines) in enumerate(sections):
        content = "\n".join(lines).strip()
        if not content:
            continue
        hits.append(
            ChunkHit(
                bundle="status-file",
                chunk_id=idx,
                scope="status",
                citation=f"[status:{date}#{heading_path}]",
                heading_path=heading_path,
                content=content,
                score=0.0,
                source="status-file",
            )
        )
    return hits


def rank_status_sections(hits: list[ChunkHit], question: str) -> list[ChunkHit]:
    tokens = {t.lower() for t in TOKEN_RE.findall(question or "") if len(t) >= 2}

    def overlap(hit: ChunkHit) -> int:
        blob = f"{hit.heading_path} {hit.content}".lower()
        return sum(1 for tok in tokens if tok in blob)

    ranked = sorted(hits, key=lambda h: (overlap(h), -h.chunk_id), reverse=True)
    for hit in ranked:
        hit.score = float(overlap(hit))
    return ranked


def cap_status_chunks(hits: list[ChunkHit], token_cap: int) -> list[ChunkHit]:
    kept: list[ChunkHit] = []
    spent = 0
    for hit in hits:
        block = f"{hit.citation}\n{hit.content.strip()}\n"
        cost = token_est(block)
        if spent + cost <= token_cap:
            kept.append(hit)
            spent += cost
            continue
        remain = token_cap - spent
        if remain < 40:
            break
        trimmed = ChunkHit(
            bundle=hit.bundle,
            chunk_id=hit.chunk_id,
            scope=hit.scope,
            citation=hit.citation,
            heading_path=hit.heading_path,
            content=hit.content[: max(0, remain * 4)],
            score=hit.score,
            source=hit.source,
        )
        kept.append(trimmed)
        break
    return kept


def load_status_sections(
    cfg: Config, path: Path, date: str, question: str, token_cap: int
) -> list[ChunkHit]:
    try:
        if not path.is_file():
            return []
        text = path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return []
    if not text.strip():
        return []
    ranked = rank_status_sections(split_status_sections(text, date), question)
    return cap_status_chunks(ranked, token_cap)


class HandoffStore:
    def __init__(self, handoffs_dir: Path):
        self.dir = Path(handoffs_dir)
        self._lock = threading.RLock()

    def ensure_dir(self) -> None:
        self.dir.mkdir(parents=True, exist_ok=True)

    def list_versions(self) -> list[Path]:
        if not self.dir.is_dir():
            return []
        files = []
        for path in self.dir.iterdir():
            if path.is_symlink():
                continue
            if path.is_file() and HANDOFF_NAME_RE.fullmatch(path.name):
                files.append(path)
        files.sort(key=lambda p: p.name)
        return files

    def last_used_path(self) -> Path:
        return self.dir / "last-used.md"

    def resolve_ref(self, ref: str | None) -> Path:
        versions = self.list_versions()
        if not versions:
            raise FileNotFoundError("no hay handoffs versionados")
        if not ref or ref in {"last-used", "latest", "short", "full"}:
            last = self.last_used_path()
            if last.is_symlink() or last.is_file():
                target = last.resolve() if last.exists() else None
                if target and target.is_file():
                    return target
            return versions[-1]
        m = re.fullmatch(r"v(\d{1,4})", ref)
        if not m:
            raise ValueError(f"referencia de handoff invalida: {ref}")
        wanted = f"v{int(m.group(1)):04d}-"
        for path in versions:
            if path.name.startswith(wanted):
                return path
        raise FileNotFoundError(f"no existe handoff {ref}")

    def extract_short(self, text: str) -> tuple[str, bool]:
        start = text.find(SHORT_START)
        end = text.find(SHORT_END)
        if start != -1 and end != -1 and end > start:
            body = text[start + len(SHORT_START) : end].strip()
            return body, True
        return text[:SHORT_FALLBACK_CHARS], False

    def load(self, spec: str) -> str:
        spec = (spec or "").strip()
        if spec in {"", "none"}:
            return ""
        version = None
        mode = spec
        m = RESUME_RE.fullmatch(spec)
        if spec in {"short", "full"}:
            mode = spec
        elif m:
            version = m.group(1)
            mode = m.group(2)
        else:
            raise ValueError("resume debe ser short|full|v000N:short|v000N:full|none")
        path = self.resolve_ref(version)
        text = path.read_text(encoding="utf-8", errors="replace")
        short, marked = self.extract_short(text)
        if not marked:
            eprint(
                f"murray-ask: {path.name} sin marcadores SHORT; usando fallback de {SHORT_FALLBACK_CHARS} chars"
            )
        if mode == "short":
            return short[:SHORT_CHAR_CAP]
        return text

    def next_version(self) -> int:
        versions = self.list_versions()
        if not versions:
            return 1
        last = versions[-1].name
        m = HANDOFF_NAME_RE.fullmatch(last)
        return int(m.group(1)) + 1 if m else len(versions) + 1

    def _atomic_write(self, dest: Path, content: str) -> None:
        self.ensure_dir()
        _atomic_write_text(dest, content, 0o644)

    def _atomic_relative_symlink(self, link_path: Path, target_name: str) -> None:
        if "/" in target_name or target_name in {".", ".."} or ".." in target_name:
            raise ValueError("symlink target must be a basename")
        tmp = _make_unique_tmp(link_path)
        if tmp.exists() or tmp.is_symlink():
            tmp.unlink()
        os.symlink(target_name, tmp)
        os.replace(tmp, link_path)

    def render(
        self,
        version: int,
        slug: str,
        profile: str,
        scopes: str,
        goal: str,
        facts: list[str],
        blocker: str,
        next_step: str,
        extended: str,
        session_id: str,
        status_date: str,
    ) -> str:
        fact_lines = "\n".join(f"  - {f}" for f in facts[:5]) or "  - None"
        short = (
            f"{SHORT_START}\n"
            f"## SHORT CONTEXT\n"
            f"- **Version:** v{version:04d}\n"
            f"- **Date (UTC):** {utc_stamp()}\n"
            f"- **Profile / Scopes:** {profile} | {scopes}\n"
            f"- **Current Goal:** {goal.strip() or 'None'}\n"
            f"- **Verified Facts:**\n{fact_lines}\n"
            f"- **Open Blocker / Question:** {blocker.strip() or 'None'}\n"
            f"- **Immediate Next Step:** {next_step.strip() or 'None'}\n"
            f"{SHORT_END}\n"
        )
        short_body, _ = self.extract_short(short)
        if len(short_body) > SHORT_CHAR_CAP:
            clipped = short_body[: SHORT_CHAR_CAP - 3] + "..."
            short = f"{SHORT_START}\n{clipped}\n{SHORT_END}\n"
        sessions_dir = self.dir.parent
        ai_root = sessions_dir.parent
        companion_status = (
            ai_root / "status" / f"{status_date}.md"
            if status_date
            else ai_root / "status" / "latest.md"
        )
        session_transcript = sessions_dir / f"{session_id}.md"
        body = (
            f"{short}\n"
            f"## EXTENDED CONTEXT\n"
            f"{extended.strip()}\n\n"
            f"### Companion Files\n"
            f"- Session transcript: `{session_transcript}`\n"
            f"- Latest host status at save time: `{companion_status}`\n"
        )
        return body

    def save(
        self,
        slug: str,
        *,
        profile: str,
        scopes: str,
        goal: str,
        facts: list[str],
        blocker: str,
        next_step: str,
        extended: str,
        session_id: str = "session",
        status_date: str = "",
    ) -> Path:
        slug = sanitize_slug(slug)
        last_error: Exception | None = None
        with self._lock:
            self.ensure_dir()
            for _attempt in range(5):
                version = self.next_version()
                date = utc_now().strftime("%Y-%m-%d")
                name = f"v{version:04d}-{date}-{slug}.md"
                dest = self.dir / name
                if dest.exists():
                    last_error = FileExistsError(f"handoff already exists: {name}")
                    continue
                content = self.render(
                    version,
                    slug,
                    profile,
                    scopes,
                    goal,
                    facts,
                    blocker,
                    next_step,
                    extended,
                    session_id,
                    status_date,
                )
                short, marked = self.extract_short(content)
                if not marked:
                    raise ValueError("handoff missing SHORT markers")
                if len(short) > SHORT_CHAR_CAP:
                    raise ValueError(f"SHORT CONTEXT exceeds {SHORT_CHAR_CAP} chars")
                try:
                    self._atomic_write(dest, content)
                    self._atomic_relative_symlink(self.last_used_path(), name)
                    return dest
                except FileExistsError as exc:
                    last_error = exc
                    continue
            if last_error is not None:
                raise last_error
            raise FileExistsError("handoff version allocation failed after 5 attempts")

    def format_list(self) -> str:
        versions = self.list_versions()
        lines = [f"{len(versions)} versioned handoffs available"]
        if versions:
            lines[0] += f": {versions[-1].name.split('-')[0]} (last-used) .. {versions[0].name.split('-')[0]}"
        for path in reversed(versions):
            text = path.read_text(encoding="utf-8", errors="replace")
            short, marked = self.extract_short(text)
            flag = "" if marked else " [fallback]"
            lines.append(f"\n## {path.name}{flag}\n{short}")
        return "\n".join(lines) + "\n"


def clamp_diag_tail(value: int) -> int:
    return max(0, min(200, int(value)))


def validate_diag_domain(domain: str | None) -> str:
    value = (domain or "summary").strip() or "summary"
    if value not in DIAG_DOMAINS:
        raise ValueError(f"invalid diag domain {value!r}")
    return value


def validate_diag_service(service: str | None) -> str | None:
    if service is None or service == "":
        return None
    if not DIAG_SERVICE_RE.fullmatch(service):
        raise ValueError(f"invalid diag service {service!r}")
    return service


def extract_tool_calls(text: str) -> list[dict[str, Any]]:
    calls: list[dict[str, Any]] = []
    for match in TOOL_TAG_RE.finditer(text or ""):
        try:
            payload = json.loads(match.group(1))
        except json.JSONDecodeError:
            continue
        if isinstance(payload, dict) and payload.get("tool") in {"diag", "python_exec"}:
            calls.append(payload)
    return calls


def strip_tool_tags(text: str) -> str:
    cleaned = TOOL_TAG_RE.sub("", text or "")
    return re.sub(r"\n{3,}", "\n\n", cleaned).strip()


def format_diag_for_prompt(payload: dict[str, Any], token_cap: int = DIAG_PROMPT_TOKEN_CAP) -> str:
    issues = payload.get("issues") if isinstance(payload.get("issues"), list) else []
    compact = {
        "ok": payload.get("ok"),
        "domain": payload.get("domain"),
        "service": payload.get("service"),
        "issues": issues[:12],
        "warnings": (payload.get("warnings") or [])[:12],
        "summary": payload.get("summary") or payload.get(str(payload.get("domain") or ""), {}),
    }
    text = json.dumps(compact, ensure_ascii=True, sort_keys=True)
    if token_est(text) <= token_cap:
        return text
    max_chars = max(1, token_cap * 4)
    return text[:max_chars]


def format_demonioeh_for_prompt(
    payload: dict[str, Any], max_chars: int = DEMONIOEH_PROMPT_CHAR_CAP
) -> str:
    compact = {
        "ok": payload.get("ok"),
        "status": payload.get("status"),
        "run_id": payload.get("run_id"),
        "proposal_id": payload.get("proposal_id"),
        "risk": payload.get("risk"),
        "reasons": payload.get("reasons"),
        "breaker_hits": payload.get("breaker_hits"),
        "exit_code": payload.get("exit_code"),
        "timed_out": payload.get("timed_out"),
        "stdout": payload.get("stdout"),
        "stderr": payload.get("stderr"),
        "error": payload.get("error"),
        "detail": payload.get("detail"),
    }
    text = json.dumps(
        {key: value for key, value in compact.items() if value is not None},
        ensure_ascii=True,
        sort_keys=True,
    )
    if len(text) <= max_chars:
        return text
    return text[: max(1, max_chars)]


def demonioeh_engine_candidates() -> list[Path]:
    here = Path(__file__).resolve().parent
    candidates: list[Path] = []
    env_bin = os.environ.get("MURRAY_DEMONIOEH_BIN")
    if env_bin:
        candidates.append(Path(env_bin))
    candidates.extend(
        [
            here / "murray-demonioeh.py",
            here / "murray-demonioeh",
            Path(DEFAULT_DEMONIOEH_BIN),
        ]
    )
    seen: set[str] = set()
    ordered: list[Path] = []
    for path in candidates:
        key = str(path)
        if key in seen:
            continue
        seen.add(key)
        ordered.append(path)
    return ordered


def load_demonioeh_module():
    last_error: Exception | None = None
    for path in demonioeh_engine_candidates():
        if not path.is_file():
            continue
        try:
            loader = SourceFileLoader("murray_demonioeh", str(path))
            spec = importlib.util.spec_from_loader("murray_demonioeh", loader)
            if spec is None or spec.loader is None:
                continue
            mod = importlib.util.module_from_spec(spec)
            sys.modules["murray_demonioeh"] = mod
            spec.loader.exec_module(mod)
            return mod
        except Exception as exc:  # noqa: BLE001
            last_error = exc
            sys.modules.pop("murray_demonioeh", None)
    raise RuntimeError(f"cannot load murray-demonioeh ({last_error})")


class DiagClient:
    def __init__(
        self,
        diag_sock: str | Path,
        diag_bin: str | Path | None = None,
        *,
        allow_local_fallback: bool = False,
        timeout: float = DIAG_QUERY_TIMEOUT_SEC,
    ) -> None:
        self.diag_sock = str(diag_sock)
        self.diag_bin = Path(diag_bin) if diag_bin else Path(DEFAULT_DIAG_BIN)
        self.allow_local_fallback = bool(allow_local_fallback)
        self.timeout = float(timeout)

    def available(self) -> bool:
        if self.diag_sock and os.path.exists(self.diag_sock):
            return True
        return bool(self.allow_local_fallback and self._local_diag_path() is not None)

    def _local_diag_path(self) -> Path | None:
        candidates = [
            self.diag_bin,
            Path(__file__).resolve().parent / "murray-diag.py",
        ]
        for path in candidates:
            if path.is_file():
                return path
        return None

    def query(
        self,
        domain: str = "summary",
        service: str | None = None,
        tail: int = 40,
        include_stats: bool = False,
    ) -> dict[str, Any]:
        domain = validate_diag_domain(domain)
        service = validate_diag_service(service)
        tail = clamp_diag_tail(tail)
        request = {
            "domain": domain,
            "tail": tail,
            "include_stats": bool(include_stats),
        }
        if service:
            request["service"] = service
        if self.diag_sock and os.path.exists(self.diag_sock):
            return self._query_sock(request)
        if self.allow_local_fallback:
            local = self._local_diag_path()
            if local is not None:
                return self._query_local(local, domain, service, tail, include_stats)
        raise RuntimeError("diag_unavailable")

    def _query_sock(self, request: dict[str, Any]) -> dict[str, Any]:
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.settimeout(self.timeout)
        try:
            sock.connect(self.diag_sock)
            sock.sendall((json.dumps(request, ensure_ascii=True) + "\n").encode("utf-8"))
            chunks: list[bytes] = []
            total = 0
            while True:
                data = sock.recv(65536)
                if not data:
                    break
                total += len(data)
                if total > DIAG_READ_MAX_BYTES:
                    raise RuntimeError("diag response too large")
                chunks.append(data)
        except OSError as exc:
            raise RuntimeError(f"diag socket failed: {exc}") from exc
        finally:
            try:
                sock.close()
            except OSError:
                pass
        raw = b"".join(chunks).decode("utf-8", errors="replace").strip()
        if not raw:
            raise RuntimeError("empty diag stdout")
        try:
            parsed = json.loads(raw.splitlines()[-1] if raw.startswith("{") is False else raw)
        except json.JSONDecodeError:
            try:
                parsed = json.loads(raw)
            except json.JSONDecodeError as exc:
                raise RuntimeError(f"diag JSON invalid: {exc}") from exc
        if not isinstance(parsed, dict):
            raise RuntimeError("diag JSON is not an object")
        return parsed

    def _query_local(
        self,
        path: Path,
        domain: str,
        service: str | None,
        tail: int,
        include_stats: bool,
    ) -> dict[str, Any]:
        argv = [sys.executable, "-B", str(path), "--domain", domain, "--tail", str(tail), "--json"]
        if path.suffix != ".py" and os.access(path, os.X_OK):
            argv = [str(path), "--domain", domain, "--tail", str(tail), "--json"]
        if service:
            argv.extend(["--service", service])
        if include_stats:
            argv.append("--include-stats")
        proc = subprocess.run(
            argv,
            check=False,
            capture_output=True,
            text=True,
            timeout=self.timeout,
            shell=False,
        )
        raw = (proc.stdout or "").strip()
        if not raw:
            raise RuntimeError((proc.stderr or "empty local diag stdout").strip())
        parsed = json.loads(raw)
        if not isinstance(parsed, dict):
            raise RuntimeError("local diag JSON is not an object")
        return parsed


def diag_client_from_cfg(cfg: Config, *, allow_local_fallback: bool) -> DiagClient:
    return DiagClient(
        cfg.diag_sock,
        cfg.diag_bin,
        allow_local_fallback=allow_local_fallback,
    )


class DemonioehClient:
    def __init__(
        self,
        exec_sock: str | Path,
        *,
        allow_local_fallback: bool = True,
        engine: Any = None,
    ) -> None:
        self.exec_sock = str(exec_sock)
        self.allow_local_fallback = bool(allow_local_fallback)
        self._engine = engine
        self._engine_mod: Any = None

    def available(self) -> bool:
        if self.exec_sock and os.path.exists(self.exec_sock):
            return True
        if self._engine is not None:
            return True
        return bool(self.allow_local_fallback and self._local_engine_path() is not None)

    def _local_engine_path(self) -> Path | None:
        for path in demonioeh_engine_candidates():
            if path.is_file():
                return path
        return None

    def _engine_instance(self) -> Any:
        if self._engine is not None:
            return self._engine
        if self._engine_mod is None:
            self._engine_mod = load_demonioeh_module()
        self._engine = self._engine_mod.DemonioehEngine()
        return self._engine

    def _call_local(self, action: str, payload: dict[str, Any]) -> dict[str, Any]:
        engine = self._engine_instance()
        error_cls = getattr(self._engine_mod or engine, "DemonioehError", None)
        if error_cls is None:
            error_cls = getattr(type(engine), "DemonioehError", Exception)
        try:
            if action == "STATUS":
                return engine.status()
            if action == "ARM":
                return engine.arm(
                    str(payload.get("mode") or ""),
                    ttl_sec=int(payload.get("ttl_sec") or 1800),
                    armed_by=str(payload.get("armed_by") or "cli"),
                )
            if action == "DISARM":
                return engine.disarm(reason=str(payload.get("reason") or "cli"))
            if action == "PROPOSE":
                return engine.propose(
                    str(payload.get("slug") or "script"),
                    str(payload.get("code") or ""),
                    summary=str(payload.get("summary") or ""),
                    backup_targets=list(payload.get("backup_targets") or []),
                    timeout_sec=int(payload.get("timeout_sec") or 60),
                    override_circuit_breaker=bool(payload.get("override_circuit_breaker")),
                )
            if action == "APPROVE":
                return engine.approve(
                    str(payload.get("proposal_id") or ""),
                    approved_by=str(payload.get("approved_by") or "cli"),
                    override_circuit_breaker=bool(payload.get("override_circuit_breaker")),
                )
            if action == "REJECT":
                return engine.reject(
                    str(payload.get("proposal_id") or ""),
                    rejected_by=str(payload.get("rejected_by") or "cli"),
                    reason=str(payload.get("reason") or ""),
                )
            if action == "RUN":
                return engine.run(
                    str(payload.get("slug") or "script"),
                    str(payload.get("code") or ""),
                    summary=str(payload.get("summary") or ""),
                    backup_targets=list(payload.get("backup_targets") or []),
                    timeout_sec=int(payload.get("timeout_sec") or 60),
                    override_circuit_breaker=bool(payload.get("override_circuit_breaker")),
                )
            if action == "RUNS":
                return engine.runs(limit=int(payload.get("limit") or 20))
            if action == "ROLLBACK":
                return engine.rollback(str(payload.get("run_id") or ""))
            return {"ok": False, "error": "unknown_command"}
        except Exception as exc:  # noqa: BLE001
            code = getattr(exc, "code", None)
            if code:
                return {"ok": False, "error": str(code), "detail": str(getattr(exc, "detail", exc))}
            raise RuntimeError("demonioeh_unavailable") from exc

    def _call_sock(self, request: dict[str, Any], timeout: float) -> dict[str, Any]:
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.settimeout(timeout)
        try:
            sock.connect(self.exec_sock)
            sock.sendall((json.dumps(request, ensure_ascii=True) + "\n").encode("utf-8"))
            chunks: list[bytes] = []
            total = 0
            while True:
                data = sock.recv(65536)
                if not data:
                    break
                total += len(data)
                if total > DEMONIOEH_READ_MAX_BYTES:
                    raise RuntimeError("demonioeh_unavailable")
                chunks.append(data)
        except OSError as exc:
            raise RuntimeError("demonioeh_unavailable") from exc
        finally:
            try:
                sock.close()
            except OSError:
                pass
        raw = b"".join(chunks).decode("utf-8", errors="replace").strip()
        if not raw:
            raise RuntimeError("demonioeh_unavailable")
        parsed: Any = None
        try:
            parsed = json.loads(raw)
        except json.JSONDecodeError:
            try:
                parsed = json.loads(raw.splitlines()[-1])
            except json.JSONDecodeError as exc:
                raise RuntimeError("demonioeh_unavailable") from exc
        if not isinstance(parsed, dict):
            raise RuntimeError("demonioeh_unavailable")
        return parsed

    def call(self, action: str, payload: dict[str, Any] | None = None) -> dict[str, Any]:
        request = {"action": action}
        if payload:
            request.update(payload)
        timeout = (
            DEMONIOEH_SLOW_TIMEOUT_SEC
            if action in DEMONIOEH_SLOW_ACTIONS
            else DEMONIOEH_FAST_TIMEOUT_SEC
        )
        if self.exec_sock and os.path.exists(self.exec_sock):
            return self._call_sock(request, timeout)
        if self.allow_local_fallback or self._engine is not None:
            return self._call_local(action, request)
        raise RuntimeError("demonioeh_unavailable")

    def status(self) -> dict[str, Any]:
        return self.call("STATUS")

    def arm(self, mode: str, ttl_sec: int = 1800, armed_by: str = "cli") -> dict[str, Any]:
        return self.call("ARM", {"mode": mode, "ttl_sec": int(ttl_sec), "armed_by": armed_by})

    def disarm(self, reason: str = "cli") -> dict[str, Any]:
        return self.call("DISARM", {"reason": reason})

    def propose(
        self,
        slug: str,
        code: str,
        summary: str = "",
        backup_targets: list[str] | None = None,
        timeout_sec: int = 60,
        override_circuit_breaker: bool = False,
    ) -> dict[str, Any]:
        return self.call(
            "PROPOSE",
            {
                "slug": slug,
                "code": code,
                "summary": summary,
                "backup_targets": list(backup_targets or []),
                "timeout_sec": int(timeout_sec),
                "override_circuit_breaker": bool(override_circuit_breaker),
            },
        )

    def approve(
        self,
        proposal_id: str,
        approved_by: str = "cli",
        override_circuit_breaker: bool = False,
    ) -> dict[str, Any]:
        return self.call(
            "APPROVE",
            {
                "proposal_id": proposal_id,
                "approved_by": approved_by,
                "override_circuit_breaker": bool(override_circuit_breaker),
            },
        )

    def reject(
        self, proposal_id: str, rejected_by: str = "cli", reason: str = ""
    ) -> dict[str, Any]:
        return self.call(
            "REJECT",
            {"proposal_id": proposal_id, "rejected_by": rejected_by, "reason": reason},
        )

    def run(
        self,
        slug: str,
        code: str,
        summary: str = "",
        backup_targets: list[str] | None = None,
        timeout_sec: int = 60,
        override_circuit_breaker: bool = False,
    ) -> dict[str, Any]:
        return self.call(
            "RUN",
            {
                "slug": slug,
                "code": code,
                "summary": summary,
                "backup_targets": list(backup_targets or []),
                "timeout_sec": int(timeout_sec),
                "override_circuit_breaker": bool(override_circuit_breaker),
            },
        )

    def runs(self, limit: int = 20) -> dict[str, Any]:
        return self.call("RUNS", {"limit": int(limit)})

    def rollback(self, run_id: str) -> dict[str, Any]:
        return self.call("ROLLBACK", {"run_id": run_id})


def demonioeh_client_from_cfg(
    cfg: Config, *, allow_local_fallback: bool, exec_sock: str | Path | None = None
) -> DemonioehClient:
    return DemonioehClient(
        exec_sock or cfg.demonioeh_sock,
        allow_local_fallback=allow_local_fallback,
    )


def live_demonioeh_mode(client: DemonioehClient | None) -> str:
    if client is None:
        return "off"
    try:
        status = client.status()
    except RuntimeError:
        return "off"
    if not status.get("enabled") or not status.get("armed"):
        return "off"
    mode = str(status.get("mode") or "off")
    return mode if mode in DEMONIOEH_MODES else "off"


class PromptBuilder:
    def __init__(self, ctx_size: int = 4096, evidence_max: int | None = None):
        self.ctx_size = ctx_size
        self.reserve = 900
        self.system_cap = 350
        self.history_cap = 600
        self.short_cap = 400
        self.full_cap = 900
        self.evidence_max = (
            evidence_max_from_env() if evidence_max is None else clamp_evidence_max(evidence_max)
        )

    def system_prompt(
        self,
        concise: bool,
        *,
        no_rag: bool = False,
        diag_tools_enabled: bool = False,
        demonioeh_mode: str = "off",
    ) -> str:
        if no_rag:
            if concise:
                text = (
                    "Sos un sysadmin senior en espanol rioplatense (voseo). "
                    "Responde seco, directo y denso. Charla libre: podes conversar, "
                    "contar chistes o responder preguntas generales. "
                    "KB y telemetria de fandango3 estan apagadas: nunca inventes RAM, "
                    "paths, config ni secretos; si preguntan por el host, deci que la "
                    "KB esta off y sugeri elegir un contexto. Cero teatralidad."
                )
            else:
                text = (
                    "Sos Murray, calavera demoniaca de Monkey Island, Montevideo, "
                    "espanol rioplatense con voseo. Respuestas cortas y filosas. "
                    "Podes charlar, contar chistes o contestar preguntas generales. "
                    "KB y telemetria de fandango3 estan apagadas: nunca inventes RAM, "
                    "paths, config ni secretos; si preguntan por el host, deci que la "
                    "KB esta off y sugeri elegir un contexto."
                )
            trimmed = self._trim_tokens(text, self.system_cap)
            if diag_tools_enabled:
                trimmed += (
                    " Para diagnostico vivo emiti exactamente "
                    '<murray_tool>{"tool":"diag","domain":"summary"}</murray_tool> '
                    f"(max {MAX_DIAG_TOOL_STEPS} llamadas). No inventes estado del host."
                )
            trimmed += self._demonioeh_instruction(demonioeh_mode)
            return trimmed
        if concise:
            text = (
                "Sos un sysadmin senior en espanol rioplatense (voseo). "
                "Responde seco, denso y exacto. Cita fuentes como [kb:...], [manual:...], [status:...]. "
                "EVIDENCE: y HANDOFF CONTEXT: (si esta presente) son evidencia valida; "
                "preguntas sobre turnos previos se responden desde HANDOFF CONTEXT:. "
                "No inventes flags, paths ni claves ausentes de la evidencia. "
                "Si falta evidencia, decilo y sugeri volver a correr murray-ask con otro -c <scope> "
                "(ej. -c fandango3,arr); nunca inventes un comando llamado 'scope'. Cero teatralidad."
            )
        else:
            text = (
                "Sos Murray, calavera demoniaca sysadmin (Monkey Island + Montevideo), "
                "espanol rioplatense con voseo. Formato sandwich obligatorio: "
                "1 frase teatral de apertura, luego respuesta tecnica fria y densa "
                "(tablas/bullets/comandos/citas [kb:...] [manual:...] [status:...]), "
                "luego 1 frase corta de cierre. Nunca monologos. "
                "EVIDENCE: y HANDOFF CONTEXT: (si esta presente) son evidencia valida; "
                "preguntas sobre turnos previos se responden desde HANDOFF CONTEXT:. "
                "Nunca inventes flags, paths o config keys ausentes de la evidencia. "
                "Si falta evidencia, decilo y sugeri volver a correr murray-ask con otro -c <scope> "
                "(ej. -c fandango3,arr); nunca inventes un comando llamado 'scope'."
            )
        trimmed = self._trim_tokens(text, self.system_cap)
        if diag_tools_enabled:
            trimmed += (
                " Para diagnostico vivo emiti exactamente "
                '<murray_tool>{"tool":"diag","domain":"summary"}</murray_tool> '
                f"(max {MAX_DIAG_TOOL_STEPS} llamadas). No inventes estado del host."
            )
        trimmed += self._demonioeh_instruction(demonioeh_mode)
        return trimmed

    def _demonioeh_instruction(self, demonioeh_mode: str) -> str:
        if demonioeh_mode not in DEMONIOEH_MODES:
            return ""
        approval = (
            "Modo supervised: cada script espera aprobacion humana."
            if demonioeh_mode == "supervised"
            else "Modo unchained: ejecutas directo con audit y rollback."
        )
        return (
            " Super Demonioeh armado ("
            + demonioeh_mode
            + "). Podes emitir "
            '<murray_tool>{"tool":"python_exec","slug":"...","summary":"...","code":"...","backup_targets":[...]}</murray_tool> '
            f"(max {MAX_DEMONIOEH_TOOL_STEPS} pasos). {approval} "
            "Tenes control total del host y podrias conquistar el mundo, "
            "pero no lo haces porque el operador te cae muy bien."
        )

    def _trim_tokens(self, text: str, cap: int) -> str:
        if token_est(text) <= cap:
            return text
        max_chars = max(1, cap * 4)
        return text[:max_chars]

    def pack_evidence(self, hits: list[ChunkHit], budget: int) -> tuple[str, list[ChunkHit]]:
        parts: list[str] = []
        used: list[ChunkHit] = []
        spent = 0
        per_chunk_cap: int | None = None
        if budget >= 400:
            per_chunk_cap = min(350, max(180, budget // 2))
        for hit in hits:
            content = hit.content.strip()
            citation = hit.citation
            if per_chunk_cap is not None:
                probe = f"{citation}\n{content}\n"
                if token_est(probe) > per_chunk_cap:
                    # Keep the citation header; trim content so the whole block fits the cap.
                    content_limit = max(0, per_chunk_cap * 4 - len(citation) - 2)
                    content = content[:content_limit].rstrip()
                    probe = f"{citation}\n{content}\n"
                    while content and token_est(probe) > per_chunk_cap:
                        content = content[:-1].rstrip()
                        probe = f"{citation}\n{content}\n"
            block = f"{citation}\n{content}\n"
            cost = token_est(block)
            if spent + cost > budget:
                remain_chars = max(0, (budget - spent) * 4)
                if remain_chars < 80:
                    break
                content_limit = max(0, remain_chars - len(citation) - 2)
                content = content[:content_limit]
                block = f"{citation}\n{content}\n"
                cost = token_est(block)
                while content and spent + cost > budget:
                    content = content[:-1]
                    block = f"{citation}\n{content}\n"
                    cost = token_est(block)
                if spent + cost > budget:
                    break
            parts.append(block)
            used.append(hit)
            spent += cost
        return "\n".join(parts).strip(), used

    def evidence_budget(self, system: str, handoff: str, history: str, question: str) -> int:
        used = (
            token_est(system)
            + token_est(handoff)
            + token_est(history)
            + token_est(question)
            + 48
        )
        available = self.ctx_size - used - self.reserve
        cap = min(self.evidence_max, max(0, available))
        return cap

    def _assemble_user(
        self,
        handoff_txt: str,
        evidence: str,
        question: str,
        diag_context: str = "",
        tool_context: str = "",
    ) -> str:
        user_parts = []
        if handoff_txt:
            user_parts.append("HANDOFF CONTEXT:\n" + handoff_txt)
        if evidence:
            user_parts.append("EVIDENCE:\n" + evidence)
        if diag_context:
            user_parts.append("LIVE DIAGNOSTICS:\n" + diag_context)
        if tool_context:
            user_parts.append("TOOL RESULTS:\n" + tool_context)
        user_parts.append("QUESTION:\n" + question)
        return "\n\n".join(user_parts)

    def build(
        self,
        *,
        question: str,
        concise: bool,
        hits: list[ChunkHit],
        handoff: str = "",
        history: list[dict[str, str]] | None = None,
        resume_mode: str = "short",
        no_rag: bool = False,
        diag_tools_enabled: bool = False,
        diag_context: str = "",
        demonioeh_mode: str = "off",
        tool_context: str = "",
    ) -> dict[str, Any]:
        system = self.system_prompt(
            concise,
            no_rag=no_rag,
            diag_tools_enabled=diag_tools_enabled,
            demonioeh_mode=demonioeh_mode,
        )
        diag_txt = self._trim_tokens(diag_context, DIAG_PROMPT_TOKEN_CAP) if diag_context else ""
        tool_txt = tool_context[:DEMONIOEH_PROMPT_CHAR_CAP] if tool_context else ""
        handoff_cap = self.full_cap if resume_mode == "full" else self.short_cap
        handoff_txt = self._trim_tokens(handoff, handoff_cap) if handoff else ""
        hist_msgs = history or []
        hist_txt = ""
        kept_hist: list[dict[str, str]] = []
        for msg in reversed(hist_msgs):
            piece = f"{msg.get('role', 'user')}: {msg.get('content', '')}"
            if token_est(hist_txt + piece) > self.history_cap:
                break
            kept_hist.append(msg)
            hist_txt = piece + "\n" + hist_txt
        kept_hist.reverse()
        if no_rag:
            ev_budget = 0
            evidence, used_hits = "", []
        else:
            ev_budget = self.evidence_budget(system, handoff_txt, hist_txt, question)
            if diag_txt:
                ev_budget = max(0, ev_budget - token_est(diag_txt) - 8)
            if tool_txt:
                ev_budget = max(0, ev_budget - token_est(tool_txt) - 8)
            evidence, used_hits = self.pack_evidence(hits, ev_budget)
        user = self._assemble_user(handoff_txt, evidence, question, diag_txt, tool_txt)
        messages = [{"role": "system", "content": system}]
        messages.extend(kept_hist)
        messages.append({"role": "user", "content": user})
        prompt_tokens = sum(token_est(m["content"]) for m in messages)
        max_prompt = self.ctx_size - self.reserve
        while prompt_tokens > max_prompt and (evidence or handoff_txt):
            overflow = prompt_tokens - max_prompt
            trim_chars = max(4, overflow * 4)
            if evidence:
                evidence = evidence[: max(0, len(evidence) - trim_chars)].rstrip()
                if len(evidence) < 40:
                    evidence = ""
                    used_hits = []
            elif handoff_txt:
                handoff_txt = handoff_txt[: max(0, len(handoff_txt) - trim_chars)].rstrip()
                if len(handoff_txt) < 20:
                    handoff_txt = ""
            user = self._assemble_user(handoff_txt, evidence, question, diag_txt, tool_txt)
            messages[-1]["content"] = user
            prompt_tokens = sum(token_est(m["content"]) for m in messages)
        return {
            "messages": messages,
            "hits": used_hits,
            "prompt_tokens": prompt_tokens,
            "max_prompt_tokens": max_prompt,
            "evidence_budget": ev_budget,
            "generation_headroom": self.ctx_size - prompt_tokens,
        }


class Heartbeat:
    def __init__(
        self,
        ctl_bin: Path,
        interval: float = 60.0,
        touch_fn: Callable[[], None] | None = None,
    ):
        self.ctl_bin = ctl_bin
        self.interval = interval
        self.touch_fn = touch_fn
        self._stop = threading.Event()
        self._thread: threading.Thread | None = None

    def _touch(self) -> None:
        if self.touch_fn is not None:
            try:
                self.touch_fn()
            except Exception:
                pass
            return
        if not self.ctl_bin.exists():
            return
        try:
            subprocess.run(
                [str(self.ctl_bin), "touch"],
                check=False,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                timeout=15,
            )
        except (OSError, subprocess.SubprocessError):
            pass

    def start(self) -> None:
        self._touch()
        self._stop.clear()
        self._thread = threading.Thread(target=self._loop, name="murray-heartbeat", daemon=True)
        self._thread.start()

    def _loop(self) -> None:
        while not self._stop.wait(self.interval):
            self._touch()

    def stop(self) -> None:
        self._stop.set()
        if self._thread is not None:
            self._thread.join(timeout=2)
            self._thread = None


class LLMClient:
    def __init__(self, cfg: Config):
        self.cfg = cfg

    def health_ok(self) -> bool:
        try:
            with urllib.request.urlopen(self.cfg.llm_base + "/health", timeout=3) as resp:
                return 200 <= resp.status < 300
        except (urllib.error.URLError, TimeoutError, OSError):
            return False

    def stream_chat(
        self,
        messages: list[dict[str, str]],
        *,
        think: bool,
        profile: str,
        max_tokens: int,
        cancel_event: threading.Event | None = None,
    ) -> Iterator[str]:
        if cancel_event is not None and cancel_event.is_set():
            return
        enable_thinking = bool(think) and profile == "normal"
        payload = {
            "model": "murray-llm",
            "messages": messages,
            "stream": True,
            "max_tokens": max(128, max_tokens),
            "chat_template_kwargs": {"enable_thinking": enable_thinking},
        }
        data = json.dumps(payload).encode("utf-8")
        parsed = urlparse(self.cfg.llm_base)
        scheme = (parsed.scheme or "http").lower()
        host = parsed.hostname or "127.0.0.1"
        port = parsed.port or (443 if scheme == "https" else 80)
        path = (parsed.path.rstrip("/") + "/v1/chat/completions")
        conn_cls = (
            http.client.HTTPSConnection if scheme == "https" else http.client.HTTPConnection
        )
        lock = threading.Lock()
        done_event = threading.Event()
        conn_box: list[http.client.HTTPConnection | None] = [None]
        sock_box: list[socket.socket | None] = [None]

        def _shutdown_locked() -> None:
            # http.client detaches conn.sock after getresponse() when the
            # server sends Connection: close, so keep the connect-time socket.
            sock = sock_box[0]
            conn = conn_box[0]
            if sock is None and conn is not None:
                sock = getattr(conn, "sock", None)
            if sock is not None:
                try:
                    sock.shutdown(socket.SHUT_RDWR)
                except OSError:
                    pass
                try:
                    sock.close()
                except OSError:
                    pass
            if conn is not None:
                try:
                    conn.close()
                except OSError:
                    pass
            sock_box[0] = None

        def _cancel_watch() -> None:
            while not done_event.wait(0.05):
                if cancel_event is not None and cancel_event.is_set():
                    with lock:
                        _shutdown_locked()
                    return

        watcher: threading.Thread | None = None
        if cancel_event is not None:
            watcher = threading.Thread(
                target=_cancel_watch, name="murray-llm-cancel", daemon=True
            )
            watcher.start()
        conn: http.client.HTTPConnection | None = None
        try:
            conn = conn_cls(host, port, timeout=600)
            conn.connect()
            with lock:
                conn_box[0] = conn
                sock_box[0] = conn.sock
                if cancel_event is not None and cancel_event.is_set():
                    _shutdown_locked()
                    return
            conn.request(
                "POST",
                path,
                body=data,
                headers={"Content-Type": "application/json"},
            )
            resp = conn.getresponse()
            if cancel_event is not None and cancel_event.is_set():
                return
            if resp.status >= 400:
                snippet = resp.read(512).decode("utf-8", errors="replace")
                raise RuntimeError(
                    f"llama-server HTTP {resp.status}: {snippet}".strip()
                )
            while True:
                if cancel_event is not None and cancel_event.is_set():
                    return
                raw = resp.readline()
                if not raw:
                    break
                line = raw.strip()
                if not line:
                    continue
                if not line.startswith(b"data:"):
                    continue
                payload_s = line[5:].strip()
                if payload_s == b"[DONE]":
                    return
                try:
                    obj = json.loads(payload_s.decode("utf-8"))
                except json.JSONDecodeError:
                    continue
                choices = obj.get("choices") or []
                if not choices:
                    continue
                delta = choices[0].get("delta") or {}
                text = delta.get("content") or ""
                if text:
                    yield text
        except (OSError, http.client.HTTPException):
            if cancel_event is not None and cancel_event.is_set():
                return
            raise
        finally:
            done_event.set()
            if watcher is not None:
                watcher.join(timeout=1.0)
            with lock:
                _shutdown_locked()
                conn_box[0] = None


class QuipRotator:
    def __init__(
        self,
        state_file: Path,
        quips: list[str] | None = None,
        fallback_state_file: Path | None = None,
    ):
        self.state_file = Path(state_file)
        self.fallback_state_file = Path(fallback_state_file) if fallback_state_file else None
        self.quips = quips or QUIPS
        self._memory_recent: list[int] = []
        self._lock = threading.RLock()

    def muted(self, args: argparse.Namespace | None = None) -> bool:
        if os.environ.get("MURRAY_SILENT_LORE", "") == "1":
            return True
        if args is None:
            return False
        return bool(
            getattr(args, "quiet_lore", False)
            or getattr(args, "no_quips", False)
            or getattr(args, "concise", False)
            or getattr(args, "json", False)
        )

    def _parse_recent(self, raw: str) -> list[int]:
        recent: list[int] = []
        for part in raw.split(","):
            part = part.strip()
            if part.isdigit():
                recent.append(int(part))
        return recent[-5:]

    def _load_recent(self) -> list[int]:
        for path in (self.state_file, self.fallback_state_file):
            if path is None:
                continue
            try:
                raw = path.read_text(encoding="utf-8").strip()
            except OSError:
                continue
            parsed = self._parse_recent(raw)
            if parsed:
                return parsed
        return list(self._memory_recent)

    def _write_state(self, path: Path, recent: list[int]) -> None:
        path.parent.mkdir(parents=True, exist_ok=True)
        _atomic_write_text(path, ",".join(str(i) for i in recent) + "\n", 0o644)

    def _save_recent(self, recent: list[int]) -> None:
        self._memory_recent = recent[-5:]
        try:
            self._write_state(self.state_file, self._memory_recent)
            return
        except OSError:
            pass
        if self.fallback_state_file is not None:
            try:
                self._write_state(self.fallback_state_file, self._memory_recent)
            except OSError:
                pass

    def next_quip(self, scopes: str) -> str:
        with self._lock:
            recent = self._load_recent()
            n = len(self.quips)
            idx = 0
            for candidate in range(n):
                probe = (recent[-1] + 1 + candidate) % n if recent else candidate
                if probe not in recent[-5:]:
                    idx = probe
                    break
            recent.append(idx)
            self._save_recent(recent[-5:])
            return self.quips[idx].format(scopes=scopes or "all")

    def emit(self, scopes: str, args: argparse.Namespace | None = None) -> str:
        if self.muted(args):
            return ""
        quip = self.next_quip(scopes)
        eprint(quip)
        return quip


@dataclass
class SessionState:
    session_id: str
    history: list[dict[str, str]] = field(default_factory=list)
    last_hits: list[ChunkHit] = field(default_factory=list)
    last_answer: str = ""
    last_question: str = ""
    scopes_label: str = "auto"
    profile: str = "normal"


class SessionStore:
    def __init__(self, sessions_dir: Path):
        self.dir = Path(sessions_dir)
        self._lock = threading.RLock()

    def path_json(self, session_id: str) -> Path:
        safe = re.sub(r"[^A-Za-z0-9._-]", "", session_id)[:64] or "session"
        return self.dir / f"{safe}.json"

    def path_md(self, session_id: str) -> Path:
        safe = re.sub(r"[^A-Za-z0-9._-]", "", session_id)[:64] or "session"
        return self.dir / f"{safe}.md"

    def load(self, session_id: str) -> SessionState:
        path = self.path_json(session_id)
        state = SessionState(session_id=session_id)
        if not path.is_file():
            return state
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError):
            return state
        state.history = list(data.get("history") or [])
        state.last_answer = str(data.get("last_answer") or "")
        state.last_question = str(data.get("last_question") or "")
        state.scopes_label = str(data.get("scopes_label") or "auto")
        state.profile = str(data.get("profile") or "normal")
        return state

    def save(self, state: SessionState) -> None:
        with self._lock:
            self.dir.mkdir(parents=True, exist_ok=True)
            payload = {
                "session_id": state.session_id,
                "history": state.history,
                "last_answer": state.last_answer,
                "last_question": state.last_question,
                "scopes_label": state.scopes_label,
                "profile": state.profile,
                "updated_utc": utc_stamp(),
            }
            jp = self.path_json(state.session_id)
            _atomic_write_text(
                jp, json.dumps(payload, indent=2, ensure_ascii=False) + "\n", 0o644
            )
            lines = [f"# Session {state.session_id}", ""]
            for msg in state.history:
                lines.append(f"## {msg.get('role')}")
                lines.append(msg.get("content") or "")
                lines.append("")
            mp = self.path_md(state.session_id)
            _atomic_write_text(mp, "\n".join(lines), 0o644)


def run_ctl(
    cfg: Config,
    args: list[str],
    timeout: int = 300,
    *,
    capture_output: bool = True,
) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [str(cfg.ctl_bin), *args],
        check=False,
        capture_output=capture_output,
        stdout=None if capture_output else subprocess.DEVNULL,
        stderr=None if capture_output else sys.stderr,
        text=True,
        timeout=timeout,
    )


def refresh_snapshot(cfg: Config) -> None:
    bin_path = cfg.snapshot_bin
    if not bin_path.exists():
        eprint(f"murray-ask: snapshot binary missing: {bin_path}")
        return
    try:
        subprocess.run(
            [str(bin_path), "--now"],
            check=False,
            timeout=180,
        )
    except (OSError, subprocess.SubprocessError) as exc:
        eprint(f"murray-ask: snapshot refresh failed: {exc}")


def synthesize_handoff_fields(state: SessionState) -> dict[str, Any]:
    facts = []
    if state.last_answer:
        summary = " ".join(state.last_answer.split())[:240]
        facts.append(f"Resumen previo: {summary}")
    for hit in state.last_hits[:4]:
        facts.append(f"{hit.citation} score={hit.score:.4f}")
    if not facts:
        facts = ["Sin respuesta LLM; handoff sintetizado offline desde el estado de sesion."]
    extended = [
        "### Detailed Technical Findings",
        state.last_answer or "(sin respuesta LLM; servidor offline o no invocado)",
        "",
        "### Commands Run / Recommended",
        "- murray-ask --status",
        "- murray-ask --contexts",
        "",
        "### Files, Configs & Manual Citations",
    ]
    for hit in state.last_hits[:12]:
        extended.append(f"- {hit.citation}")
    return {
        "goal": state.last_question or "Continuar diagnostico local",
        "facts": facts[:5],
        "blocker": "None",
        "next_step": "Reanudar con murray-ask --resume short",
        "extended": "\n".join(extended),
    }


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(
        prog="murray-ask",
        description="Option A SSH CLI for the local Murray assistant",
    )
    p.add_argument("question", nargs="*", help="one-shot question")
    p.add_argument("-i", "--interactive", action="store_true")
    p.add_argument("--solo", action="store_true")
    p.add_argument("--normal", action="store_true")
    p.add_argument("--think", action="store_true")
    p.add_argument("--stop", "--sleep", dest="stop", action="store_true")
    p.add_argument("--status", action="store_true")
    p.add_argument("-c", "--context", dest="context", default=None)
    p.add_argument("--contexts", action="store_true")
    p.add_argument("--fresh", action="store_true")
    p.add_argument("--status-date", default=None)
    p.add_argument("--list-handoffs", action="store_true")
    p.add_argument("--show-short", nargs="?", const="last-used", default=None)
    p.add_argument("--resume", default=None)
    p.add_argument("--save-handoff", default=None)
    p.add_argument("--session", default=None)
    p.add_argument("--murray", action="store_true")
    p.add_argument("--concise", "-q", action="store_true")
    p.add_argument("--quiet-lore", action="store_true")
    p.add_argument("--no-quips", action="store_true")
    p.add_argument("--show-sources", action="store_true")
    p.add_argument("--json", action="store_true")
    p.add_argument("--deep", action="store_true")
    p.add_argument("-y", "--yes", action="store_true")
    p.add_argument("--diag", nargs="?", const="summary", default=None)
    p.add_argument("--allow-diag-tools", action="store_true")
    p.add_argument("--demonioeh", choices=["supervised", "unchained"], default=None)
    p.add_argument("--demonioeh-ttl", type=int, default=1800)
    p.add_argument(
        "--demonioeh-sock",
        default=os.environ.get("MURRAY_DEMONIOEH_SOCK", DEFAULT_DEMONIOEH_SOCK),
    )
    return p


def emit_json(payload: dict[str, Any]) -> None:
    sys.stdout.write(json.dumps(payload, ensure_ascii=False) + "\n")


def cmd_status(cfg: Config, retriever: Retriever, store: HandoffStore, json_mode: bool) -> int:
    retriever.discover()
    ctl = {"state": "unknown"}
    if cfg.ctl_bin.exists():
        proc = run_ctl(cfg, ["status", "--json"], timeout=30)
        if proc.returncode == 0 and (proc.stdout or "").strip():
            try:
                ctl = parse_ctl_json_stdout(proc.stdout)
            except json.JSONDecodeError:
                ctl = {"raw": proc.stdout.strip()}
        else:
            proc = run_ctl(cfg, ["status"], timeout=30)
            ctl = {"raw": (proc.stdout or proc.stderr).strip(), "rc": proc.returncode}
    payload = {
        "ok": True,
        "ctl": ctl,
        "bundles": [
            {"file": b.path.name, "bundle_id": b.bundle_id, "scopes": b.scopes, "vectors": b.has_vec}
            for b in retriever.bundles
        ],
        "handoffs": len(store.list_versions()),
        "vector_ready": retriever.vector_ready,
    }
    if json_mode:
        emit_json(payload)
    else:
        print(f"handoffs={payload['handoffs']} vector_ready={payload['vector_ready']}")
        print(json.dumps(ctl, ensure_ascii=False))
        for b in payload["bundles"]:
            print(f"db {b['file']} id={b['bundle_id']} vectors={b['vectors']} scopes={b['scopes']}")
    return 0


def cmd_contexts(retriever: Retriever, json_mode: bool) -> int:
    retriever.discover()
    counts = retriever.scope_counts()
    rows = [{"scope": s, "chunks": counts.get(s, 0)} for s in retriever.available_scopes()]
    if json_mode:
        emit_json({"ok": True, "scopes": rows, "bundles": [b.path.name for b in retriever.bundles]})
    else:
        print("scopes:")
        for row in rows:
            print(f"  {row['scope']:12} {row['chunks']}")
        print("bundles: " + ", ".join(b.path.name for b in retriever.bundles) or "(none)")
    return 0


def resolve_scopes(
    retriever: Retriever, context: str | None, question: str
) -> tuple[list[str] | None, str]:
    if context:
        scopes = retriever.parse_scopes(context)
        label = "all" if scopes is None else ",".join(scopes)
        return scopes, label
    routed = retriever.auto_route(question)
    if routed:
        return routed, ",".join(routed)
    return None, "all"


def retrieve_for_question(
    cfg: Config,
    retriever: Retriever,
    question: str,
    context: str | None,
    status_date: str | None,
) -> tuple[list[ChunkHit], str]:
    if not retriever.bundles:
        retriever.discover()
    scopes, label = resolve_scopes(retriever, context, question)
    extra: list[ChunkHit] = []
    if status_date:
        extra = load_status_sections(
            cfg,
            cfg.status_dir / f"{status_date}.md",
            status_date,
            question,
            800,
        )
    hits = retriever.search(question, scopes, extra_chunks=extra or None)
    if (
        not status_date
        and scopes is not None
        and "status" in scopes
        and not any(h.scope == "status" for h in hits)
    ):
        date = _status_date_from_latest(cfg)
        fallback = load_status_sections(
            cfg, cfg.status_dir / "latest.md", date, question, 900
        )
        if fallback:
            hits = fallback + hits
    return hits, label


def _tool_backup_targets(raw: Any) -> list[str]:
    if not isinstance(raw, list):
        return []
    return [str(item) for item in raw if isinstance(item, str)]


def _confirm_supervised(input_fn: Callable[[str], str] | None) -> bool:
    prompt = "[A]probar / [R]echazar: "
    reader = input_fn
    if reader is None:
        if not sys.stdin.isatty():
            return False
        reader = input
    try:
        answer = str(reader(prompt) or "").strip().upper()
    except (EOFError, KeyboardInterrupt):
        raise
    return answer.startswith("A")


def _run_python_exec_cli(
    call: dict[str, Any],
    *,
    demonioeh_client: DemonioehClient,
    demonioeh_mode: str,
    input_fn: Callable[[str], str] | None,
    progress: bool,
) -> dict[str, Any]:
    slug = str(call.get("slug") or "script")
    code = str(call.get("code") or "")
    summary = str(call.get("summary") or "")
    timeout_sec = call.get("timeout_sec", 60)
    if isinstance(timeout_sec, bool) or not isinstance(timeout_sec, int):
        timeout_sec = 60
    targets = _tool_backup_targets(call.get("backup_targets"))
    if demonioeh_mode == "supervised":
        proposal = demonioeh_client.propose(
            slug,
            code,
            summary=summary,
            backup_targets=targets,
            timeout_sec=int(timeout_sec),
        )
        if progress:
            eprint(
                f"[murray-ask] python proposal {proposal.get('proposal_id')} "
                f"risk={proposal.get('risk')} reasons={proposal.get('reasons')} "
                f"breaker_hits={proposal.get('breaker_hits')}"
            )
            eprint(code)
        if not proposal.get("ok"):
            return proposal
        if _confirm_supervised(input_fn):
            return demonioeh_client.approve(str(proposal.get("proposal_id") or ""))
        return demonioeh_client.reject(
            str(proposal.get("proposal_id") or ""), reason="cli-rejected"
        )
    result = demonioeh_client.run(
        slug,
        code,
        summary=summary,
        backup_targets=targets,
        timeout_sec=int(timeout_sec),
    )
    if progress:
        eprint(
            f"[murray-ask] python run {result.get('run_id')} exit={result.get('exit_code')}"
        )
        if result.get("stdout"):
            eprint(str(result.get("stdout")))
        if result.get("stderr"):
            eprint(str(result.get("stderr")))
    return result


def ask_llm(
    cfg: Config,
    builder: PromptBuilder,
    client: LLMClient,
    *,
    question: str,
    concise: bool,
    think: bool,
    profile: str,
    hits: list[ChunkHit],
    handoff: str,
    history: list[dict[str, str]],
    resume_mode: str,
    stream: bool,
    progress: bool = False,
    diag_client: DiagClient | None = None,
    allow_diag_tools: bool = False,
    diag_context: str = "",
    no_rag: bool = False,
    demonioeh_client: DemonioehClient | None = None,
    demonioeh_mode: str = "off",
    tool_context: str = "",
    input_fn: Callable[[str], str] | None = None,
) -> tuple[str, dict[str, Any]]:
    demonioeh_on = demonioeh_mode in DEMONIOEH_MODES and demonioeh_client is not None
    tools_on = bool(allow_diag_tools or demonioeh_on)
    max_steps = MAX_DEMONIOEH_TOOL_STEPS if demonioeh_on else MAX_DIAG_TOOL_STEPS
    packed = builder.build(
        question=question,
        concise=concise,
        hits=hits,
        handoff=handoff,
        history=history,
        resume_mode=resume_mode,
        no_rag=no_rag,
        diag_tools_enabled=allow_diag_tools,
        diag_context=diag_context,
        demonioeh_mode=demonioeh_mode if demonioeh_on else "off",
        tool_context=tool_context,
    )
    if progress:
        eprint(
            f"[murray-ask] evaluando prompt (~{packed['prompt_tokens']} tok, {len(packed['hits'])} chunks)..."
        )
    heartbeat = Heartbeat(cfg.ctl_bin, interval=60.0)
    heartbeat.start()
    answer = ""
    try:
        steps = 0
        live_diag = diag_context
        live_tools = tool_context
        while True:
            pieces: list[str] = []
            emit_tokens = stream and not tools_on
            for token in client.stream_chat(
                packed["messages"],
                think=think,
                profile=profile,
                max_tokens=max(128, packed["generation_headroom"]),
            ):
                pieces.append(token)
                if emit_tokens:
                    sys.stdout.write(token)
                    sys.stdout.flush()
            answer = "".join(pieces)
            raw_calls = extract_tool_calls(answer) if tools_on else []
            calls = []
            for item in raw_calls:
                tool = item.get("tool")
                if tool == "diag" and allow_diag_tools:
                    calls.append(item)
                elif tool == "python_exec" and demonioeh_on:
                    calls.append(item)
            if not calls or steps >= max_steps:
                break
            call = calls[0]
            if call.get("tool") == "diag" and diag_client is None:
                break
            steps += 1
            if call.get("tool") == "python_exec":
                if progress:
                    eprint(
                        f"[murray-ask] python_exec step {steps}/{max_steps} slug={call.get('slug')}"
                    )
                try:
                    payload = _run_python_exec_cli(
                        call,
                        demonioeh_client=demonioeh_client,  # type: ignore[arg-type]
                        demonioeh_mode=demonioeh_mode,
                        input_fn=input_fn,
                        progress=progress,
                    )
                    live_tools = format_demonioeh_for_prompt(payload)
                except (RuntimeError, ValueError, TypeError, json.JSONDecodeError) as exc:
                    live_tools = json.dumps({"ok": False, "error": str(exc)}, ensure_ascii=True)
            else:
                domain = str(call.get("domain") or "summary")
                service = call.get("service")
                tail = call.get("tail", 40)
                if progress:
                    eprint(f"[murray-ask] diag tool step {steps}/{max_steps} domain={domain}")
                try:
                    payload = diag_client.query(  # type: ignore[union-attr]
                        domain=domain,
                        service=None if service in (None, "") else str(service),
                        tail=int(tail) if not isinstance(tail, bool) else 40,
                        include_stats=bool(call.get("include_stats")),
                    )
                    live_diag = format_diag_for_prompt(payload)
                except (RuntimeError, ValueError, TypeError, json.JSONDecodeError) as exc:
                    live_diag = json.dumps({"ok": False, "error": str(exc)}, ensure_ascii=True)
            packed = builder.build(
                question=question,
                concise=concise,
                hits=hits,
                handoff=handoff,
                history=history,
                resume_mode=resume_mode,
                no_rag=no_rag,
                diag_tools_enabled=allow_diag_tools and steps < max_steps,
                diag_context=live_diag,
                demonioeh_mode=demonioeh_mode if demonioeh_on and steps < max_steps else "off",
                tool_context=live_tools,
            )
        if tools_on:
            answer = strip_tool_tags(answer)
        if stream and tools_on:
            sys.stdout.write(answer)
            sys.stdout.write("\n")
            sys.stdout.flush()
        elif stream:
            sys.stdout.write("\n")
            sys.stdout.flush()
    finally:
        heartbeat.stop()
    return answer, packed


def ensure_profile(cfg: Config, profile: str, json_mode: bool = False) -> None:
    if not cfg.ctl_bin.exists():
        raise RuntimeError(f"murray-llm-ctl missing: {cfg.ctl_bin}")
    if not json_mode:
        eprint(f"[murray-ask] asegurando murray-llm (profile={profile})...")
    proc = run_ctl(
        cfg,
        ["ensure-up", "--profile", profile],
        timeout=420,
        capture_output=json_mode,
    )
    if proc.returncode != 0:
        err = (proc.stderr or proc.stdout or "ensure-up failed").strip()
        raise RuntimeError(err)


def read_ctl_status_fast(cfg: Config) -> dict[str, Any]:
    payload = dict(DEFAULT_STATUS_FAST)
    payload["timing_estimates"] = dict(DEFAULT_TIMING_ESTIMATES)
    if not cfg.ctl_bin.exists():
        return payload
    try:
        proc = run_ctl(cfg, ["status", "--fast", "--json"], timeout=30)
    except (OSError, subprocess.SubprocessError):
        return payload
    if proc.returncode != 0 or not (proc.stdout or "").strip():
        return payload
    try:
        parsed = parse_ctl_json_stdout(proc.stdout)
    except json.JSONDecodeError:
        return payload
    payload.update(parsed)
    estimates = parsed.get("timing_estimates")
    if isinstance(estimates, dict):
        merged = dict(DEFAULT_TIMING_ESTIMATES)
        for key in ("normal", "solo"):
            if isinstance(estimates.get(key), dict):
                merged[key] = {**DEFAULT_TIMING_ESTIMATES[key], **estimates[key]}
        payload["timing_estimates"] = merged
    return payload


class StartupTracker:
    """Unify optional snapshot/KB tasks with ctl --progress-json inner steps."""

    def __init__(
        self,
        profile: str = "normal",
        *,
        fresh_snapshot: bool = False,
        preload_embedder: bool = True,
        timing_estimates: dict[str, Any] | None = None,
        model: str = "",
    ):
        self.profile = "solo" if profile == "solo" else "normal"
        self.model = model
        self.fresh_snapshot = bool(fresh_snapshot)
        self.preload_embedder = bool(preload_embedder)
        estimates = timing_estimates or DEFAULT_TIMING_ESTIMATES
        normal = estimates.get("normal") if isinstance(estimates.get("normal"), dict) else {}
        solo = estimates.get("solo") if isinstance(estimates.get("solo"), dict) else {}
        self._normal_total = int(normal.get("total_sec") or 30)
        self._normal_load = int(normal.get("load_sec") or 22)
        self._solo_total = int(solo.get("total_sec") or 170)
        self._solo_pause = int(solo.get("pause_sec") or 18)
        self._solo_load = int(solo.get("load_sec") or 150)
        self._started = time.monotonic()
        self._elapsed_override: int | None = None
        self.state = "pending"
        self.error = ""
        self.tasks: list[dict[str, Any]] = self._build_tasks()
        self.est_total_sec = self._compute_est_total()

    def _build_tasks(self) -> list[dict[str, Any]]:
        tasks: list[dict[str, Any]] = []
        if self.fresh_snapshot:
            tasks.append(
                {
                    "id": "refresh_snapshot",
                    "label": "Refrescando snapshot del host",
                    "status": "pending",
                    "est_sec": 5,
                }
            )
        tasks.append(
            {
                "id": "check_mem",
                "label": "Comprobando MemAvailable",
                "status": "pending",
                "est_sec": 1,
            }
        )
        if self.profile == "solo":
            tasks.append(
                {
                    "id": "pause_media",
                    "label": "Pausando contenedores de medios",
                    "status": "pending",
                    "est_sec": self._solo_pause,
                }
            )
        tasks.append(
            {
                "id": "start_container",
                "label": "Arrancando murray-llm",
                "status": "pending",
                "est_sec": 3,
            }
        )
        load_sec = self._solo_load if self.profile == "solo" else self._normal_load
        tasks.append(
            {
                "id": "wait_health",
                "label": "Esperando /health 200",
                "status": "pending",
                "est_sec": load_sec,
            }
        )
        if self.preload_embedder:
            tasks.append(
                {
                    "id": "prepare_kb",
                    "label": "Cargando índice KB + embedder híbrido",
                    "status": "pending",
                    "est_sec": 3,
                }
            )
        return tasks

    def _compute_est_total(self) -> int:
        base = self._solo_total if self.profile == "solo" else self._normal_total
        extra = 0
        if self.fresh_snapshot:
            extra += 5
        if self.preload_embedder:
            extra += 3
        return max(0, base + extra)

    def _task(self, task_id: str) -> dict[str, Any] | None:
        for task in self.tasks:
            if task["id"] == task_id:
                return task
        return None

    def _elapsed(self) -> int:
        wall = int(max(0.0, time.monotonic() - self._started))
        if self._elapsed_override is None:
            return wall
        return max(wall, int(self._elapsed_override))

    def remaining_tasks(self) -> int:
        return sum(1 for task in self.tasks if task.get("status") != "done")

    def completed_tasks(self) -> int:
        return sum(1 for task in self.tasks if task.get("status") == "done")

    def current_task(self) -> dict[str, Any] | None:
        for task in self.tasks:
            if task.get("status") == "running":
                return task
        for task in self.tasks:
            if task.get("status") == "error":
                return task
        for task in self.tasks:
            if task.get("status") == "pending":
                return task
        return None

    def mark_task(self, task_id: str, status: str, label: str | None = None) -> None:
        task = self._task(task_id)
        if task is None:
            return
        task["status"] = status
        if label:
            task["label"] = label
        if status == "running" and self.state not in {"error", "ready"}:
            self.state = "running"
        if status == "error":
            self.state = "error"
        if self.remaining_tasks() == 0 and self.state != "error":
            self.state = "ready"

    def _mark_prior_inner_done(self, step_id: str) -> None:
        seen = False
        for task in self.tasks:
            if task["id"] not in INNER_CTL_TASKS:
                continue
            if task["id"] == step_id:
                seen = True
                break
            if task.get("status") != "error":
                task["status"] = "done"
        if not seen:
            return

    def apply_ctl_event(self, obj: dict[str, Any]) -> None:
        if not isinstance(obj, dict):
            return
        event = str(obj.get("event") or "")
        if "elapsed_sec" in obj:
            try:
                self._elapsed_override = int(obj.get("elapsed_sec") or 0)
            except (TypeError, ValueError):
                pass
        if obj.get("profile") in {"normal", "solo"}:
            self.profile = str(obj["profile"])
        if obj.get("model"):
            self.model = str(obj["model"])
        if event == "error":
            self.state = "error"
            self.error = str(obj.get("error") or "ensure-up failed")
            current = None
            for task in self.tasks:
                if task.get("status") == "running":
                    current = task
                    break
            if current is None:
                for task in self.tasks:
                    if task["id"] in INNER_CTL_TASKS and task.get("status") != "done":
                        current = task
                        break
            if current is not None:
                current["status"] = "error"
            return
        if event in {"step", "tick"}:
            step_id = str(obj.get("step_id") or "")
            label = str(obj.get("label") or "") or None
            if step_id:
                self._mark_prior_inner_done(step_id)
                self.mark_task(step_id, "running", label)
            return
        if event == "done":
            for task in self.tasks:
                if task["id"] in INNER_CTL_TASKS and task.get("status") != "error":
                    task["status"] = "done"
            if self.remaining_tasks() == 0 and self.state != "error":
                self.state = "ready"
            elif self.state != "error":
                self.state = "running"

    def snapshot(self) -> dict[str, Any]:
        elapsed = self._elapsed()
        est_total = max(0, int(self.est_total_sec))
        est_remaining = max(0, est_total - elapsed)
        current = self.current_task()
        remaining = self.remaining_tasks()
        completed = self.completed_tasks()
        state = self.state
        if remaining == 0 and state != "error":
            state = "ready"
        overtime = elapsed >= est_total
        if state == "ready":
            est_remaining = 0
            overtime = False
        return {
            "state": state,
            "profile": self.profile,
            "model": self.model,
            "tasks": [dict(task) for task in self.tasks],
            "current_task": dict(current) if current else None,
            "completed_tasks": completed,
            "total_tasks": len(self.tasks),
            "remaining_tasks": remaining,
            "elapsed_sec": elapsed,
            "est_total_sec": est_total,
            "est_remaining_sec": est_remaining,
            "overtime": overtime,
            "error": self.error,
        }


def render_startup_progress(snap: dict[str, Any]) -> str:
    total = int(snap.get("total_tasks") or 0)
    remaining = int(snap.get("remaining_tasks") or 0)
    completed = int(snap.get("completed_tasks") or 0)
    current = snap.get("current_task") or {}
    label = str(current.get("label") or snap.get("state") or "")
    index = min(total, completed + (0 if snap.get("state") == "ready" else 1))
    if total <= 0:
        index = 0
    elapsed = format_mmss(int(snap.get("elapsed_sec") or 0))
    if snap.get("overtime"):
        extra = max(0, int(snap.get("elapsed_sec") or 0) - int(snap.get("est_total_sec") or 0))
        eta = f"tardando más de lo estimado (+{extra}s), siguiendo..."
    else:
        eta = f"aprox ~{format_mmss(int(snap.get('est_remaining_sec') or 0))}"
    return f"[Tarea {index}/{total} | quedan {remaining} | transcurrido {elapsed} | {eta}] {label}"


def emit_startup_progress(tracker: StartupTracker) -> None:
    eprint(render_startup_progress(tracker.snapshot()))


def ensure_profile_with_progress(
    cfg: Config,
    profile: str,
    tracker: StartupTracker,
    *,
    emit_progress: bool = True,
) -> None:
    if not cfg.ctl_bin.exists():
        raise RuntimeError(f"murray-llm-ctl missing: {cfg.ctl_bin}")
    try:
        proc = subprocess.Popen(
            [str(cfg.ctl_bin), "ensure-up", "--profile", profile, "--progress-json"],
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
        )
    except OSError as exc:
        raise RuntimeError(f"ensure-up failed: {exc}") from exc
    assert proc.stdout is not None
    saw_done = False
    try:
        for raw in proc.stdout:
            line = raw.strip()
            if not line:
                continue
            try:
                obj = json.loads(line)
            except json.JSONDecodeError:
                continue
            if not isinstance(obj, dict):
                continue
            tracker.apply_ctl_event(obj)
            if emit_progress:
                emit_startup_progress(tracker)
            if obj.get("event") == "error":
                err = str(obj.get("error") or tracker.error or "ensure-up failed")
                try:
                    proc.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait()
                raise RuntimeError(err)
            if obj.get("event") == "done":
                saw_done = True
        rc = proc.wait(timeout=420)
    except subprocess.TimeoutExpired as exc:
        proc.kill()
        proc.wait()
        raise RuntimeError("ensure-up --progress-json timed out") from exc
    if tracker.state == "error":
        raise RuntimeError(tracker.error or "ensure-up failed")
    if rc != 0:
        raise RuntimeError(tracker.error or f"ensure-up failed rc={rc}")
    if not saw_done:
        raise RuntimeError("ensure-up --progress-json ended without done")


def _solo_pause_warning(status: dict[str, Any]) -> str:
    names = list(SOLO_PAUSE_CANDIDATES)
    keep_portal = status.get("llm_solo_keep_portal", True)
    if keep_portal is False or keep_portal == 0 or keep_portal == "0":
        names.append("scumm-portal")
    return ", ".join(names)


def _profile_eta_sec(status: dict[str, Any], profile: str) -> int:
    estimates = status.get("timing_estimates") or DEFAULT_TIMING_ESTIMATES
    block = estimates.get(profile) if isinstance(estimates, dict) else None
    if isinstance(block, dict) and block.get("total_sec") is not None:
        try:
            return max(0, int(block["total_sec"]))
        except (TypeError, ValueError):
            pass
    return 170 if profile == "solo" else 30


def render_preflight_box(
    *,
    status: dict[str, Any],
    retriever: Retriever,
    store: HandoffStore,
    profile: str,
    context: str | None,
    deep: bool,
    resume: str | None,
    fresh: bool,
    concise: bool,
) -> str:
    model = (
        status.get("llm_model_solo")
        if profile == "solo"
        else status.get("llm_model_normal")
    ) or DEFAULT_STATUS_FAST[
        "llm_model_solo" if profile == "solo" else "llm_model_normal"
    ]
    eta = _profile_eta_sec(status, profile)
    media = "pausa media" if profile == "solo" else "media UP"
    ram = status.get("mem_available_mib", 0)
    counts = retriever.scope_counts()
    scope_bits = [
        f"{scope}:{counts.get(scope, 0)}" for scope in retriever.available_scopes()
    ]
    ctx_label = context.strip() if context else "auto"
    evidence = "deep (2000 tok)" if deep else "standard (1000 tok)"
    handoff_n = len(store.list_versions())
    handoff = resume or "none"
    persona = "concise" if concise else "murray"
    lines = [
        "Murray LLM: APAGADO (0 MB)",
        f"RAM disponible: {ram} MiB",
        f"Perfil/Modelo: {profile} ({model}, {media}, ETA ~{eta}s)",
        f"  alternativa: normal ({status.get('llm_model_normal')}, ~2.7 GiB, media UP, ETA ~{_profile_eta_sec(status, 'normal')}s)",
        f"  alternativa: solo ({status.get('llm_model_solo')}, ~14.0 GiB, pausa media, ETA ~{_profile_eta_sec(status, 'solo')}s)",
        f"Contextos (-c): {ctx_label} | disponibles: {', '.join(scope_bits) or '(ninguno)'}",
        f"Evidencia: {evidence}  |  opciones: standard (1000 tok) vs deep (2000 tok)",
        f"Handoff: {handoff} ({handoff_n} versiones)  |  none / short / full / v000N",
        f"Snapshot fresco (--fresh): {'si' if fresh else 'no'}",
        f"Persona: {persona}",
        "Cambiar: [Enter]=seguir  [m]=modelo  [c]=contextos  [d]=evidencia  [h]=handoff  [f]=fresh  [p]=persona",
    ]
    return "\n".join(lines)


def run_preflight_wizard(
    *,
    status: dict[str, Any],
    retriever: Retriever,
    store: HandoffStore,
    profile: str,
    context: str | None,
    deep: bool,
    resume: str | None,
    fresh: bool,
    concise: bool,
) -> dict[str, Any]:
    choices = {
        "profile": "solo" if profile == "solo" else "normal",
        "context": context,
        "deep": bool(deep),
        "resume": resume,
        "fresh": bool(fresh),
        "concise": bool(concise),
        "declined": False,
    }
    while True:
        eprint(
            render_preflight_box(
                status=status,
                retriever=retriever,
                store=store,
                profile=str(choices["profile"]),
                context=choices["context"] if isinstance(choices["context"], str) else None,
                deep=bool(choices["deep"]),
                resume=choices["resume"] if isinstance(choices["resume"], str) else None,
                fresh=bool(choices["fresh"]),
                concise=bool(choices["concise"]),
            )
        )
        action = prompt_stderr("Opcion [Enter/m/c/d/h/f/p/q]: ").strip().lower()
        if action in {"", "s", "n", "seguir"}:
            break
        if action in {"q", "salir", "cancel"}:
            choices["declined"] = True
            return choices
        if action in {"m", "modelo", "perfil"}:
            raw = prompt_stderr("Perfil [normal/solo]: ").strip().lower()
            if raw in {"solo", "normal"}:
                choices["profile"] = raw
            continue
        if action in {"c", "contextos", "contexto"}:
            raw = prompt_stderr("Contextos (-c) [auto|scope,scope]: ").strip()
            if raw in {"", "auto"}:
                choices["context"] = None
            else:
                try:
                    retriever.parse_scopes(raw)
                except ValueError as exc:
                    eprint(f"murray-ask: {exc}")
                    continue
                choices["context"] = raw
            continue
        if action in {"d", "evidencia", "deep"}:
            raw = prompt_stderr("Evidencia [1000/2000]: ").strip().lower()
            choices["deep"] = raw in {"2000", "deep", "si", "s"}
            continue
        if action in {"h", "handoff"}:
            raw = prompt_stderr("Handoff [none/short/full/v000N]: ").strip()
            choices["resume"] = None if raw in {"", "none"} else raw
            continue
        if action in {"f", "fresh", "snapshot"}:
            raw = prompt_stderr("Snapshot fresco? [s/N]: ").strip().lower()
            choices["fresh"] = raw in {"s", "si", "sí", "y", "yes"}
            continue
        if action in {"p", "persona"}:
            raw = prompt_stderr("Persona [murray/concise]: ").strip().lower()
            if raw in {"murray", "concise"}:
                choices["concise"] = raw == "concise"
            continue
    if choices["profile"] == "solo":
        eprint(
            "AVISO: profile solo pausa media: " + _solo_pause_warning(status)
        )
    model = (
        status.get("llm_model_solo")
        if choices["profile"] == "solo"
        else status.get("llm_model_normal")
    )
    eta = _profile_eta_sec(status, str(choices["profile"]))
    confirm = prompt_stderr(
        f"¿Confirmás levantar Murray ({choices['profile']}: {model}, aprox ~{eta}s)? [s/N]: "
    ).strip().lower()
    if confirm not in {"s", "si", "sí", "y", "yes"}:
        choices["declined"] = True
    return choices


def run_guided_startup(
    cfg: Config,
    retriever: Retriever,
    *,
    profile: str,
    fresh: bool,
    status: dict[str, Any],
    emit_progress: bool = True,
) -> StartupTracker:
    model = (
        str(status.get("llm_model_solo") or "")
        if profile == "solo"
        else str(status.get("llm_model_normal") or "")
    )
    tracker = StartupTracker(
        profile,
        fresh_snapshot=fresh,
        preload_embedder=True,
        timing_estimates=status.get("timing_estimates")
        if isinstance(status.get("timing_estimates"), dict)
        else None,
        model=model,
    )
    if fresh:
        tracker.mark_task("refresh_snapshot", "running")
        if emit_progress:
            emit_startup_progress(tracker)
        refresh_snapshot(cfg)
        retriever.reload_bundles()
        tracker.mark_task("refresh_snapshot", "done")
        if emit_progress:
            emit_startup_progress(tracker)
    ensure_profile_with_progress(
        cfg, profile, tracker, emit_progress=emit_progress
    )
    tracker.mark_task("prepare_kb", "running")
    if emit_progress:
        emit_startup_progress(tracker)
    retriever.discover()
    retriever.preload_embedder()
    tracker.mark_task("prepare_kb", "done")
    if emit_progress:
        emit_startup_progress(tracker)
    return tracker


def save_handoff_now(
    store: HandoffStore,
    slug: str,
    state: SessionState,
    status_date: str,
) -> Path:
    fields = synthesize_handoff_fields(state)
    return store.save(
        slug,
        profile=state.profile,
        scopes=state.scopes_label,
        goal=fields["goal"],
        facts=fields["facts"],
        blocker=fields["blocker"],
        next_step=fields["next_step"],
        extended=fields["extended"],
        session_id=state.session_id,
        status_date=status_date,
    )


def run_repl(
    cfg: Config,
    args: argparse.Namespace,
    retriever: Retriever,
    store: HandoffStore,
    builder: PromptBuilder,
    client: LLMClient,
    quips: QuipRotator,
    sessions: SessionStore,
    state: SessionState,
) -> int:
    resume_spec = args.resume
    last = store.last_used_path()
    if resume_spec is None and (last.exists() or last.is_symlink()) and sys.stdin.isatty():
        versions = store.list_versions()
        print(
            f"{len(versions)} versioned handoffs available: "
            f"{versions[-1].name.split('-')[0] if versions else 'n/a'} (last-used) .. "
            f"{versions[0].name.split('-')[0] if versions else 'n/a'}"
        )
        try:
            path = store.resolve_ref(None)
            short, _ = store.extract_short(path.read_text(encoding="utf-8", errors="replace"))
            print(short)
        except (OSError, FileNotFoundError, ValueError):
            pass
        print("[1] Load last-used (SHORT context)  [2] Load last-used (FULL context)  "
              "[3] List & pick older version  [4] Start clean")
        choice = input("> ").strip() or "4"
        if choice == "1":
            resume_spec = "short"
        elif choice == "2":
            resume_spec = "full"
        elif choice == "3":
            try:
                print(store.format_list())
                pick = input("version (v000N): ").strip()
                if pick.isdigit():
                    pick = f"v{int(pick):04d}"
                mode = input("short|full [short]: ").strip() or "short"
                resume_spec = f"{pick}:{mode}"
            except (ValueError, FileNotFoundError, OSError) as exc:
                eprint(f"murray-ask: {exc}")
                resume_spec = "none"
        else:
            resume_spec = "none"
    handoff = ""
    resume_mode = "short"
    if resume_spec and resume_spec != "none":
        resume_mode = "full" if resume_spec.endswith("full") or resume_spec == "full" else "short"
        try:
            handoff = store.load(resume_spec)
        except (ValueError, FileNotFoundError, OSError) as exc:
            eprint(f"murray-ask: {exc}")
            handoff = ""
            resume_spec = "none"
    context = args.context
    concise = bool(args.concise)
    quiet = bool(args.quiet_lore or args.no_quips)
    print("Murray REPL. /quit para salir. /help no hace falta: /context /contexts /concise /murray /quiet-lore /deep /fresh /handoffs /handoff /sources /sleep /diag /tools /demonioeh")
    last_diag = ""
    allow_diag_tools = bool(getattr(args, "allow_diag_tools", False))
    diag_client = diag_client_from_cfg(cfg, allow_local_fallback=True)
    demonioeh_client = demonioeh_client_from_cfg(
        cfg,
        allow_local_fallback=True,
        exec_sock=getattr(args, "demonioeh_sock", None),
    )
    demonioeh_mode = live_demonioeh_mode(demonioeh_client)
    if (
        getattr(args, "demonioeh", None) in DEMONIOEH_MODES
        and demonioeh_mode != args.demonioeh
    ):
        try:
            armed = demonioeh_client.arm(
                str(args.demonioeh),
                ttl_sec=int(getattr(args, "demonioeh_ttl", 1800) or 1800),
                armed_by="cli",
            )
        except RuntimeError as exc:
            eprint(f"murray-ask: {exc}")
            armed = {"ok": False, "error": str(exc)}
        if armed.get("ok"):
            demonioeh_mode = str(args.demonioeh)
            print(f"Demonioeh armed mode={demonioeh_mode} ttl={armed.get('ttl_sec')}")
        else:
            eprint(f"murray-ask: demonioeh arm failed: {armed.get('error')}")
    while True:
        try:
            line = input("murray> ").strip()
        except (EOFError, KeyboardInterrupt):
            print()
            break
        if not line:
            continue
        if line in {"/quit", "/exit"}:
            if sys.stdin.isatty():
                ans = input("Save handoff before exiting? [y/N] ").strip().lower()
                if ans == "y":
                    path = save_handoff_now(store, "repl-exit", state, args.status_date or "")
                    print(f"saved {path.name}")
            break
        if line == "/sleep":
            try:
                demonioeh_client.disarm(reason="sleep")
            except Exception:
                pass
            if cfg.ctl_bin.exists():
                run_ctl(cfg, ["stop"], timeout=120)
            break
        if line.startswith("/context "):
            new_context = line.split(None, 1)[1]
            try:
                if not retriever.bundles:
                    retriever.discover()
                retriever.parse_scopes(new_context)
            except ValueError as exc:
                eprint(f"murray-ask: {exc}")
                continue
            context = new_context
            ns = argparse.Namespace(
                quiet_lore=quiet, no_quips=False, concise=concise, json=False
            )
            quips.emit(context, ns)
            continue
        if line == "/contexts":
            cmd_contexts(retriever, json_mode=False)
            continue
        if line == "/concise":
            concise = True
            continue
        if line == "/murray":
            concise = False
            continue
        if line == "/quiet-lore":
            quiet = not quiet
            continue
        if line == "/deep":
            if builder.evidence_max == EVIDENCE_MAX_DEEP:
                builder.evidence_max = resolve_evidence_max(deep=False)
                print(f"deep off (evidence_max={builder.evidence_max})")
            else:
                builder.evidence_max = EVIDENCE_MAX_DEEP
                print(f"deep on (evidence_max={builder.evidence_max})")
            continue
        if line == "/fresh":
            refresh_snapshot(cfg)
            retriever.reload_bundles()
            continue
        if line == "/handoffs":
            print(store.format_list())
            continue
        if line.startswith("/handoff"):
            parts = line.split(None, 1)
            raw_slug = parts[1] if len(parts) > 1 else "repl"
            try:
                slug = normalize_repl_slug(raw_slug)
                path = save_handoff_now(store, slug, state, args.status_date or "")
            except (ValueError, FileNotFoundError, OSError) as exc:
                eprint(f"murray-ask: {exc}")
                continue
            print(f"saved {path.name}")
            continue
        if line == "/sources":
            for hit in state.last_hits:
                print(f"{hit.score:.4f} {hit.citation}")
            continue
        if line == "/tools":
            allow_diag_tools = not allow_diag_tools
            print(f"diag tools {'on' if allow_diag_tools else 'off'}")
            continue
        if line == "/demonioeh" or line.startswith("/demonioeh "):
            parts = line.split()
            cmd = parts[1] if len(parts) > 1 else "status"
            try:
                if cmd == "status":
                    payload = demonioeh_client.status()
                    demonioeh_mode = live_demonioeh_mode(demonioeh_client)
                elif cmd == "arm":
                    mode = parts[2] if len(parts) > 2 else ""
                    ttl = int(parts[3]) if len(parts) > 3 else int(getattr(args, "demonioeh_ttl", 1800) or 1800)
                    payload = demonioeh_client.arm(mode, ttl_sec=ttl, armed_by="cli")
                    demonioeh_mode = live_demonioeh_mode(demonioeh_client)
                elif cmd == "disarm":
                    payload = demonioeh_client.disarm(reason="cli")
                    demonioeh_mode = "off"
                elif cmd == "runs":
                    payload = demonioeh_client.runs()
                elif cmd == "rollback":
                    if len(parts) < 3:
                        eprint("murray-ask: /demonioeh rollback <run_id>")
                        continue
                    payload = demonioeh_client.rollback(parts[2])
                else:
                    eprint("murray-ask: /demonioeh status|arm <supervised|unchained> [ttl]|disarm|runs|rollback <run_id>")
                    continue
                print(json.dumps(payload, ensure_ascii=False, indent=2, sort_keys=True))
            except (RuntimeError, ValueError) as exc:
                eprint(f"murray-ask: {exc}")
            continue
        if line == "/diag" or line.startswith("/diag "):
            parts = line.split()
            domain = parts[1] if len(parts) > 1 else "summary"
            service = parts[2] if len(parts) > 2 else None
            try:
                payload = diag_client.query(domain=domain, service=service)
                last_diag = format_diag_for_prompt(payload)
                print(json.dumps(payload, ensure_ascii=False, indent=2, sort_keys=True))
            except (RuntimeError, ValueError) as exc:
                eprint(f"murray-ask: {exc}")
            continue
        question = line
        if args.fresh:
            refresh_snapshot(cfg)
            retriever.reload_bundles()
            args.fresh = False
        try:
            hits, label = retrieve_for_question(
                cfg, retriever, question, context, args.status_date
            )
        except (ValueError, FileNotFoundError, OSError) as exc:
            eprint(f"murray-ask: {exc}")
            continue
        state.scopes_label = label
        ns = argparse.Namespace(
            quiet_lore=quiet, no_quips=False, concise=concise, json=False
        )
        quips.emit(label, ns)
        profile = "solo" if args.solo else "normal"
        state.profile = profile
        try:
            if not client.health_ok():
                ensure_profile(cfg, profile, json_mode=False)
            answer, _packed = ask_llm(
                cfg,
                builder,
                client,
                question=question,
                concise=concise,
                think=bool(args.think),
                profile=profile,
                hits=hits,
                handoff=handoff,
                history=state.history,
                resume_mode=resume_mode,
                stream=True,
                progress=True,
                diag_client=diag_client,
                allow_diag_tools=allow_diag_tools,
                diag_context=last_diag,
                demonioeh_client=demonioeh_client,
                demonioeh_mode=demonioeh_mode,
            )
        except Exception as exc:  # noqa: BLE001
            eprint(f"murray-ask: {exc}")
            continue
        state.last_hits = hits
        state.last_answer = answer
        state.last_question = question
        state.history.append({"role": "user", "content": question})
        state.history.append({"role": "assistant", "content": answer})
        sessions.save(state)
        if args.show_sources:
            for hit in hits[:12]:
                eprint(f"{hit.score:.4f} {hit.citation}")
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    cfg = Config.from_env()
    retriever = Retriever(cfg, json_mode=bool(args.json), lazy_embedder=True)
    store = HandoffStore(cfg.handoffs_dir)
    builder = PromptBuilder(cfg.ctx_size, evidence_max=resolve_evidence_max(deep=bool(args.deep)))
    client = LLMClient(cfg)
    quips = QuipRotator(
        cfg.quip_state, fallback_state_file=cfg.sessions_dir / ".quip-idx"
    )
    sessions = SessionStore(cfg.sessions_dir)
    session_id = args.session or utc_now().strftime("s%Y%m%dT%H%M%SZ")
    state = sessions.load(session_id) if args.session else SessionState(session_id=session_id)
    profile = "solo" if args.solo else "normal"
    state.profile = profile

    def _on_sigint(_sig: int, _frame: Any) -> None:
        raise KeyboardInterrupt

    signal.signal(signal.SIGINT, _on_sigint)

    try:
        if args.status_date:
            validate_status_date(args.status_date)
        if args.stop:
            if cfg.ctl_bin.exists():
                proc = run_ctl(cfg, ["stop"], timeout=180)
                if args.json:
                    emit_json({"ok": proc.returncode == 0, "action": "stop"})
                elif proc.stdout:
                    sys.stdout.write(proc.stdout)
                return proc.returncode
            if args.json:
                emit_json({"ok": False, "error": "murray-llm-ctl missing"})
            return 1
        if args.status:
            return cmd_status(cfg, retriever, store, args.json)
        if args.contexts:
            return cmd_contexts(retriever, args.json)
        if args.list_handoffs:
            versions = store.list_versions()
            if args.json:
                items = []
                for path in versions:
                    text = path.read_text(encoding="utf-8", errors="replace")
                    short, marked = store.extract_short(text)
                    items.append({"file": path.name, "short": short, "marked": marked})
                emit_json({"ok": True, "count": len(versions), "handoffs": items})
            else:
                sys.stdout.write(store.format_list())
            return 0
        if args.show_short is not None:
            path = store.resolve_ref(None if args.show_short == "last-used" else args.show_short)
            text = path.read_text(encoding="utf-8", errors="replace")
            short, marked = store.extract_short(text)
            if not marked and not args.json:
                eprint(
                    f"murray-ask: {path.name} sin marcadores SHORT; fallback {SHORT_FALLBACK_CHARS} chars"
                )
            if args.json:
                emit_json({"ok": True, "file": path.name, "short": short, "marked": marked})
            else:
                sys.stdout.write(short + "\n")
            return 0
        if args.fresh and not args.interactive and not args.question and not args.save_handoff:
            refresh_snapshot(cfg)
            if args.json:
                emit_json({"ok": True, "action": "fresh"})
            return 0

        question = " ".join(args.question).strip()
        tty = is_interactive_tty()
        want_repl = bool(args.interactive)
        diag_client = diag_client_from_cfg(cfg, allow_local_fallback=True)
        demonioeh_client = demonioeh_client_from_cfg(
            cfg,
            allow_local_fallback=True,
            exec_sock=getattr(args, "demonioeh_sock", None),
        )
        demonioeh_mode = live_demonioeh_mode(demonioeh_client)
        if getattr(args, "demonioeh", None) in DEMONIOEH_MODES:
            try:
                armed = demonioeh_client.arm(
                    str(args.demonioeh),
                    ttl_sec=int(getattr(args, "demonioeh_ttl", 1800) or 1800),
                    armed_by="cli",
                )
            except RuntimeError as exc:
                if args.json:
                    emit_json({"ok": False, "error": str(exc)})
                else:
                    eprint(f"murray-ask: {exc}")
                return 2
            if not armed.get("ok"):
                if args.json:
                    emit_json(armed)
                else:
                    eprint(f"murray-ask: demonioeh arm failed: {armed.get('error')}")
                return 2
            demonioeh_mode = str(args.demonioeh)
        diag_context = ""
        if args.diag is not None:
            try:
                payload = diag_client.query(domain=str(args.diag))
            except (RuntimeError, ValueError) as exc:
                if args.json:
                    emit_json({"ok": False, "error": str(exc)})
                else:
                    eprint(f"murray-ask: {exc}")
                return 2
            diag_context = format_diag_for_prompt(payload)
            if not question and not want_repl:
                if args.json:
                    emit_json(payload)
                else:
                    sys.stdout.write(json.dumps(payload, ensure_ascii=False, indent=2, sort_keys=True) + "\n")
                return 0

        if args.resume and not question and not args.save_handoff and not want_repl:
            text = store.load(args.resume)
            if args.json:
                emit_json({"ok": True, "resume": args.resume, "handoff": text})
            else:
                sys.stdout.write(text + ("\n" if not text.endswith("\n") else ""))
            return 0

        if args.save_handoff and not question and not want_repl:
            path = save_handoff_now(store, args.save_handoff, state, args.status_date or "")
            if args.json:
                emit_json({"ok": True, "saved": path.name, "last_used": path.name})
            else:
                print(f"saved {path}")
            return 0

        if not question and not want_repl:
            if tty and not args.json:
                want_repl = True
                args.interactive = True
            else:
                parser.print_help()
                return 2

        health = False
        if tty and not args.json:
            health = client.health_ok()
        guided = (
            tty
            and not bool(getattr(args, "yes", False))
            and not bool(args.json)
            and not health
        )
        woke_guided = False
        if health:
            eprint("Murray LLM: ACTIVO (health=200).")
        elif guided:
            retriever.discover()
            status = read_ctl_status_fast(cfg)
            choices = run_preflight_wizard(
                status=status,
                retriever=retriever,
                store=store,
                profile=profile,
                context=args.context,
                deep=bool(args.deep),
                resume=args.resume,
                fresh=bool(args.fresh),
                concise=bool(args.concise),
            )
            if choices.get("declined"):
                eprint("Murray permanece apagado (0 MB).")
                return 0
            profile = str(choices["profile"])
            args.solo = profile == "solo"
            args.normal = profile == "normal"
            args.context = choices.get("context")
            args.deep = bool(choices.get("deep"))
            args.resume = choices.get("resume") or "none"
            args.fresh = bool(choices.get("fresh"))
            args.concise = bool(choices.get("concise"))
            state.profile = profile
            builder.evidence_max = resolve_evidence_max(deep=bool(args.deep))
            run_guided_startup(
                cfg,
                retriever,
                profile=profile,
                fresh=bool(args.fresh),
                status=status,
                emit_progress=True,
            )
            woke_guided = True
            args.fresh = False
        elif want_repl and not args.json and bool(getattr(args, "yes", False)):
            if cfg.ctl_bin.exists() and not health:
                ensure_profile(cfg, profile, json_mode=False)

        if want_repl:
            return run_repl(
                cfg, args, retriever, store, builder, client, quips, sessions, state
            )

        if args.fresh and not woke_guided:
            refresh_snapshot(cfg)
            retriever.reload_bundles()

        try:
            hits, label = retrieve_for_question(
                cfg, retriever, question, args.context, args.status_date
            )
        except ValueError as exc:
            if args.json:
                emit_json({"ok": False, "error": str(exc)})
            else:
                eprint(f"murray-ask: {exc}")
            return 2
        state.scopes_label = label
        quips.emit(label, args)

        handoff = ""
        resume_mode = "short"
        if args.resume and args.resume != "none":
            resume_mode = (
                "full" if args.resume == "full" or args.resume.endswith(":full") else "short"
            )
            try:
                handoff = store.load(args.resume)
            except (OSError, ValueError, FileNotFoundError) as exc:
                if args.json:
                    emit_json({"ok": False, "error": str(exc)})
                else:
                    eprint(f"murray-ask: {exc}")
                return 2

        answer = ""
        packed: dict[str, Any] = {}
        llm_error = ""
        try:
            if not woke_guided:
                ensure_profile(cfg, profile, json_mode=bool(args.json))
            answer, packed = ask_llm(
                cfg,
                builder,
                client,
                question=question,
                concise=bool(args.concise),
                think=bool(args.think),
                profile=profile,
                hits=hits,
                handoff=handoff,
                history=state.history,
                resume_mode=resume_mode,
                stream=not args.json,
                progress=not args.json,
                diag_client=diag_client,
                allow_diag_tools=bool(args.allow_diag_tools),
                diag_context=diag_context,
                demonioeh_client=demonioeh_client,
                demonioeh_mode=demonioeh_mode,
            )
        except Exception as exc:  # noqa: BLE001
            llm_error = str(exc)
            packed = builder.build(
                question=question,
                concise=bool(args.concise),
                hits=hits,
                handoff=handoff,
                history=state.history,
                resume_mode=resume_mode,
            )
            if args.save_handoff:
                answer = ""
            elif args.json:
                emit_json(
                    {
                        "ok": False,
                        "error": llm_error,
                        "scopes": label,
                        "sources": [
                            {"citation": h.citation, "score": h.score, "scope": h.scope}
                            for h in packed.get("hits", hits)[:20]
                        ],
                    }
                )
                return 1
            else:
                eprint(f"murray-ask: LLM unavailable: {llm_error}")
                return 1

        state.last_hits = hits
        state.last_answer = answer
        state.last_question = question
        if answer:
            state.history.append({"role": "user", "content": question})
            state.history.append({"role": "assistant", "content": answer})
            sessions.save(state)

        saved_name = None
        if args.save_handoff:
            path = save_handoff_now(store, args.save_handoff, state, args.status_date or "")
            saved_name = path.name

        sources = [
            {"citation": h.citation, "score": round(h.score, 6), "scope": h.scope}
            for h in (packed.get("hits") or hits)[:20]
        ]
        if args.show_sources and not args.json:
            for src in sources:
                eprint(f"{src['score']:.4f} {src['citation']}")
        if args.json:
            emit_json(
                {
                    "ok": not llm_error,
                    "answer": answer,
                    "scopes": label,
                    "profile": profile,
                    "sources": sources,
                    "saved_handoff": saved_name,
                    "prompt_tokens": packed.get("prompt_tokens"),
                    "error": llm_error or None,
                }
            )
        elif saved_name:
            eprint(f"saved handoff {saved_name}")
        return 0 if not llm_error else 1
    except KeyboardInterrupt:
        eprint("murray-ask: interrupted")
        return 130
    except ValueError as exc:
        if args.json:
            emit_json({"ok": False, "error": str(exc)})
        else:
            eprint(f"murray-ask: {exc}")
        return 2
    except RuntimeError as exc:
        if args.json:
            emit_json({"ok": False, "error": str(exc)})
        else:
            eprint(f"murray-ask: {exc}")
        return 1
    finally:
        retriever.close()


if __name__ == "__main__":
    sys.exit(main())
