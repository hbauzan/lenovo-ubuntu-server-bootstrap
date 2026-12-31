#!/usr/bin/env python3
"""Deterministic offline unit + integration tests for Phase 5c murray-ask-api."""
from __future__ import annotations

import http.client
import importlib.util
import json
import os
import select
import socket
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
API_PY = REPO_ROOT / "scripts" / "murray-ask-api.py"
ENGINE = REPO_ROOT / "scripts" / "murray-ask.py"
MODULE_07 = REPO_ROOT / "modules" / "07-local-ai.sh"
DEMONIOEH_BROKER = REPO_ROOT / "scripts" / "murray-demonioeh-exec.sh"
DEMONIOEH_ENGINE = REPO_ROOT / "scripts" / "murray-demonioeh.py"


def load_module(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"cannot load {path}")
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


API = load_module("murray_ask_api", API_PY)
MA = API.MA

SCHEMA_SQL = """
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
"""


def write_bundle(path: Path, bundle_id: str, rows: list[tuple[str, str, str, str]]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    if path.exists():
        path.unlink()
    con = sqlite3.connect(str(path))
    con.executescript(SCHEMA_SQL)
    con.execute("INSERT INTO bundle_meta(key, value) VALUES ('schema_version', '1')")
    con.execute("INSERT INTO bundle_meta(key, value) VALUES ('bundle_id', ?)", (bundle_id,))
    docs: dict[tuple[str, str], int] = {}
    chunk_id = 1
    for scope, rel, heading, content in rows:
        key = (scope, rel)
        if key not in docs:
            cur = con.execute(
                """
                INSERT INTO documents(bundle_id, scope, source_name, rel_path, title, source_ref)
                VALUES (?, ?, ?, ?, ?, ?)
                """,
                (bundle_id, scope, rel, rel, rel, rel),
            )
            docs[key] = int(cur.lastrowid)
        citation = (
            f"[kb:{rel}#{heading}]"
            if scope == "fandango3"
            else f"[manual:{scope}/{rel}#{heading}]"
        )
        con.execute(
            """
            INSERT INTO chunks(chunk_id, doc_id, scope, heading_path, chunk_index, token_est, content, citation)
            VALUES (?, ?, ?, ?, 0, ?, ?, ?)
            """,
            (chunk_id, docs[key], scope, heading, max(1, len(content) // 4), content, citation),
        )
        chunk_id += 1
    con.commit()
    con.close()


class UnixHTTPConnection(http.client.HTTPConnection):
    def __init__(self, path: str, timeout: float = 10.0):
        super().__init__("localhost", timeout=timeout)
        self.unix_path = path

    def connect(self) -> None:
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.settimeout(self.timeout)
        sock.connect(self.unix_path)
        self.sock = sock


def http_unix(
    sock_path: str,
    method: str,
    path: str,
    *,
    body: dict | None = None,
    headers: dict[str, str] | None = None,
    timeout: float = 10.0,
    raw_body: bytes | None = None,
) -> tuple[int, dict[str, str], bytes]:
    conn = UnixHTTPConnection(sock_path, timeout=timeout)
    hdrs = {"Host": "localhost", "Connection": "close"}
    payload = raw_body
    if body is not None:
        payload = json.dumps(body).encode("utf-8")
        hdrs["Content-Type"] = "application/json"
    if payload is not None:
        hdrs["Content-Length"] = str(len(payload))
    if headers:
        hdrs.update(headers)
    conn.request(method, path, body=payload, headers=hdrs)
    resp = conn.getresponse()
    data = resp.read()
    info = {k.lower(): v for k, v in resp.getheaders()}
    status = resp.status
    conn.close()
    return status, info, data


def read_sse_unix(
    sock_path: str,
    method: str,
    path: str,
    *,
    body: dict | None = None,
    timeout: float = 15.0,
) -> tuple[int, dict[str, str], list[tuple[str, dict | None]], bytes]:
    conn = UnixHTTPConnection(sock_path, timeout=timeout)
    hdrs = {"Host": "localhost", "Connection": "close"}
    payload = None
    if body is not None:
        payload = json.dumps(body).encode("utf-8")
        hdrs["Content-Type"] = "application/json"
        hdrs["Content-Length"] = str(len(payload))
    conn.request(method, path, body=payload, headers=hdrs)
    resp = conn.getresponse()
    info = {k.lower(): v for k, v in resp.getheaders()}
    raw = b""
    events: list[tuple[str, dict | None]] = []
    deadline = time.monotonic() + timeout
    buf = b""
    while time.monotonic() < deadline:
        chunk = resp.read(256)
        if not chunk:
            break
        raw += chunk
        buf += chunk
        while b"\n\n" in buf:
            block, buf = buf.split(b"\n\n", 1)
            event = "message"
            data_lines: list[str] = []
            comment = False
            for line in block.decode("utf-8", errors="replace").splitlines():
                if line.startswith(":"):
                    comment = True
                    events.append(("keepalive", None))
                elif line.startswith("event:"):
                    event = line.split(":", 1)[1].strip()
                elif line.startswith("data:"):
                    data_lines.append(line.split(":", 1)[1].strip())
            if comment:
                continue
            payload_obj = None
            if data_lines:
                try:
                    payload_obj = json.loads("\n".join(data_lines))
                except json.JSONDecodeError:
                    payload_obj = {"raw": "\n".join(data_lines)}
            events.append((event, payload_obj))
            if event in {"done", "error", "ready"}:
                conn.close()
                return resp.status, info, events, raw
    conn.close()
    return resp.status, info, events, raw


def encode_chunked(payload: bytes, chunk_size: int = 48) -> bytes:
    parts: list[bytes] = []
    for idx in range(0, len(payload), chunk_size):
        piece = payload[idx : idx + chunk_size]
        parts.append(f"{len(piece):x}\r\n".encode("ascii") + piece + b"\r\n")
    parts.append(b"0\r\n\r\n")
    return b"".join(parts)


def http_unix_chunked(
    sock_path: str,
    method: str,
    path: str,
    payload: bytes,
    *,
    timeout: float = 10.0,
    extra_headers: dict[str, str] | None = None,
) -> tuple[int, bytes]:
    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    sock.settimeout(timeout)
    sock.connect(sock_path)
    headers = [
        f"{method} {path} HTTP/1.1",
        "Host: localhost",
        "Content-Type: application/json",
        "Transfer-Encoding: chunked",
        "Connection: close",
    ]
    if extra_headers:
        for key, value in extra_headers.items():
            headers.append(f"{key}: {value}")
    request = ("\r\n".join(headers) + "\r\n\r\n").encode("ascii") + encode_chunked(payload)
    sock.sendall(request)
    raw = b""
    while True:
        chunk = sock.recv(65536)
        if not chunk:
            break
        raw += chunk
    sock.close()
    header, _, body = raw.partition(b"\r\n\r\n")
    status_line = header.split(b"\r\n", 1)[0].decode("ascii", errors="replace")
    status = int(status_line.split()[1])
    return status, body


def read_sse_unix_until_eof(
    sock_path: str,
    method: str,
    path: str,
    *,
    body: dict | None = None,
    timeout: float = 15.0,
) -> tuple[int, dict[str, str], bytes]:
    conn = UnixHTTPConnection(sock_path, timeout=timeout)
    hdrs = {"Host": "localhost", "Connection": "close"}
    payload = None
    if body is not None:
        payload = json.dumps(body).encode("utf-8")
        hdrs["Content-Type"] = "application/json"
        hdrs["Content-Length"] = str(len(payload))
    conn.request(method, path, body=payload, headers=hdrs)
    resp = conn.getresponse()
    info = {k.lower(): v for k, v in resp.getheaders()}
    raw = b""
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        chunk = resp.read(256)
        if not chunk:
            break
        raw += chunk
    conn.close()
    return resp.status, info, raw


class MockLLM:
    def __init__(self) -> None:
        self.healthy = False
        self.hold = threading.Event()
        self.hold.set()
        self.delay_before_tokens = 0.0
        self.hang_until_disconnect = False
        self.hang_entered = threading.Event()
        self.upstream_disconnect = threading.Event()
        self.tokens = ["Hola", " Murray"]
        self.response_queue: list[list[str]] = []
        self.httpd: ThreadingHTTPServer | None = None
        self.thread: threading.Thread | None = None
        self.port = 0

    def start(self) -> None:
        outer = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, fmt, *args):
                return

            def do_GET(self):  # noqa: N802
                if self.path.startswith("/health"):
                    if outer.healthy:
                        body = b'{"status":"ok"}'
                        self.send_response(200)
                    else:
                        body = b'{"status":"asleep"}'
                        self.send_response(503)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                    return
                self.send_response(404)
                self.end_headers()

            def do_POST(self):  # noqa: N802
                length = int(self.headers.get("Content-Length") or "0")
                if length:
                    self.rfile.read(length)
                if not self.path.startswith("/v1/chat/completions"):
                    self.send_response(404)
                    self.end_headers()
                    return
                outer.hold.wait(timeout=10)
                if outer.delay_before_tokens:
                    time.sleep(outer.delay_before_tokens)
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.end_headers()
                tokens = outer.response_queue.pop(0) if outer.response_queue else outer.tokens
                if outer.hang_until_disconnect:
                    outer.hang_entered.set()
                    try:
                        self.wfile.flush()
                    except OSError:
                        outer.upstream_disconnect.set()
                        return
                    deadline = time.monotonic() + 8.0
                    while time.monotonic() < deadline:
                        try:
                            readable, _, _ = select.select(
                                [self.connection], [], [], 0.1
                            )
                        except (OSError, ValueError):
                            outer.upstream_disconnect.set()
                            return
                        if readable:
                            try:
                                peek = self.connection.recv(1, socket.MSG_PEEK)
                            except OSError:
                                outer.upstream_disconnect.set()
                                return
                            if peek == b"":
                                outer.upstream_disconnect.set()
                                return
                    return
                for tok in tokens:
                    payload = json.dumps({"choices": [{"delta": {"content": tok}}]})
                    self.wfile.write(f"data: {payload}\n\n".encode("utf-8"))
                    self.wfile.flush()
                self.wfile.write(b"data: [DONE]\n\n")
                self.wfile.flush()

        self.httpd = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.httpd.daemon_threads = True
        self.port = int(self.httpd.server_address[1])
        self.thread = threading.Thread(target=self.httpd.serve_forever, daemon=True)
        self.thread.start()

    def stop(self) -> None:
        if self.httpd is not None:
            self.httpd.shutdown()
            self.httpd.server_close()


class MockWake:
    def __init__(self, path: str, llm: MockLLM) -> None:
        self.path = path
        self.llm = llm
        self.commands: list[str] = []
        self.lock = threading.Lock()
        self.empty_touch = False
        self.ensure_delay = 0.05
        self.stop_delay = 0.0
        self.evidence_max = 1000
        self.profile = "stopped"
        self.model = ""
        self._sock: socket.socket | None = None
        self._thread: threading.Thread | None = None
        self._stop = threading.Event()

    def start(self) -> None:
        if os.path.exists(self.path):
            os.unlink(self.path)
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.bind(self.path)
        sock.listen(16)
        sock.settimeout(0.2)
        self._sock = sock
        self._thread = threading.Thread(target=self._loop, daemon=True)
        self._thread.start()

    def stop(self) -> None:
        self._stop.set()
        if self._thread is not None:
            self._thread.join(timeout=2)
        if self._sock is not None:
            try:
                self._sock.close()
            except OSError:
                pass
        try:
            os.unlink(self.path)
        except OSError:
            pass

    def _loop(self) -> None:
        assert self._sock is not None
        while not self._stop.is_set():
            try:
                conn, _addr = self._sock.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            threading.Thread(target=self._handle, args=(conn,), daemon=True).start()

    def _status_payload(self) -> dict:
        healthy = self.llm.healthy
        return {
            "state": "running" if healthy else "exited",
            "health_http": "200" if healthy else "000",
            "profile": self.profile if healthy else "stopped",
            "model": self.model if healthy else "",
            "rss": "skipped",
            "mem_available_mib": 16000,
            "normal_mem_min_mib": 6656,
            "solo_mem_min_mib": 15104,
            "llm_model_normal": "Qwen3-4B-Instruct-2507-Q4_K_M.gguf",
            "llm_model_solo": "Qwen3-30B-A3B-Instruct-2507-Q3_K_M.gguf",
            "llm_mem_normal": "6g",
            "llm_mem_solo": "15872m",
            "llm_solo_keep_portal": True,
            "llm_evidence_max": self.evidence_max,
            "timing_estimates": {
                "normal": {"total_sec": 30, "load_sec": 22},
                "solo": {"total_sec": 170, "pause_sec": 18, "load_sec": 150},
            },
        }

    def _handle(self, conn: socket.socket) -> None:
        try:
            conn.settimeout(5)
            data = b""
            while b"\n" not in data:
                chunk = conn.recv(256)
                if not chunk:
                    break
                data += chunk
            cmd = data.split(b"\n", 1)[0].decode("utf-8", errors="replace").rstrip("\r")
            with self.lock:
                self.commands.append(cmd)
            if cmd == "STATUS_FAST":
                blob = json.dumps(self._status_payload(), indent=2) + "\n"
                conn.sendall(blob.encode("utf-8"))
            elif cmd in {"ENSURE_UP_NORMAL", "ENSURE_UP_SOLO"}:
                profile = "solo" if cmd.endswith("SOLO") else "normal"
                steps = (
                    ["check_mem", "pause_media", "start_container", "wait_health"]
                    if profile == "solo"
                    else ["check_mem", "start_container", "wait_health"]
                )
                total = len(steps)
                for idx, step in enumerate(steps, start=1):
                    event = {
                        "event": "step",
                        "profile": profile,
                        "step_index": idx,
                        "total_steps": total,
                        "remaining_steps": total - idx,
                        "step_id": step,
                        "label": step,
                        "elapsed_sec": idx,
                        "est_total_sec": 30 if profile == "normal" else 170,
                        "est_remaining_sec": 10,
                        "overtime": False,
                    }
                    conn.sendall((json.dumps(event) + "\n").encode("utf-8"))
                    time.sleep(self.ensure_delay)
                self.llm.healthy = True
                self.profile = profile
                self.model = (
                    "Qwen3-30B-A3B-Instruct-2507-Q3_K_M.gguf"
                    if profile == "solo"
                    else "Qwen3-4B-Instruct-2507-Q4_K_M.gguf"
                )
                done = {
                    "event": "done",
                    "ok": True,
                    "profile": profile,
                    "model": self.model,
                    "already_running": False,
                    "elapsed_sec": 2,
                    "remaining_steps": 0,
                    "est_remaining_sec": 0,
                }
                conn.sendall((json.dumps(done) + "\n").encode("utf-8"))
            elif cmd == "TOUCH":
                if not self.empty_touch:
                    conn.sendall(b'{"ok":true,"action":"touch"}\n')
            elif cmd == "STOP":
                if self.stop_delay:
                    time.sleep(self.stop_delay)
                self.llm.healthy = False
                self.profile = "stopped"
                self.model = ""
                conn.sendall(b'{"ok":true,"action":"stop"}\n')
            elif cmd == "REFRESH_SNAPSHOT":
                conn.sendall(b'{"ok":true,"action":"refresh_snapshot","rc":0}\n')
            else:
                conn.sendall(b'{"ok":false,"error":"forbidden_command"}\n')
        except OSError:
            pass
        finally:
            try:
                conn.close()
            except OSError:
                pass


class MockDiag:
    def __init__(self, path: str) -> None:
        self.path = path
        self.requests: list[dict] = []
        self._stop = threading.Event()
        self._sock: socket.socket | None = None
        self.thread: threading.Thread | None = None

    def start(self) -> None:
        if os.path.exists(self.path):
            os.unlink(self.path)
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.bind(self.path)
        sock.listen(8)
        sock.settimeout(0.2)
        self._sock = sock
        self.thread = threading.Thread(target=self._serve, daemon=True)
        self.thread.start()

    def _serve(self) -> None:
        assert self._sock is not None
        while not self._stop.is_set():
            try:
                conn, _addr = self._sock.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            try:
                raw = b""
                while b"\n" not in raw:
                    chunk = conn.recv(1024)
                    if not chunk:
                        break
                    raw += chunk
                line = raw.decode("utf-8", errors="replace").strip()
                payload = json.loads(line) if line else {}
                self.requests.append(payload)
                body = {
                    "ok": True,
                    "domain": payload.get("domain") or "summary",
                    "service": payload.get("service"),
                    "issues": [],
                    "warnings": [],
                    "summary": {"source": "mock-diag"},
                }
                conn.sendall((json.dumps(body) + "\n").encode("utf-8"))
            except OSError:
                pass
            finally:
                try:
                    conn.close()
                except OSError:
                    pass

    def stop(self) -> None:
        self._stop.set()
        if self._sock is not None:
            try:
                self._sock.close()
            except OSError:
                pass
        if self.thread is not None:
            self.thread.join(timeout=2)
        if os.path.exists(self.path):
            try:
                os.unlink(self.path)
            except OSError:
                pass


class MockDemonioeh:
    def __init__(self, path: str) -> None:
        self.path = path
        self.requests: list[dict] = []
        self.enabled = True
        self.armed = False
        self.mode = "off"
        self.ttl = 0
        self.pending: dict[str, dict] = {}
        self._stop = threading.Event()
        self._sock: socket.socket | None = None
        self.thread: threading.Thread | None = None

    def start(self) -> None:
        if os.path.exists(self.path):
            os.unlink(self.path)
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.bind(self.path)
        sock.listen(8)
        sock.settimeout(0.2)
        self._sock = sock
        self.thread = threading.Thread(target=self._serve, daemon=True)
        self.thread.start()

    def _serve(self) -> None:
        assert self._sock is not None
        while not self._stop.is_set():
            try:
                conn, _addr = self._sock.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            try:
                raw = b""
                while b"\n" not in raw:
                    chunk = conn.recv(4096)
                    if not chunk:
                        break
                    raw += chunk
                line = raw.decode("utf-8", errors="replace").strip()
                payload = json.loads(line) if line else {}
                self.requests.append(payload)
                conn.sendall((json.dumps(self._dispatch(payload)) + "\n").encode("utf-8"))
            except OSError:
                pass
            finally:
                try:
                    conn.close()
                except OSError:
                    pass

    def _dispatch(self, payload: dict) -> dict:
        action = str(payload.get("action") or "")
        if action == "STATUS":
            return {
                "ok": True,
                "enabled": self.enabled,
                "armed": self.armed,
                "mode": self.mode if self.armed else "off",
                "ttl_remaining_sec": self.ttl if self.armed else 0,
            }
        if not self.enabled and action not in {"DISARM"}:
            return {"ok": False, "error": "demonioeh_disabled"}
        if action == "ARM":
            self.armed = True
            self.mode = str(payload.get("mode") or "supervised")
            self.ttl = int(payload.get("ttl_sec") or 1800)
            return {
                "ok": True,
                "armed": True,
                "enabled": True,
                "mode": self.mode,
                "ttl_sec": self.ttl,
            }
        if action == "DISARM":
            self.armed = False
            self.mode = "off"
            self.ttl = 0
            return {"ok": True, "armed": False, "mode": "off"}
        if action == "PROPOSE":
            if not self.armed:
                return {"ok": False, "error": "demonioeh_disarmed"}
            proposal_id = "p-abc123def456"
            proposal = {
                "ok": True,
                "status": "pending_approval",
                "proposal_id": proposal_id,
                "slug": payload.get("slug") or "script",
                "summary": payload.get("summary") or "",
                "risk": "low",
                "reasons": [],
                "breaker_hits": [],
                "backup_targets": payload.get("backup_targets") or [],
                "code": payload.get("code") or "",
            }
            self.pending[proposal_id] = proposal
            return proposal
        if action == "APPROVE":
            proposal_id = str(payload.get("proposal_id") or "")
            if proposal_id not in self.pending:
                return {"ok": False, "error": "proposal_not_found"}
            return {
                "ok": True,
                "status": "executed",
                "proposal_id": proposal_id,
                "run_id": "runabc123",
                "exit_code": 0,
                "stdout": "approved-ok\n",
                "stderr": "",
                "backup_targets": self.pending[proposal_id].get("backup_targets") or [],
            }
        if action == "REJECT":
            proposal_id = str(payload.get("proposal_id") or "")
            if proposal_id not in self.pending:
                return {"ok": False, "error": "proposal_not_found"}
            return {"ok": True, "status": "rejected", "proposal_id": proposal_id}
        if action == "RUN":
            if not self.armed:
                return {"ok": False, "error": "demonioeh_disarmed"}
            return {
                "ok": True,
                "status": "executed",
                "run_id": "runxyz789",
                "slug": payload.get("slug") or "script",
                "exit_code": 0,
                "stdout": "unchained-ok\n",
                "stderr": "",
                "timed_out": False,
            }
        if action == "ROLLBACK":
            return {"ok": True, "run_id": payload.get("run_id"), "restored": []}
        if action == "RUNS":
            return {"ok": True, "runs": [], "pending": []}
        return {"ok": False, "error": "forbidden_request"}

    def stop(self) -> None:
        self._stop.set()
        if self._sock is not None:
            try:
                self._sock.close()
            except OSError:
                pass
        if self.thread is not None:
            self.thread.join(timeout=2)
        if os.path.exists(self.path):
            try:
                os.unlink(self.path)
            except OSError:
                pass


class BrokerSock:
    def __init__(self, path: str, extra_env: dict[str, str]) -> None:
        self.path = path
        self.extra_env = extra_env
        self._stop = threading.Event()
        self._sock: socket.socket | None = None
        self.thread: threading.Thread | None = None

    def start(self) -> None:
        if os.path.exists(self.path):
            os.unlink(self.path)
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.bind(self.path)
        sock.listen(8)
        sock.settimeout(0.2)
        self._sock = sock
        self.thread = threading.Thread(target=self._serve, daemon=True)
        self.thread.start()

    def _serve(self) -> None:
        assert self._sock is not None
        while not self._stop.is_set():
            try:
                conn, _addr = self._sock.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            try:
                raw = b""
                while b"\n" not in raw:
                    chunk = conn.recv(65536)
                    if not chunk:
                        break
                    raw += chunk
                env = os.environ.copy()
                env.update(self.extra_env)
                proc = subprocess.run(
                    ["bash", str(DEMONIOEH_BROKER)],
                    input=raw.decode("utf-8", errors="replace"),
                    capture_output=True,
                    text=True,
                    env=env,
                    check=False,
                    timeout=30,
                )
                raw_out = (proc.stdout or "").strip() or '{"ok":false,"error":"demonioeh_unavailable"}'
                try:
                    parsed = json.loads(raw_out)
                except json.JSONDecodeError:
                    parsed = json.loads(raw_out.splitlines()[-1])
                conn.sendall((json.dumps(parsed, ensure_ascii=True) + "\n").encode("utf-8"))
            except (OSError, subprocess.TimeoutExpired):
                pass
            finally:
                try:
                    conn.close()
                except OSError:
                    pass

    def stop(self) -> None:
        self._stop.set()
        if self._sock is not None:
            try:
                self._sock.close()
            except OSError:
                pass
        if self.thread is not None:
            self.thread.join(timeout=2)
        if os.path.exists(self.path):
            try:
                os.unlink(self.path)
            except OSError:
                pass


class APIFixture:
    def __init__(self) -> None:
        self.tmp = tempfile.TemporaryDirectory(prefix="murray-api-")
        self.root = Path(self.tmp.name)
        self.ai_root = self.root / "ai-kb"
        self.kb_dir = self.root / "kb"
        self.db_dir = self.ai_root / "db"
        self.models_dir = self.ai_root / "models"
        self.status_dir = self.ai_root / "status"
        self.sessions_dir = self.ai_root / "sessions"
        self.handoffs_dir = self.sessions_dir / "handoffs"
        for directory in (
            self.db_dir,
            self.models_dir,
            self.status_dir,
            self.handoffs_dir,
            self.kb_dir,
        ):
            directory.mkdir(parents=True, exist_ok=True)
        (self.kb_dir / "INDEX.md").write_text("# kb\n", encoding="utf-8")
        write_bundle(
            self.db_dir / "local-state.sqlite",
            "local-state",
            [
                (
                    "fandango3",
                    "04-arr-byparr-recyclarr.md",
                    "Prowlarr",
                    "fandango3 Prowlarr uses Byparr for Cloudflare 429 recovery.",
                )
            ],
        )
        write_bundle(
            self.db_dir / "manuals-bundle.sqlite",
            "manuals-core",
            [
                (
                    "arr",
                    "prowlarr.md",
                    "Indexers",
                    "Prowlarr 429 responses need backoff when Cloudflare challenges 1337x.",
                )
            ],
        )
        self.http_sock = str(self.root / "http.sock")
        self.wake_sock = str(self.root / "wake.sock")
        self.diag_sock = str(self.root / "diag.sock")
        self.demonioeh_sock = str(self.root / "exec.sock")
        self.llm = MockLLM()
        self.wake = MockWake(self.wake_sock, self.llm)
        self.diag = MockDiag(self.diag_sock)
        self.demonioeh = MockDemonioeh(self.demonioeh_sock)
        self.state: API.AppState | None = None
        self.server = None
        self.thread: threading.Thread | None = None
        self._old_env: dict[str, str | None] = {}

    def env(self) -> dict[str, str]:
        env = os.environ.copy()
        env.update(
            {
                "AI_ROOT": str(self.ai_root),
                "AI_BIND_ADDR": "127.0.0.1",
                "AI_PORT": str(self.llm.port),
                "LLM_CTX_SIZE": "4096",
                "MURRAY_KB_DIR": str(self.kb_dir),
                "MURRAY_WAKE_SOCK": self.wake_sock,
                "QUIP_STATE_FILE": str(self.sessions_dir / ".quip-idx"),
                "API_IDLE_EXIT_SEC": "120",
                "LLM_EVIDENCE_MAX": "1000",
            }
        )
        return env

    def start_inprocess(self, idle_exit_sec: int = 120, sleep_exit_delay: float = 0.2) -> None:
        self.llm.start()
        self.wake.start()
        self.diag.start()
        self.demonioeh.start()
        for key, value in self.env().items():
            self._old_env[key] = os.environ.get(key)
            os.environ[key] = value
        self.state = API.AppState(
            wake_sock=self.wake_sock,
            idle_exit_sec=idle_exit_sec,
            sleep_exit_delay=sleep_exit_delay,
            diag_sock=self.diag_sock,
            demonioeh_sock=self.demonioeh_sock,
        )
        handler = API.make_handler(self.state)
        server, _owned = API.create_server(
            handler, unix_socket=self.http_sock, listen_tcp=None, systemd=False
        )
        self.server = server
        self.thread = threading.Thread(
            target=API.serve_forever, args=(self.state, server), daemon=True
        )
        self.thread.start()
        deadline = time.monotonic() + 3
        while time.monotonic() < deadline:
            if os.path.exists(self.http_sock):
                try:
                    status, _h, _b = http_unix(self.http_sock, "GET", "/api/ask/health")
                    if status == 200:
                        return
                except OSError:
                    pass
            time.sleep(0.05)
        raise RuntimeError("API unix socket did not become ready")

    def stop(self) -> None:
        if self.state is not None:
            self.state.request_shutdown()
        if self.thread is not None:
            self.thread.join(timeout=3)
        self.wake.stop()
        self.llm.stop()
        self.diag.stop()
        self.demonioeh.stop()
        for key, old in self._old_env.items():
            if old is None:
                os.environ.pop(key, None)
            else:
                os.environ[key] = old
        self.tmp.cleanup()

    def wait_ready(self, timeout: float = 5.0) -> dict:
        deadline = time.monotonic() + timeout
        last = {}
        while time.monotonic() < deadline:
            status, _h, body = http_unix(self.http_sock, "GET", "/api/ask/health")
            last = json.loads(body.decode("utf-8"))
            if status == 200 and last.get("llm_state") == "ready":
                return last
            time.sleep(0.05)
        raise AssertionError(f"LLM did not become ready: {last}")


class MurrayAskAPITests(unittest.TestCase):
    def setUp(self) -> None:
        self.fx = APIFixture()
        self.fx.start_inprocess()

    def tearDown(self) -> None:
        self.fx.stop()

    def test_preflight_and_health_asleep_skip_onnx_and_wake(self) -> None:
        status, _h, body = http_unix(self.fx.http_sock, "GET", "/api/ask/preflight")
        self.assertEqual(status, 200)
        payload = json.loads(body.decode("utf-8"))
        self.assertTrue(payload["ok"])
        self.assertEqual(payload["llm_state"], "asleep")
        self.assertEqual(payload["active_profile"], "stopped")
        self.assertGreaterEqual(len(payload["scopes"]), 1)
        self.assertIn("profiles", payload)
        status, _h, body = http_unix(self.fx.http_sock, "GET", "/api/ask/health")
        self.assertEqual(status, 200)
        health = json.loads(body.decode("utf-8"))
        self.assertEqual(health["llm_state"], "asleep")
        self.assertFalse(health["embedder_loaded"])
        self.assertFalse(health["wake_in_progress"])
        status, _h, body = http_unix(self.fx.http_sock, "GET", "/api/ask/contexts")
        self.assertEqual(status, 200)
        status, _h, body = http_unix(self.fx.http_sock, "GET", "/api/ask/handoffs")
        self.assertEqual(status, 200)
        self.assertNotIn("ENSURE_UP_NORMAL", self.fx.wake.commands)
        self.assertNotIn("ENSURE_UP_SOLO", self.fx.wake.commands)
        self.assertIsNone(self.fx.state.retriever.embedder)

    def test_chat_while_asleep_returns_409_never_wakes(self) -> None:
        status, _h, body = http_unix(
            self.fx.http_sock,
            "POST",
            "/api/ask/chat",
            body={"message": "estado de RAM", "contexts": ["fandango3"]},
        )
        self.assertEqual(status, 409)
        payload = json.loads(body.decode("utf-8"))
        self.assertEqual(payload["error"], "llm_asleep_requires_wake")
        self.assertNotIn("ENSURE_UP_NORMAL", self.fx.wake.commands)
        self.assertFalse(self.fx.llm.healthy)

    def test_wake_sse_progress_until_ready(self) -> None:
        status, _h, body = http_unix(
            self.fx.http_sock,
            "POST",
            "/api/ask/wake",
            body={"profile": "normal", "preload_embedder": False, "mute_quips": True},
        )
        self.assertEqual(status, 202)
        snap = json.loads(body.decode("utf-8"))
        self.assertIn("remaining_tasks", snap)
        self.assertIn("est_remaining_sec", snap)
        code, headers, events, _raw = read_sse_unix(
            self.fx.http_sock, "GET", "/api/ask/wake/events", timeout=8
        )
        self.assertEqual(code, 200)
        self.assertIn("text/event-stream", headers.get("content-type", ""))
        self.assertEqual(headers.get("cache-control"), "no-cache")
        self.assertEqual(headers.get("x-accel-buffering"), "no")
        names = [name for name, _payload in events]
        self.assertIn("progress", names)
        self.assertEqual(names[-1], "ready")
        remaining = [
            payload.get("remaining_tasks")
            for name, payload in events
            if payload and "remaining_tasks" in payload
        ]
        self.assertTrue(remaining)
        self.assertEqual(remaining[-1], 0)
        ready = events[-1][1] or {}
        self.assertEqual(ready.get("est_remaining_sec"), 0)
        self.assertFalse(ready.get("overtime"))
        self.fx.wait_ready()

    def test_solo_wake_unloads_embedder_before_ensure_up(self) -> None:
        order: list[str] = []
        orig = self.fx.state.retriever.unload_embedder

        def wrapped() -> bool:
            order.append("unload")
            return orig()

        self.fx.state.retriever.unload_embedder = wrapped  # type: ignore[method-assign]
        orig_stream = self.fx.state.wake.ensure_up_stream

        def wrapped_stream(profile: str):
            order.append(f"ensure:{profile}")
            yield from orig_stream(profile)

        self.fx.state.wake.ensure_up_stream = wrapped_stream  # type: ignore[method-assign]
        status, _h, body = http_unix(
            self.fx.http_sock,
            "POST",
            "/api/ask/wake",
            body={"profile": "solo", "preload_embedder": False, "mute_quips": True},
        )
        self.assertEqual(status, 202, body)
        self.fx.wait_ready()
        self.assertIn("unload", order)
        self.assertIn("ensure:solo", order)
        self.assertLess(order.index("unload"), order.index("ensure:solo"))
        self.assertIn("ENSURE_UP_SOLO", self.fx.wake.commands)

    def test_chat_streams_sse_touch_and_rejects_concurrent(self) -> None:
        http_unix(
            self.fx.http_sock,
            "POST",
            "/api/ask/wake",
            body={"profile": "normal", "preload_embedder": False, "mute_quips": True},
        )
        self.fx.wait_ready()
        self.fx.llm.hold.clear()
        results: dict[str, tuple] = {}

        def first_chat() -> None:
            results["first"] = read_sse_unix(
                self.fx.http_sock,
                "POST",
                "/api/ask/chat",
                body={
                    "message": "Prowlarr 429 Byparr",
                    "contexts": ["fandango3", "arr"],
                    "session_id": "sess-5c",
                    "mute_quips": False,
                },
                timeout=10,
            )

        thread = threading.Thread(target=first_chat)
        thread.start()
        deadline = time.monotonic() + 3
        saw_busy_window = False
        while time.monotonic() < deadline:
            status, _h, body = http_unix(self.fx.http_sock, "GET", "/api/ask/health")
            health = json.loads(body.decode("utf-8"))
            if health.get("chat_in_progress"):
                saw_busy_window = True
                break
            time.sleep(0.05)
        self.assertTrue(saw_busy_window)
        status, _h, body = http_unix(
            self.fx.http_sock,
            "POST",
            "/api/ask/chat",
            body={"message": "segunda", "session_id": "sess-5c-b"},
        )
        self.assertEqual(status, 409)
        busy = json.loads(body.decode("utf-8"))
        self.assertEqual(busy["error"], "busy")
        self.fx.llm.hold.set()
        thread.join(timeout=8)
        code, headers, events, _raw = results["first"]
        self.assertEqual(code, 200)
        self.assertIn("text/event-stream", headers.get("content-type", ""))
        names = [name for name, _p in events]
        for needed in ("quip", "status", "sources", "token", "done"):
            self.assertIn(needed, names)
        self.assertIn("TOUCH", self.fx.wake.commands)
        session_path = self.fx.sessions_dir / "sess-5c.json"
        self.assertTrue(session_path.is_file())

    def test_handoff_save_writes_version_and_last_used_symlink(self) -> None:
        http_unix(
            self.fx.http_sock,
            "POST",
            "/api/ask/wake",
            body={"profile": "normal", "preload_embedder": False, "mute_quips": True},
        )
        self.fx.wait_ready()
        read_sse_unix(
            self.fx.http_sock,
            "POST",
            "/api/ask/chat",
            body={
                "message": "Prowlarr 429",
                "contexts": ["fandango3"],
                "session_id": "sess-handoff",
                "mute_quips": True,
                "persona": "concise",
            },
        )
        status, _h, body = http_unix(
            self.fx.http_sock,
            "POST",
            "/api/ask/handoffs/save",
            body={"session_id": "sess-handoff", "slug": "phase-5c"},
        )
        self.assertEqual(status, 200, body)
        payload = json.loads(body.decode("utf-8"))
        self.assertEqual(payload["version"], "v0001")
        dest = self.fx.handoffs_dir / payload["filename"]
        self.assertTrue(dest.is_file())
        last = self.fx.handoffs_dir / "last-used.md"
        self.assertTrue(last.is_symlink())
        self.assertEqual(os.readlink(last), payload["filename"])

    def test_sleep_rejects_busy_then_unloads_stops_and_exits(self) -> None:
        http_unix(
            self.fx.http_sock,
            "POST",
            "/api/ask/wake",
            body={"profile": "normal", "preload_embedder": False, "mute_quips": True},
        )
        self.fx.wait_ready()
        self.fx.llm.hold.clear()

        def hold_chat() -> None:
            read_sse_unix(
                self.fx.http_sock,
                "POST",
                "/api/ask/chat",
                body={"message": "hold", "session_id": "hold", "mute_quips": True},
                timeout=8,
            )

        thread = threading.Thread(target=hold_chat)
        thread.start()
        deadline = time.monotonic() + 3
        while time.monotonic() < deadline:
            _s, _h, body = http_unix(self.fx.http_sock, "GET", "/api/ask/health")
            if json.loads(body.decode("utf-8")).get("chat_in_progress"):
                break
            time.sleep(0.05)
        status, _h, body = http_unix(
            self.fx.http_sock, "POST", "/api/ask/sleep", body={}
        )
        self.assertEqual(status, 409)
        self.fx.llm.hold.set()
        thread.join(timeout=8)
        status, _h, body = http_unix(
            self.fx.http_sock, "POST", "/api/ask/sleep", body={}
        )
        self.assertEqual(status, 200, body)
        payload = json.loads(body.decode("utf-8"))
        self.assertTrue(payload["ok"])
        self.assertEqual(payload["llm_state"], "asleep")
        self.assertTrue(payload["api_exiting"])
        self.assertIn("STOP", self.fx.wake.commands)
        self.assertIsNone(self.fx.state.retriever.embedder)
        self.fx.thread.join(timeout=3)
        self.assertFalse(self.fx.thread.is_alive())

    def test_csrf_content_type_and_payload_limits(self) -> None:
        status, _h, body = http_unix(
            self.fx.http_sock,
            "POST",
            "/api/ask/wake",
            body={"profile": "normal"},
            headers={"Origin": "https://evil.example", "Host": "localhost"},
        )
        self.assertEqual(status, 403)
        self.assertEqual(json.loads(body.decode("utf-8"))["error"], "origin_mismatch")
        status, _h, body = http_unix(
            self.fx.http_sock,
            "POST",
            "/api/ask/wake",
            raw_body=b'{"profile":"normal"}',
            headers={"Content-Type": "text/plain", "Host": "localhost"},
        )
        self.assertEqual(status, 415)
        huge = b'{"profile":"normal","pad":"' + (b"a" * 17000) + b'"}'
        status, _h, body = http_unix(
            self.fx.http_sock,
            "POST",
            "/api/ask/wake",
            raw_body=huge,
            headers={"Content-Type": "application/json", "Host": "localhost"},
        )
        self.assertEqual(status, 413)
        status, _h, body = http_unix(
            self.fx.http_sock,
            "POST",
            "/api/ask/wake",
            raw_body=b"{not-json",
            headers={"Content-Type": "application/json", "Host": "localhost"},
        )
        self.assertEqual(status, 400)
        status, _h, _body = http_unix(
            self.fx.http_sock,
            "POST",
            "/api/ask/wake",
            body={"profile": "normal", "preload_embedder": False, "mute_quips": True},
            headers={"Origin": "http://localhost", "Host": "localhost"},
        )
        self.assertEqual(status, 202)

    def test_empty_touch_stdout_is_clean_error(self) -> None:
        client = API.WakeSocketClient(self.fx.wake_sock)
        self.fx.wake.empty_touch = True
        with self.assertRaises(API.WakeError):
            client.touch()

    def test_status_fast_reads_multiline_json_and_caches(self) -> None:
        client = API.WakeSocketClient(self.fx.wake_sock)
        first = client.status_fast()
        self.assertEqual(first["rss"], "skipped")
        count_after_first = self.fx.wake.commands.count("STATUS_FAST")
        second = client.status_fast()
        self.assertEqual(second["health_http"], first["health_http"])
        self.assertEqual(self.fx.wake.commands.count("STATUS_FAST"), count_after_first)
        self.assertNotIn("STATUS", [c for c in self.fx.wake.commands if c == "STATUS"])

    def test_address_string_unix_override(self) -> None:
        handler_cls = API.make_handler(self.fx.state)
        handler = handler_cls.__new__(handler_cls)
        handler.client_address = ""
        self.assertEqual(handler.address_string(), "unix")
        handler.client_address = "/tmp/foo.sock"
        self.assertEqual(handler.address_string(), "unix")

    def test_negative_secret_scan(self) -> None:
        sources = [
            API_PY.read_text(encoding="utf-8"),
            MODULE_07.read_text(encoding="utf-8"),
        ]
        forbidden = [
            "samba.env",
            "media-backup.env",
            "config.xml",
            "/opt/stacks/media/.env",
        ]
        api_src = sources[0]
        for needle in forbidden:
            self.assertNotIn(needle, api_src)
        self.assertNotIn("/var/run/docker.sock", api_src)
        self.assertNotIn("/run/docker.sock", api_src)
        self.assertNotRegex(api_src, r"open\(.*\.env")
        self.assertNotIn("/opt/stacks/media/.env", api_src)
        self.assertNotIn("samba.env", api_src)
        self.assertNotIn("Qwen3-14B-Q4_K_M.gguf", api_src)
        self.assertNotIn("rm -", api_src)

    def test_chunked_post_accepted_and_oversized_rejected(self) -> None:
        payload = json.dumps(
            {
                "profile": "solo",
                "preload_embedder": False,
                "mute_quips": True,
            }
        ).encode("utf-8")
        status, body = http_unix_chunked(
            self.fx.http_sock, "POST", "/api/ask/wake", payload
        )
        self.assertEqual(status, 202, body)
        snap = json.loads(body.decode("utf-8"))
        self.assertEqual(snap.get("profile"), "solo")
        self.fx.wait_ready()
        self.assertIn("ENSURE_UP_SOLO", self.fx.wake.commands)
        huge = b'{"profile":"normal","pad":"' + (b"a" * 17000) + b'"}'
        self.assertGreater(len(huge), 16384)
        status, body = http_unix_chunked(
            self.fx.http_sock, "POST", "/api/ask/wake", huge
        )
        self.assertEqual(status, 413, body)
        self.assertEqual(json.loads(body.decode("utf-8"))["error"], "payload_too_large")

    def test_sleep_toctou_rejects_concurrent_chat_and_wake(self) -> None:
        http_unix(
            self.fx.http_sock,
            "POST",
            "/api/ask/wake",
            body={"profile": "normal", "preload_embedder": False, "mute_quips": True},
        )
        self.fx.wait_ready()
        self.fx.wake.stop_delay = 0.45
        sleep_result: dict[str, tuple] = {}

        def do_sleep() -> None:
            sleep_result["sleep"] = http_unix(
                self.fx.http_sock, "POST", "/api/ask/sleep", body={}, timeout=8
            )

        thread = threading.Thread(target=do_sleep)
        thread.start()
        deadline = time.monotonic() + 3
        saw_sleep = False
        while time.monotonic() < deadline:
            if self.fx.state is not None and self.fx.state.sleep_in_progress:
                saw_sleep = True
                break
            time.sleep(0.01)
        self.assertTrue(saw_sleep)
        status, _h, body = http_unix(
            self.fx.http_sock,
            "POST",
            "/api/ask/chat",
            body={"message": "durante sleep", "mute_quips": True},
        )
        self.assertEqual(status, 409, body)
        busy = json.loads(body.decode("utf-8"))
        self.assertEqual(busy["error"], "busy")
        self.assertTrue(busy.get("sleep_in_progress"))
        status, _h, body = http_unix(
            self.fx.http_sock,
            "POST",
            "/api/ask/wake",
            body={"profile": "normal", "preload_embedder": False, "mute_quips": True},
        )
        self.assertEqual(status, 409, body)
        busy = json.loads(body.decode("utf-8"))
        self.assertEqual(busy["error"], "busy")
        self.assertTrue(busy.get("sleep_in_progress"))
        thread.join(timeout=8)
        sleep_status, _sh, sleep_body = sleep_result["sleep"]
        self.assertEqual(sleep_status, 200, sleep_body)

    def test_already_ready_external_wake_returns_model(self) -> None:
        self.fx.llm.healthy = True
        self.fx.wake.profile = "normal"
        self.fx.wake.model = "Qwen3-4B-Instruct-2507-Q4_K_M.gguf"
        assert self.fx.state is not None
        self.fx.state.wake.invalidate_status()
        self.assertIsNone(self.fx.state.tracker)
        status, _h, body = http_unix(
            self.fx.http_sock,
            "POST",
            "/api/ask/wake",
            body={"profile": "normal", "preload_embedder": False, "mute_quips": True},
        )
        self.assertEqual(status, 200, body)
        snap = json.loads(body.decode("utf-8"))
        self.assertEqual(snap.get("state"), "ready")
        self.assertTrue(str(snap.get("model") or "").strip())
        self.assertEqual(snap.get("model"), "Qwen3-4B-Instruct-2507-Q4_K_M.gguf")
        self.assertNotIn("ENSURE_UP_NORMAL", self.fx.wake.commands)

    def test_llm_evidence_max_parity_with_status_fast(self) -> None:
        http_unix(
            self.fx.http_sock,
            "POST",
            "/api/ask/wake",
            body={"profile": "normal", "preload_embedder": False, "mute_quips": True},
        )
        self.fx.wait_ready()
        self.fx.wake.evidence_max = 600
        assert self.fx.state is not None
        self.fx.state.wake.invalidate_status()
        seen: list[int] = []
        orig = API.MA.PromptBuilder

        class CapturingPromptBuilder(orig):  # type: ignore[valid-type,misc]
            def __init__(self, *args, **kwargs):
                super().__init__(*args, **kwargs)
                seen.append(int(self.evidence_max))

        API.MA.PromptBuilder = CapturingPromptBuilder  # type: ignore[misc]
        try:
            read_sse_unix(
                self.fx.http_sock,
                "POST",
                "/api/ask/chat",
                body={
                    "message": "Prowlarr 429",
                    "contexts": ["fandango3"],
                    "session_id": "sess-evidence",
                    "mute_quips": True,
                    "deep": False,
                },
            )
            self.assertTrue(seen)
            self.assertEqual(seen[-1], 600)
            read_sse_unix(
                self.fx.http_sock,
                "POST",
                "/api/ask/chat",
                body={
                    "message": "Prowlarr 429 deep",
                    "contexts": ["fandango3"],
                    "session_id": "sess-evidence-deep",
                    "mute_quips": True,
                    "deep": True,
                },
            )
            self.assertEqual(seen[-1], 2000)
        finally:
            API.MA.PromptBuilder = orig  # type: ignore[misc]

    def test_sse_keepalive_does_not_corrupt_or_follow_done(self) -> None:
        http_unix(
            self.fx.http_sock,
            "POST",
            "/api/ask/wake",
            body={"profile": "normal", "preload_embedder": False, "mute_quips": True},
        )
        self.fx.wait_ready()
        old_keepalive = API.SSE_KEEPALIVE_SEC
        API.SSE_KEEPALIVE_SEC = 0.05
        self.fx.llm.delay_before_tokens = 0.28
        try:
            status, headers, raw = read_sse_unix_until_eof(
                self.fx.http_sock,
                "POST",
                "/api/ask/chat",
                body={
                    "message": "Prowlarr 429 Byparr",
                    "contexts": ["fandango3"],
                    "session_id": "sess-keepalive",
                    "mute_quips": True,
                },
                timeout=10,
            )
        finally:
            API.SSE_KEEPALIVE_SEC = old_keepalive
            self.fx.llm.delay_before_tokens = 0.0
        self.assertEqual(status, 200)
        self.assertIn("text/event-stream", headers.get("content-type", ""))
        text = raw.decode("utf-8")
        self.assertIn(": keepalive", text)
        done_at = text.find("event: done")
        self.assertGreaterEqual(done_at, 0)
        self.assertNotIn(": keepalive", text[done_at:])
        blocks = [block for block in text.split("\n\n") if block.strip()]
        saw_token = False
        saw_done = False
        for block in blocks:
            lines = block.splitlines()
            if any(line.startswith(":") for line in lines):
                self.assertEqual(lines[0], ": keepalive")
                self.assertEqual(len(lines), 1)
                continue
            event = "message"
            data_lines: list[str] = []
            for line in lines:
                if line.startswith("event:"):
                    event = line.split(":", 1)[1].strip()
                elif line.startswith("data:"):
                    data_lines.append(line.split(":", 1)[1].strip())
            self.assertTrue(data_lines, block)
            payload = json.loads("\n".join(data_lines))
            self.assertIsInstance(payload, dict)
            if event == "token":
                saw_token = True
                self.assertIn("delta", payload)
            if event == "done":
                saw_done = True
        self.assertTrue(saw_token)
        self.assertTrue(saw_done)

    def test_client_disconnect_cancels_upstream_and_releases_busy(self) -> None:
        http_unix(
            self.fx.http_sock,
            "POST",
            "/api/ask/wake",
            body={"profile": "normal", "preload_embedder": False, "mute_quips": True},
        )
        self.fx.wait_ready()
        self.fx.llm.hang_until_disconnect = True
        self.fx.llm.hang_entered.clear()
        self.fx.llm.upstream_disconnect.clear()
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.settimeout(5.0)
        sock.connect(self.fx.http_sock)
        payload = json.dumps(
            {
                "message": "Hola calavera! contate un chiste!",
                "contexts": ["fandango3"],
                "session_id": "sess-cancel",
                "mute_quips": True,
            }
        ).encode("utf-8")
        request = (
            "POST /api/ask/chat HTTP/1.1\r\n"
            "Host: localhost\r\n"
            "Content-Type: application/json\r\n"
            f"Content-Length: {len(payload)}\r\n"
            "Connection: close\r\n"
            "\r\n"
        ).encode("ascii") + payload
        sock.sendall(request)
        raw = b""
        deadline = time.monotonic() + 4.0
        while time.monotonic() < deadline:
            chunk = sock.recv(4096)
            if not chunk:
                break
            raw += chunk
            if b"event: sources" in raw and b'"stage": "prefill"' in raw:
                break
        self.assertIn(b"event: sources", raw)
        self.assertIn(b'"stage": "prefill"', raw)
        self.assertTrue(
            self.fx.llm.hang_entered.wait(2.0),
            "upstream stub did not enter prefill hang",
        )
        sock.close()
        self.assertTrue(
            self.fx.llm.upstream_disconnect.wait(2.0),
            "upstream llama stub did not observe disconnect",
        )
        released = False
        deadline = time.monotonic() + 2.0
        while time.monotonic() < deadline:
            status, _h, body = http_unix(self.fx.http_sock, "GET", "/api/ask/health")
            health = json.loads(body.decode("utf-8"))
            if status == 200 and health.get("chat_in_progress") is False:
                released = True
                break
            time.sleep(0.05)
        self.assertTrue(released, "chat_in_progress stayed true after client disconnect")
        session_path = self.fx.sessions_dir / "sess-cancel.json"
        if session_path.is_file():
            saved = json.loads(session_path.read_text(encoding="utf-8"))
            self.assertFalse(saved.get("history"))
        self.fx.llm.hang_until_disconnect = False
        code, headers, events, _raw = read_sse_unix(
            self.fx.http_sock,
            "POST",
            "/api/ask/chat",
            body={
                "message": "segunda chance",
                "contexts": ["fandango3"],
                "session_id": "sess-cancel-follow",
                "mute_quips": True,
            },
            timeout=8,
        )
        self.assertEqual(code, 200)
        self.assertIn("text/event-stream", headers.get("content-type", ""))
        names = [name for name, _p in events]
        self.assertIn("done", names)
        self.assertNotIn("error", names)

    def test_no_rag_skips_retrieve_and_keeps_rag_path(self) -> None:
        http_unix(
            self.fx.http_sock,
            "POST",
            "/api/ask/wake",
            body={"profile": "normal", "preload_embedder": False, "mute_quips": True},
        )
        self.fx.wait_ready()
        calls: list[int] = []
        orig = API.MA.retrieve_for_question

        def wrapped(*args, **kwargs):
            calls.append(1)
            return orig(*args, **kwargs)

        API.MA.retrieve_for_question = wrapped  # type: ignore[method-assign]
        try:
            for body in (
                {
                    "message": "contate un chiste",
                    "no_rag": True,
                    "contexts": ["all"],
                    "session_id": "sess-norag-flag",
                    "mute_quips": True,
                },
                {
                    "message": "otro chiste",
                    "contexts": ["none"],
                    "session_id": "sess-norag-none",
                    "mute_quips": True,
                },
            ):
                before = len(calls)
                code, headers, events, _raw = read_sse_unix(
                    self.fx.http_sock,
                    "POST",
                    "/api/ask/chat",
                    body=body,
                    timeout=8,
                )
                self.assertEqual(code, 200)
                self.assertIn("text/event-stream", headers.get("content-type", ""))
                self.assertEqual(len(calls), before)
                sources = [payload for name, payload in events if name == "sources"]
                self.assertTrue(sources)
                self.assertEqual(sources[0].get("citations"), [])
                prefills = [
                    payload
                    for name, payload in events
                    if name == "status" and payload and payload.get("stage") == "prefill"
                ]
                self.assertTrue(prefills)
                self.assertEqual(prefills[0].get("chunks"), 0)
                self.assertTrue(prefills[0].get("no_rag"))
                names = [name for name, _p in events]
                self.assertIn("token", names)
                self.assertIn("done", names)
                status, _h, health_raw = http_unix(
                    self.fx.http_sock, "GET", "/api/ask/health"
                )
                self.assertEqual(status, 200)
                health = json.loads(health_raw.decode("utf-8"))
                self.assertFalse(health.get("embedder_loaded"))
            before = len(calls)
            code, _headers, events, _raw = read_sse_unix(
                self.fx.http_sock,
                "POST",
                "/api/ask/chat",
                body={
                    "message": "Prowlarr 429 Byparr",
                    "contexts": ["fandango3"],
                    "session_id": "sess-rag-still",
                    "mute_quips": True,
                },
                timeout=8,
            )
            self.assertEqual(code, 200)
            self.assertGreater(len(calls), before)
            sources = [payload for name, payload in events if name == "sources"]
            self.assertTrue(sources)
            self.assertTrue(sources[0].get("citations"))
        finally:
            API.MA.retrieve_for_question = orig  # type: ignore[method-assign]

    def test_get_diag_ok_invalid_and_unavailable_without_wake(self) -> None:
        before = list(self.fx.wake.commands)
        status, _h, body = http_unix(self.fx.http_sock, "GET", "/api/ask/diag?domain=summary")
        self.assertEqual(status, 200, body)
        payload = json.loads(body.decode("utf-8"))
        self.assertTrue(payload["ok"])
        self.assertEqual(payload["domain"], "summary")
        self.assertEqual(self.fx.wake.commands, before)
        self.assertFalse(self.fx.llm.healthy)

        status, _h, body = http_unix(self.fx.http_sock, "GET", "/api/ask/diag?domain=nope")
        self.assertEqual(status, 400)
        status, _h, body = http_unix(
            self.fx.http_sock, "GET", "/api/ask/diag?domain=arr&service=../bad"
        )
        self.assertEqual(status, 400)

        self.fx.diag.stop()
        status, _h, body = http_unix(self.fx.http_sock, "GET", "/api/ask/diag?domain=summary")
        self.assertEqual(status, 503)
        err = json.loads(body.decode("utf-8"))
        self.assertEqual(err.get("error"), "diag_unavailable")
        self.assertEqual(self.fx.wake.commands, before)
        self.fx.diag.start()

    def test_chat_diag_domain_and_tool_loop_emit_sse_tool_events(self) -> None:
        http_unix(
            self.fx.http_sock,
            "POST",
            "/api/ask/wake",
            body={"profile": "normal", "preload_embedder": False, "mute_quips": True},
        )
        self.fx.wait_ready()
        code, _headers, events, _raw = read_sse_unix(
            self.fx.http_sock,
            "POST",
            "/api/ask/chat",
            body={
                "message": "estado del portal",
                "session_id": "sess-diag-domain",
                "mute_quips": True,
                "diag_domain": "portal",
            },
        )
        self.assertEqual(code, 200)
        tool_events = [payload for name, payload in events if name == "tool"]
        self.assertGreaterEqual(len(tool_events), 2)
        self.assertEqual(tool_events[0].get("phase"), "call")
        self.assertEqual(tool_events[1].get("phase"), "result")
        self.assertTrue(any(req.get("domain") == "portal" for req in self.fx.diag.requests))

        self.fx.llm.response_queue = [
            ['<murray_tool>{"tool":"diag","domain":"os"}</murray_tool>'],
            ["host ok"],
        ]
        code, _headers, events, _raw = read_sse_unix(
            self.fx.http_sock,
            "POST",
            "/api/ask/chat",
            body={
                "message": "revisa cpu",
                "session_id": "sess-diag-tools",
                "mute_quips": True,
                "allow_diag_tools": True,
            },
        )
        self.assertEqual(code, 200)
        phases = [payload.get("phase") for name, payload in events if name == "tool"]
        self.assertIn("call", phases)
        self.assertIn("result", phases)
        tokens = "".join(
            str(payload.get("delta") or "") for name, payload in events if name == "token"
        )
        self.assertIn("host ok", tokens)
        self.assertNotIn("murray_tool", tokens)

        self.fx.llm.response_queue = [
            ['<murray_tool>{"tool":"diag","domain":"net"}</murray_tool>'],
            ['<murray_tool>{"tool":"diag","domain":"net"}</murray_tool>'],
            ['<murray_tool>{"tool":"diag","domain":"net"}</murray_tool>'],
            ['<murray_tool>{"tool":"diag","domain":"net"}</murray_tool>'],
            ["fin"],
        ]
        code, _headers, events, _raw = read_sse_unix(
            self.fx.http_sock,
            "POST",
            "/api/ask/chat",
            body={
                "message": "loop",
                "session_id": "sess-diag-cap",
                "mute_quips": True,
                "allow_diag_tools": True,
            },
        )
        self.assertEqual(code, 200)
        calls = [
            payload
            for name, payload in events
            if name == "tool" and payload.get("phase") == "call"
        ]
        self.assertEqual(len(calls), 3)

    def test_demonioeh_status_degraded_active_and_csrf(self) -> None:
        before = list(self.fx.wake.commands)
        status, _h, body = http_unix(self.fx.http_sock, "GET", "/api/ask/demonioeh/status")
        self.assertEqual(status, 200, body)
        payload = json.loads(body.decode("utf-8"))
        self.assertTrue(payload["ok"])
        self.assertTrue(payload["available"])
        self.assertTrue(payload["enabled"])
        self.assertFalse(payload["armed"])
        self.assertEqual(self.fx.wake.commands, before)
        self.assertFalse(self.fx.llm.healthy)

        status, _h, body = http_unix(
            self.fx.http_sock,
            "POST",
            "/api/ask/demonioeh/arm",
            body={"mode": "supervised", "ttl_sec": 120},
            headers={"Origin": "https://evil.example", "Host": "localhost"},
        )
        self.assertEqual(status, 403)

        status, _h, body = http_unix(
            self.fx.http_sock,
            "POST",
            "/api/ask/demonioeh/arm",
            body={"mode": "nope"},
        )
        self.assertEqual(status, 400)

        self.fx.demonioeh.enabled = False
        status, _h, body = http_unix(
            self.fx.http_sock,
            "POST",
            "/api/ask/demonioeh/arm",
            body={"mode": "supervised"},
        )
        self.assertEqual(status, 403)
        self.assertEqual(json.loads(body.decode("utf-8"))["error"], "demonioeh_disabled")
        self.fx.demonioeh.enabled = True

        self.fx.demonioeh.stop()
        status, _h, body = http_unix(self.fx.http_sock, "GET", "/api/ask/demonioeh/status")
        self.assertEqual(status, 200)
        degraded = json.loads(body.decode("utf-8"))
        self.assertTrue(degraded["ok"])
        self.assertFalse(degraded["available"])
        self.assertEqual(degraded["mode"], "off")
        status, _h, body = http_unix(
            self.fx.http_sock,
            "POST",
            "/api/ask/demonioeh/arm",
            body={"mode": "supervised"},
        )
        self.assertEqual(status, 503)
        self.fx.demonioeh.start()

    def test_demonioeh_arm_disarm_approve_reject_rollback_and_sleep(self) -> None:
        status, _h, body = http_unix(
            self.fx.http_sock,
            "POST",
            "/api/ask/demonioeh/arm",
            body={"mode": "supervised", "ttl_sec": 1800, "armed_by": "test"},
        )
        self.assertEqual(status, 200, body)
        armed = json.loads(body.decode("utf-8"))
        self.assertTrue(armed["armed"])

        status, _h, body = http_unix(
            self.fx.http_sock,
            "POST",
            "/api/ask/demonioeh/approve",
            body={"proposal_id": "p-abc123def456"},
        )
        self.assertEqual(status, 404)

        self.fx.demonioeh.pending["p-abc123def456"] = {
            "proposal_id": "p-abc123def456",
            "backup_targets": [],
        }
        status, _h, body = http_unix(
            self.fx.http_sock,
            "POST",
            "/api/ask/demonioeh/approve",
            body={"proposal_id": "p-abc123def456"},
        )
        self.assertEqual(status, 200, body)
        approved = json.loads(body.decode("utf-8"))
        self.assertEqual(approved["exit_code"], 0)
        self.assertIn("approved-ok", approved["stdout"])

        self.fx.demonioeh.pending["p-abc123def456"] = {"proposal_id": "p-abc123def456"}
        status, _h, body = http_unix(
            self.fx.http_sock,
            "POST",
            "/api/ask/demonioeh/reject",
            body={"proposal_id": "p-abc123def456", "reason": "no"},
        )
        self.assertEqual(status, 200, body)

        status, _h, body = http_unix(
            self.fx.http_sock,
            "POST",
            "/api/ask/demonioeh/rollback",
            body={"run_id": "runabc123"},
        )
        self.assertEqual(status, 200, body)

        status, _h, body = http_unix(
            self.fx.http_sock, "POST", "/api/ask/demonioeh/disarm", body={"reason": "test"}
        )
        self.assertEqual(status, 200, body)

        http_unix(
            self.fx.http_sock,
            "POST",
            "/api/ask/demonioeh/arm",
            body={"mode": "unchained", "ttl_sec": 120},
        )
        status, _h, body = http_unix(self.fx.http_sock, "POST", "/api/ask/sleep", body={})
        self.assertEqual(status, 200, body)
        self.assertTrue(any(req.get("action") == "DISARM" for req in self.fx.demonioeh.requests))
        self.fx.thread.join(timeout=3)

    def test_chat_demonioeh_supervised_and_unchained_sse(self) -> None:
        http_unix(
            self.fx.http_sock,
            "POST",
            "/api/ask/wake",
            body={"profile": "normal", "preload_embedder": False, "mute_quips": True},
        )
        self.fx.wait_ready()
        http_unix(
            self.fx.http_sock,
            "POST",
            "/api/ask/demonioeh/arm",
            body={"mode": "supervised", "ttl_sec": 1800},
        )
        tool = (
            '<murray_tool>{"tool":"python_exec","slug":"hello","summary":"safe",'
            '"code":"print(1)\\n"}</murray_tool>'
        )
        self.fx.llm.response_queue = [[tool]]
        code, _headers, events, _raw = read_sse_unix(
            self.fx.http_sock,
            "POST",
            "/api/ask/chat",
            body={
                "message": "propone script",
                "session_id": "sess-dem-sup",
                "mute_quips": True,
                "allow_demonioeh_tools": True,
            },
        )
        self.assertEqual(code, 200)
        kinds = [payload.get("kind") for name, payload in events if name == "tool"]
        self.assertIn("python_proposal", kinds)
        done = [payload for name, payload in events if name == "done"]
        self.assertTrue(done)
        self.assertEqual(done[0].get("pending_proposal_id"), "p-abc123def456")
        status, _h, body = http_unix(self.fx.http_sock, "GET", "/api/ask/health")
        self.assertFalse(json.loads(body.decode("utf-8")).get("chat_in_progress"))

        http_unix(
            self.fx.http_sock,
            "POST",
            "/api/ask/demonioeh/arm",
            body={"mode": "unchained", "ttl_sec": 1800},
        )
        self.fx.llm.response_queue = [[tool], ["unchained done"]]
        code, _headers, events, _raw = read_sse_unix(
            self.fx.http_sock,
            "POST",
            "/api/ask/chat",
            body={
                "message": "ejecuta",
                "session_id": "sess-dem-un",
                "mute_quips": True,
                "allow_demonioeh_tools": True,
            },
        )
        self.assertEqual(code, 200)
        kinds = [payload.get("kind") for name, payload in events if name == "tool"]
        self.assertIn("python_exec", kinds)
        self.assertIn("python_result", kinds)
        tokens = "".join(
            str(payload.get("delta") or "") for name, payload in events if name == "token"
        )
        self.assertIn("unchained done", tokens)

    def test_approve_nonzero_exit_returns_http_200(self) -> None:
        self.fx.demonioeh.stop()
        run_dir = self.fx.root / "dem-run"
        state_dir = self.fx.root / "dem-state"
        env_file = self.fx.root / "dem.env"
        run_dir.mkdir()
        state_dir.mkdir()
        env_file.write_text("LLM_DEMONIOEH_ENABLED=1\n", encoding="utf-8")
        broker = BrokerSock(
            self.fx.demonioeh_sock,
            {
                "MURRAY_DEMONIOEH_RUN_DIR": str(run_dir),
                "MURRAY_DEMONIOEH_STATE_DIR": str(state_dir),
                "ENV_FILE": str(env_file),
                "MURRAY_DEMONIOEH_BIN": str(DEMONIOEH_ENGINE),
                "MURRAY_DEMONIOEH_PYTHON": sys.executable,
            },
        )
        broker.start()
        try:
            http_unix(
                self.fx.http_sock,
                "POST",
                "/api/ask/wake",
                body={"profile": "normal", "preload_embedder": False, "mute_quips": True},
            )
            self.fx.wait_ready()
            status, _h, body = http_unix(
                self.fx.http_sock,
                "POST",
                "/api/ask/demonioeh/arm",
                body={"mode": "supervised", "ttl_sec": 1800},
            )
            self.assertEqual(status, 200, body)
            code_src = "import sys\nsys.stderr.write('exit-two\\n')\nsys.exit(2)\n"
            tool = (
                '<murray_tool>{"tool":"python_exec","slug":"fail","summary":"nonzero",'
                '"code":' + json.dumps(code_src) + "}</murray_tool>"
            )
            self.fx.llm.response_queue = [[tool]]
            chat_code, _headers, events, _raw = read_sse_unix(
                self.fx.http_sock,
                "POST",
                "/api/ask/chat",
                body={
                    "message": "corre el script que falla",
                    "session_id": "sess-dem-exit2",
                    "mute_quips": True,
                    "allow_demonioeh_tools": True,
                },
            )
            self.assertEqual(chat_code, 200)
            done = [payload for name, payload in events if name == "done"]
            self.assertTrue(done)
            proposal_id = done[0].get("pending_proposal_id")
            self.assertTrue(proposal_id)
            status, _h, body = http_unix(
                self.fx.http_sock,
                "POST",
                "/api/ask/demonioeh/approve",
                body={"proposal_id": proposal_id},
            )
            self.assertEqual(status, 200, body)
            payload = json.loads(body.decode("utf-8"))
            self.assertEqual(payload.get("status"), "executed")
            self.assertIs(payload.get("ok"), False)
            self.assertEqual(payload.get("exit_code"), 2)
            self.assertTrue(payload.get("stderr"))
        finally:
            broker.stop()
            self.fx.demonioeh.start()

    def test_metrics_does_not_touch_demonioeh_sock(self) -> None:
        before = list(self.fx.demonioeh.requests)
        status, _h, body = http_unix(self.fx.http_sock, "GET", "/api/ask/metrics")
        self.assertEqual(status, 200, body)
        self.assertEqual(self.fx.demonioeh.requests, before)
        src = API_PY.read_text(encoding="utf-8")
        start = src.index("def _handle_metrics")
        end = src.index("def _handle_diag")
        handler = src[start:end]
        self.assertNotIn("demonioeh", handler)
        self.assertNotIn("diag", handler)


def _write(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8")


def write_metrics_fixture(root: Path, *, cpu_line: str, cores: int = 4) -> tuple[Path, Path]:
    proc = root / "proc"
    sys_root = root / "sys"
    _write(proc / "stat", cpu_line + "\n" + "\n".join(f"cpu{i} 1 0 1 1 0 0 0 0" for i in range(cores)) + "\n")
    _write(
        proc / "meminfo",
        "\n".join(
            [
                "MemTotal:       18677760 kB",
                "MemFree:         2000000 kB",
                "MemAvailable:   13946880 kB",
                "Buffers:          100000 kB",
                "Cached:          3000000 kB",
                "SwapTotal:       8388608 kB",
                "SwapFree:        8339456 kB",
            ]
        )
        + "\n",
    )
    _write(proc / "self" / "status", "Name:\tpython\nVmRSS:\t  465920 kB\n")
    _write(proc / "loadavg", "2.14 1.45 0.92 1/200 1234\n")
    for idx, core_id in enumerate((0, 0, 1, 1)[:cores]):
        topo = sys_root / "devices" / "system" / "cpu" / f"cpu{idx}" / "topology"
        _write(topo / "physical_package_id", "0\n")
        _write(topo / "core_id", f"{core_id}\n")
    hw = sys_root / "class" / "hwmon" / "hwmon0"
    _write(hw / "name", "coretemp\n")
    _write(hw / "temp1_input", "64000\n")
    _write(hw / "temp1_label", "Package id 0\n")
    _write(hw / "temp2_input", "63000\n")
    _write(hw / "temp2_label", "Core 0\n")
    _write(hw / "temp3_input", "64000\n")
    _write(hw / "temp3_label", "Core 1\n")
    return proc, sys_root


class HostMetricsCollectorTests(unittest.TestCase):
    def test_fixture_cpu_ram_thermal_load(self) -> None:
        with tempfile.TemporaryDirectory(prefix="murray-metrics-") as tmp:
            root = Path(tmp)
            proc, sys_root = write_metrics_fixture(
                root, cpu_line="cpu  100 0 100 800 0 0 0 0 0 0"
            )
            collector = API.HostMetricsCollector(str(proc), str(sys_root))
            _write(
                proc / "stat",
                "cpu  150 0 150 850 50 0 0 0 0 0\n"
                + "\n".join(f"cpu{i} 1 0 1 1 0 0 0 0" for i in range(4))
                + "\n",
            )
            payload = collector.collect()
            cpu = payload["cpu"]
            self.assertEqual(cpu["pct"], 50.0)
            self.assertEqual(cpu["iowait_pct"], 25.0)
            self.assertEqual(cpu["logical_cpus"], 4)
            self.assertEqual(cpu["physical_cores"], 2)
            self.assertEqual(cpu["cores_used"], 2.0)
            ram = payload["ram"]
            self.assertEqual(ram["total_mib"], 18240)
            self.assertEqual(ram["avail_mib"], 13620)
            self.assertEqual(ram["used_mib"], 4620)
            self.assertEqual(ram["pct"], 25.3)
            self.assertEqual(ram["swap_total_mib"], 8192)
            self.assertEqual(ram["swap_used_mib"], 48)
            self.assertEqual(ram["api_rss_mib"], 455)
            thermal = payload["thermal"]
            self.assertEqual(thermal["cpu_temp_c"], 64.0)
            self.assertEqual(thermal["sensors"][0]["label"], "Package id 0")
            self.assertEqual(len(thermal["sensors"]), 3)
            self.assertEqual(payload["load"], {"m1": 2.14, "m5": 1.45, "m15": 0.92})

    def test_memavailable_fallback_and_thermal_zone(self) -> None:
        with tempfile.TemporaryDirectory(prefix="murray-metrics-") as tmp:
            root = Path(tmp)
            proc = root / "proc"
            sys_root = root / "sys"
            _write(proc / "stat", "cpu  10 0 10 80 0 0 0 0\ncpu0 1 0 1 1 0 0 0 0\n")
            _write(
                proc / "meminfo",
                "MemTotal: 2048000 kB\nMemFree: 512000 kB\nBuffers: 128000 kB\nCached: 256000 kB\nSwapTotal: 0 kB\nSwapFree: 0 kB\n",
            )
            zone = sys_root / "class" / "thermal" / "thermal_zone0"
            _write(zone / "type", "x86_pkg_temp\n")
            _write(zone / "temp", "57000\n")
            collector = API.HostMetricsCollector(str(proc), str(sys_root))
            ram = collector.ram_metrics()
            self.assertEqual(ram["total_mib"], 2000)
            self.assertEqual(ram["avail_mib"], 875)
            self.assertEqual(ram["used_mib"], 1125)
            thermal = collector.thermal_metrics()
            self.assertEqual(thermal["cpu_temp_c"], 57.0)
            self.assertEqual(thermal["sensors"][0]["label"], "x86_pkg_temp")

    def test_missing_proc_sys_degrades(self) -> None:
        collector = API.HostMetricsCollector("/no/such/proc", "/no/such/sys")
        payload = collector.collect()
        self.assertIsNone(payload["cpu"]["pct"])
        self.assertIsNone(payload["cpu"]["iowait_pct"])
        self.assertIsNone(payload["cpu"]["cores_used"])
        self.assertGreaterEqual(payload["cpu"]["logical_cpus"], 1)
        self.assertIsNone(payload["ram"]["total_mib"])
        self.assertIsNone(payload["ram"]["api_rss_mib"])
        self.assertEqual(payload["thermal"]["sensors"], [])
        self.assertIsNone(payload["thermal"]["cpu_temp_c"])
        if payload["load"]["m1"] is not None:
            self.assertIsInstance(payload["load"]["m1"], float)

    def test_hwmon_prefers_coretemp_over_acpitz(self) -> None:
        with tempfile.TemporaryDirectory(prefix="murray-metrics-") as tmp:
            root = Path(tmp)
            proc, sys_root = write_metrics_fixture(
                root, cpu_line="cpu  100 0 100 800 0 0 0 0"
            )
            acpitz = sys_root / "class" / "hwmon" / "hwmon1"
            _write(acpitz / "name", "acpitz\n")
            _write(acpitz / "temp1_input", "40000\n")
            _write(acpitz / "temp1_label", "acpitz\n")
            collector = API.HostMetricsCollector(str(proc), str(sys_root))
            thermal = collector.thermal_metrics()
            labels = [row["label"] for row in thermal["sensors"]]
            self.assertIn("Package id 0", labels)
            self.assertNotIn("acpitz", labels)


class MetricsEndpointTests(unittest.TestCase):
    def setUp(self) -> None:
        self.fx = APIFixture()
        self.fx.start_inprocess()
        self.fx.state.metrics_cache_sec = 0.0

    def tearDown(self) -> None:
        self.fx.stop()

    def _metrics(self) -> dict:
        status, _h, body = http_unix(self.fx.http_sock, "GET", "/api/ask/metrics")
        self.assertEqual(status, 200)
        payload = json.loads(body.decode("utf-8"))
        self.assertTrue(payload["ok"])
        for key in (
            "ts",
            "llm_state",
            "profile",
            "chat_in_progress",
            "wake_in_progress",
            "embedder_loaded",
            "cpu",
            "ram",
            "thermal",
            "load",
        ):
            self.assertIn(key, payload)
        for key in ("pct", "iowait_pct", "cores_used", "physical_cores", "logical_cpus"):
            self.assertIn(key, payload["cpu"])
        for key in (
            "used_mib",
            "total_mib",
            "avail_mib",
            "pct",
            "swap_used_mib",
            "swap_total_mib",
            "api_rss_mib",
        ):
            self.assertIn(key, payload["ram"])
        self.assertIn("cpu_temp_c", payload["thermal"])
        self.assertIn("sensors", payload["thermal"])
        for key in ("m1", "m5", "m15"):
            self.assertIn(key, payload["load"])
        return payload

    def test_metrics_asleep_skips_touch_status_fast_and_onnx(self) -> None:
        before = list(self.fx.wake.commands)
        touch_calls = {"n": 0}
        status_calls = {"n": 0}
        orig_touch = self.fx.state.wake.touch
        orig_status = self.fx.state.wake.status_fast

        def wrapped_touch():
            touch_calls["n"] += 1
            return orig_touch()

        def wrapped_status():
            status_calls["n"] += 1
            return orig_status()

        self.fx.state.wake.touch = wrapped_touch  # type: ignore[method-assign]
        self.fx.state.wake.status_fast = wrapped_status  # type: ignore[method-assign]
        payload = self._metrics()
        self.assertEqual(payload["llm_state"], "asleep")
        self.assertEqual(payload["profile"], "stopped")
        self.assertFalse(payload["embedder_loaded"])
        self.assertFalse(payload["chat_in_progress"])
        self.assertEqual(touch_calls["n"], 0)
        self.assertEqual(status_calls["n"], 0)
        self.assertEqual(self.fx.wake.commands, before)
        self.assertNotIn("TOUCH", self.fx.wake.commands[len(before) :])
        self.assertIsNone(self.fx.state.retriever.embedder)
        src = API_PY.read_text(encoding="utf-8")
        start = src.index("def _handle_metrics")
        end = src.index("def _handle_health")
        handler = src[start:end]
        self.assertNotIn("wake.touch", handler)
        self.assertNotIn("status_fast", handler)
        self.assertNotIn("preload_embedder", handler)
        self.assertNotIn("subprocess", handler)

    def test_metrics_ready_and_chat_in_progress(self) -> None:
        http_unix(
            self.fx.http_sock,
            "POST",
            "/api/ask/wake",
            body={"profile": "normal", "preload_embedder": False, "mute_quips": True},
        )
        self.fx.wait_ready()
        payload = self._metrics()
        self.assertEqual(payload["llm_state"], "ready")
        self.assertEqual(payload["profile"], "normal")
        self.assertFalse(payload["embedder_loaded"])
        self.fx.llm.hold.clear()
        results: dict[str, tuple] = {}

        def first_chat() -> None:
            results["first"] = read_sse_unix(
                self.fx.http_sock,
                "POST",
                "/api/ask/chat",
                body={
                    "message": "Prowlarr 429 Byparr",
                    "contexts": ["fandango3"],
                    "session_id": "sess-metrics",
                    "mute_quips": True,
                },
                timeout=10,
            )

        thread = threading.Thread(target=first_chat)
        thread.start()
        deadline = time.monotonic() + 3
        saw_busy = False
        busy_payload = None
        while time.monotonic() < deadline:
            busy_payload = self._metrics()
            if busy_payload.get("chat_in_progress"):
                saw_busy = True
                break
            time.sleep(0.05)
        self.fx.llm.hold.set()
        thread.join(timeout=8)
        self.assertTrue(saw_busy)
        assert busy_payload is not None
        self.assertEqual(busy_payload["llm_state"], "ready")
        self.assertTrue(busy_payload["chat_in_progress"])
        self.assertFalse(busy_payload["embedder_loaded"])

    def test_metrics_cache_does_not_collapse_cpu_delta(self) -> None:
        with tempfile.TemporaryDirectory(prefix="murray-metrics-cache-") as tmp:
            proc, sys_root = write_metrics_fixture(
                Path(tmp), cpu_line="cpu  100 0 100 800 0 0 0 0"
            )
            self.fx.state.metrics = API.HostMetricsCollector(str(proc), str(sys_root))
            self.fx.state.metrics_cache_sec = 2.0
            self.fx.state._metrics_cache = None
            _write(
                proc / "stat",
                "cpu  250 0 150 900 0 0 0 0\n"
                + "\n".join(f"cpu{i} 1 0 1 1 0 0 0 0" for i in range(4))
                + "\n",
            )
            first = self.fx.state.host_metrics()
            self.assertEqual(first["cpu"]["pct"], 66.7)
            _write(
                proc / "stat",
                "cpu  200 0 200 1800 0 0 0 0\n"
                + "\n".join(f"cpu{i} 1 0 1 1 0 0 0 0" for i in range(4))
                + "\n",
            )
            cached = self.fx.state.host_metrics()
            self.assertEqual(cached["cpu"]["pct"], 66.7)
            self.fx.state.metrics_cache_sec = 0.0
            fresh = self.fx.state.host_metrics()
            self.assertEqual(fresh["cpu"]["pct"], 0.0)


class MurrayAskAPIProcessTests(unittest.TestCase):
    def test_idle_auto_exit_when_asleep(self) -> None:
        fx = APIFixture()
        fx.llm.start()
        fx.wake.start()
        env = fx.env()
        proc = subprocess.Popen(
            [
                sys.executable,
                "-B",
                str(API_PY),
                "--unix-socket",
                fx.http_sock,
                "--wake-sock",
                fx.wake_sock,
                "--idle-exit-sec",
                "1",
                "--sleep-exit-delay",
                "0.2",
            ],
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        try:
            deadline = time.monotonic() + 3
            ready = False
            while time.monotonic() < deadline:
                if os.path.exists(fx.http_sock):
                    try:
                        status, _h, _b = http_unix(fx.http_sock, "GET", "/api/ask/health")
                        if status == 200:
                            ready = True
                            break
                    except OSError:
                        pass
                time.sleep(0.05)
            self.assertTrue(ready)
            rc = proc.wait(timeout=6)
            self.assertEqual(rc, 0)
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=2)
            fx.wake.stop()
            fx.llm.stop()
            fx.diag.stop()
            fx.tmp.cleanup()

    def test_sleep_auto_exit_subprocess(self) -> None:
        fx = APIFixture()
        fx.llm.start()
        fx.wake.start()
        env = fx.env()
        proc = subprocess.Popen(
            [
                sys.executable,
                "-B",
                str(API_PY),
                "--unix-socket",
                fx.http_sock,
                "--wake-sock",
                fx.wake_sock,
                "--idle-exit-sec",
                "120",
                "--sleep-exit-delay",
                "0.2",
            ],
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        try:
            deadline = time.monotonic() + 3
            while time.monotonic() < deadline:
                if os.path.exists(fx.http_sock):
                    try:
                        status, _h, _b = http_unix(fx.http_sock, "GET", "/api/ask/health")
                        if status == 200:
                            break
                    except OSError:
                        pass
                time.sleep(0.05)
            status, _h, body = http_unix(
                fx.http_sock,
                "POST",
                "/api/ask/wake",
                body={"profile": "normal", "preload_embedder": False, "mute_quips": True},
            )
            self.assertEqual(status, 202, body)
            ready_deadline = time.monotonic() + 5
            while time.monotonic() < ready_deadline:
                _s, _h, health_body = http_unix(fx.http_sock, "GET", "/api/ask/health")
                if json.loads(health_body.decode("utf-8")).get("llm_state") == "ready":
                    break
                time.sleep(0.05)
            status, _h, body = http_unix(fx.http_sock, "POST", "/api/ask/sleep", body={})
            self.assertEqual(status, 200, body)
            rc = proc.wait(timeout=4)
            self.assertEqual(rc, 0)
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=2)
            fx.wake.stop()
            fx.llm.stop()
            fx.diag.stop()
            fx.tmp.cleanup()


class SDListenFDTests(unittest.TestCase):
    def test_sd_listen_fds_activation_serves_health(self) -> None:
        fx = APIFixture()
        fx.llm.start()
        fx.wake.start()
        listen_path = fx.http_sock
        helper = r"""
import os, socket, sys
listen_path, api_py, wake_sock = sys.argv[1], sys.argv[2], sys.argv[3]
sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
sock.bind(listen_path)
sock.listen(8)
sock.set_inheritable(True)
os.dup2(sock.fileno(), 3)
os.set_inheritable(3, True)
os.environ["LISTEN_PID"] = str(os.getpid())
os.environ["LISTEN_FDS"] = "1"
os.environ["MURRAY_WAKE_SOCK"] = wake_sock
os.execv(sys.executable, [sys.executable, "-B", api_py, "--wake-sock", wake_sock, "--idle-exit-sec", "30"])
"""
        env = fx.env()
        proc = subprocess.Popen(
            [sys.executable, "-B", "-c", helper, listen_path, str(API_PY), fx.wake_sock],
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        try:
            deadline = time.monotonic() + 4
            last_err = None
            body = b""
            status = 0
            while time.monotonic() < deadline:
                try:
                    status, _h, body = http_unix(listen_path, "GET", "/api/ask/health")
                    if status == 200:
                        break
                except OSError as exc:
                    last_err = exc
                time.sleep(0.05)
            self.assertEqual(status, 200, f"health failed last_err={last_err} stderr={proc.stderr.read() if proc.poll() is not None else ''}")
            payload = json.loads(body.decode("utf-8"))
            self.assertEqual(payload["llm_state"], "asleep")
            self.assertFalse(payload["embedder_loaded"])
        finally:
            proc.kill()
            proc.wait(timeout=2)
            fx.wake.stop()
            fx.llm.stop()
            fx.diag.stop()
            fx.tmp.cleanup()


class Module07StaticTests(unittest.TestCase):
    def test_module_07_deploys_api_socket_not_service(self) -> None:
        src = MODULE_07.read_text(encoding="utf-8")
        self.assertIn("murray-ask-api.py", src)
        self.assertIn("ListenStream=/run/murray-llm/api/http.sock", src)
        self.assertIn("Accept=no", src)
        self.assertIn("systemctl enable --now murray-ask-api.socket", src)
        self.assertNotIn("systemctl enable --now murray-ask-api.service", src)
        self.assertNotIn("systemctl start murray-ask-api.service", src)
        self.assertIn("MemoryMax=1G", src)
        self.assertIn("InaccessiblePaths=-/var/run/docker.sock", src)
        self.assertIn("Restart=no", src)

    def test_module_07_installs_diag_and_demonioeh_sockets_only(self) -> None:
        src = MODULE_07.read_text(encoding="utf-8")
        for name in (
            "murray-diag.py",
            "murray-diag-broker.sh",
            "murray-demonioeh.py",
            "murray-demonioeh-exec.sh",
        ):
            self.assertIn(name, src)
        for line in (
            "ListenStream=/run/murray-llm/diag/diag.sock",
            "ListenStream=/run/murray-llm/demonioeh/exec.sock",
            "ExecStart=/usr/local/bin/murray-diag-broker",
            "ExecStart=/usr/local/bin/murray-demonioeh-exec",
            "Environment=ENV_FILE=/opt/stacks/media/.env",
            "LLM_DEMONIOEH_ENABLED",
        ):
            self.assertIn(line, src.splitlines())
        self.assertIn("d /run/murray-llm/diag 0770", src)
        self.assertIn("d /run/murray-llm/demonioeh 0770", src)
        self.assertIn("systemctl enable --now murray-diag.socket", src)
        self.assertIn("systemctl enable --now murray-demonioeh.socket", src)
        self.assertNotRegex(
            src,
            r"systemctl\s+(?:start|restart|enable)\b[^\n]*murray-(?:diag|demonioeh)@?[^\s]*\.service",
        )

    def test_module_07_api_unit_adds_broker_paths_and_keeps_sandbox(self) -> None:
        lines = MODULE_07.read_text(encoding="utf-8").splitlines()
        for line in (
            "Wants=murray-diag.socket murray-demonioeh.socket",
            "Environment=MURRAY_DIAG_SOCK=/run/murray-llm/diag/diag.sock",
            "Environment=MURRAY_DEMONIOEH_SOCK=/run/murray-llm/demonioeh/exec.sock",
            "ReadWritePaths=-${ai_root}/sessions -/run/murray-llm/wake"
            " -/run/murray-llm/diag -/run/murray-llm/demonioeh",
        ):
            self.assertIn(line, lines)
        self.assertEqual(
            [line for line in lines if line.startswith("InaccessiblePaths=")],
            [
                "InaccessiblePaths=-/var/run/docker.sock -/run/docker.sock"
                " -/opt/stacks/media/.env -/opt/stacks/media/config"
                " -/etc/media-backup.env -/srv/media"
            ],
        )


if __name__ == "__main__":
    suite = unittest.defaultTestLoader.loadTestsFromModule(sys.modules[__name__])
    result = unittest.TextTestRunner(verbosity=2).run(suite)
    failed = len(result.failures) + len(result.errors)
    print(f"{result.testsRun - failed} PASS / {failed} FAIL")
    sys.exit(0 if result.wasSuccessful() else 1)
