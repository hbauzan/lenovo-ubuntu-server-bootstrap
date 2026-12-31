#!/usr/bin/env python3
"""Deterministic offline unit + integration tests for Phase 4 murray-ask."""
from __future__ import annotations

import argparse
import importlib.util
import io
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
from unittest import mock

REPO_ROOT = Path(__file__).resolve().parent.parent
ENGINE = REPO_ROOT / "scripts" / "murray-ask.py"
WRAPPER = REPO_ROOT / "scripts" / "murray-ask"


def load_engine():
    spec = importlib.util.spec_from_file_location("murray_ask", ENGINE)
    if spec is None or spec.loader is None:
        raise RuntimeError("cannot load murray-ask.py")
    mod = importlib.util.module_from_spec(spec)
    sys.modules["murray_ask"] = mod
    spec.loader.exec_module(mod)
    return mod


MA = load_engine()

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

INDEX_MD = """# fandango3 KB

| File | Related Manual Scope(s) | Summary / When to Load | Key Triggers |
| :--- | :--- | :--- | :--- |
| `04-arr-byparr-recyclarr.md` | `arr` | Prowlarr 429 | 429, indexer |
| `05-media-jellyfin-plex-samba.md` | `samba` | Samba vfs_fruit | SMB, vfs_fruit |
"""


def write_bundle(path: Path, bundle_id: str, rows: list[tuple[str, str, str, str]]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    if path.exists():
        path.unlink()
    con = sqlite3.connect(str(path))
    con.executescript(SCHEMA_SQL)
    con.execute(
        "INSERT INTO bundle_meta(key, value) VALUES ('schema_version', '1')"
    )
    con.execute(
        "INSERT INTO bundle_meta(key, value) VALUES ('bundle_id', ?)", (bundle_id,)
    )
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
            else f"[status:{Path(rel).stem}#{heading}]"
            if scope == "status"
            else f"[manual:{scope}/{rel}#{heading}]"
        )
        con.execute(
            """
            INSERT INTO chunks(chunk_id, doc_id, scope, heading_path, chunk_index, token_est, content, citation)
            VALUES (?, ?, ?, ?, 0, ?, ?, ?)
            """,
            (
                chunk_id,
                docs[key],
                scope,
                heading,
                MA.token_est(content),
                content,
                citation,
            ),
        )
        chunk_id += 1
    con.commit()
    con.close()


class Fixture:
    def __init__(self) -> None:
        self.tmp = tempfile.TemporaryDirectory(prefix="murray-ask-test-")
        self.root = Path(self.tmp.name)
        self.ai_root = self.root / "ai-kb"
        self.kb_dir = self.root / "kb"
        self.db_dir = self.ai_root / "db"
        self.models_dir = self.ai_root / "models"
        self.status_dir = self.ai_root / "status"
        self.sessions_dir = self.ai_root / "sessions"
        self.handoffs_dir = self.sessions_dir / "handoffs"
        self.quip_state = self.root / "quip-idx"
        for d in (
            self.db_dir,
            self.models_dir,
            self.status_dir,
            self.handoffs_dir,
            self.kb_dir,
        ):
            d.mkdir(parents=True, exist_ok=True)
        (self.kb_dir / "INDEX.md").write_text(INDEX_MD, encoding="utf-8")
        (self.status_dir / "2026-12-29.md").write_text(
            "# Status\n\n## Hardware\nRAM libre 12 GiB. Disco /srv/media 400G.\n",
            encoding="utf-8",
        )
        os.symlink("2026-12-29.md", self.status_dir / "latest.md")
        write_bundle(
            self.db_dir / "manuals-bundle.sqlite",
            "manuals-core",
            [
                (
                    "ubuntu",
                    "netplan/cli.md",
                    "Netplan CLI",
                    "Use netplan apply after editing 50-wifi.yaml on Ubuntu Server.",
                ),
                (
                    "portainer",
                    "portainer/install.md",
                    "Install",
                    "Portainer CE listens on 9443 and manages local Docker environments.",
                ),
                (
                    "samba",
                    "vfs_fruit.8.xml.txt",
                    "vfs_fruit",
                    "vfs_fruit enables Apple SMB fruit extensions including streams_xattr.",
                ),
                (
                    "arr",
                    "prowlarr.md",
                    "Indexers",
                    "Prowlarr 429 responses need backoff when Cloudflare challenges 1337x.",
                ),
            ],
        )
        write_bundle(
            self.db_dir / "local-state.sqlite",
            "local-state",
            [
                (
                    "fandango3",
                    "04-arr-byparr-recyclarr.md",
                    "Prowlarr",
                    "fandango3 Prowlarr uses Byparr for Cloudflare 429 recovery.",
                ),
                (
                    "status",
                    "2026-12-29.md",
                    "Hardware",
                    "Daily snapshot RAM libre 12 GiB disk /srv/media.",
                ),
            ],
        )
        (self.db_dir / "broken.sqlite").write_bytes(b"not a database")
        self.env = {
            "AI_ROOT": str(self.ai_root),
            "AI_BIND_ADDR": "127.0.0.1",
            "AI_PORT": "11435",
            "LLM_CTX_SIZE": "4096",
            "MURRAY_KB_DIR": str(self.kb_dir),
            "MURRAY_CTL_BIN": str(self.root / "missing-ctl"),
            "MURRAY_SNAPSHOT_BIN": str(self.root / "missing-snapshot"),
            "QUIP_STATE_FILE": str(self.quip_state),
            "MURRAY_SILENT_LORE": "",
        }

    def close(self) -> None:
        self.tmp.cleanup()

    def cfg(self):
        with mock.patch.dict(os.environ, self.env, clear=False):
            return MA.Config.from_env()

    def run_cli(self, args: list[str], extra_env: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
        env = os.environ.copy()
        env.update(self.env)
        if extra_env:
            env.update(extra_env)
        return subprocess.run(
            [sys.executable, str(ENGINE), *args],
            check=False,
            capture_output=True,
            text=True,
            env=env,
        )


class MurrayAskTests(unittest.TestCase):
    def setUp(self) -> None:
        self.fx = Fixture()

    def tearDown(self) -> None:
        self.fx.close()

    def test_combinable_scope_filter(self) -> None:
        cfg = self.fx.cfg()
        retriever = MA.Retriever(cfg, json_mode=True)
        retriever.discover()
        scopes = retriever.parse_scopes("ubuntu,portainer")
        hits = retriever.search("netplan portainer docker", scopes)
        self.assertTrue(hits)
        self.assertTrue(all(h.scope in {"ubuntu", "portainer"} for h in hits))
        all_hits = retriever.search("vfs_fruit netplan portainer", None)
        scopes_seen = {h.scope for h in all_hits}
        self.assertTrue({"ubuntu", "portainer", "samba"} & scopes_seen)
        retriever.close()

    def test_invalid_scope_fails_cleanly(self) -> None:
        proc = self.fx.run_cli(["-c", "not-a-scope", "hola"])
        self.assertEqual(proc.returncode, 2)
        self.assertIn("scope desconocido", proc.stderr)
        self.assertIn("--contexts", proc.stderr)

    def test_fts_special_chars_never_raise(self) -> None:
        cfg = self.fx.cfg()
        retriever = MA.Retriever(cfg, json_mode=True)
        retriever.discover()
        nasty = '"vfs_fruit" OR NOT (foo:bar)* NEAR(a b) foo-bar AND samba'
        sanitized = MA.sanitize_fts_query(nasty)
        self.assertNotIn("NOT", sanitized.split())
        self.assertNotIn(":", sanitized)
        hits = retriever.search(nasty, ["samba"])
        self.assertTrue(any("vfs_fruit" in h.content for h in hits))
        retriever.close()

    def test_r2_only_fallback_without_vectors(self) -> None:
        cfg = self.fx.cfg()
        retriever = MA.Retriever(cfg, json_mode=False)
        retriever.discover()
        self.assertFalse(retriever.vector_ready)
        buf = io.StringIO()
        with mock.patch("sys.stderr", buf):
            retriever.emit_fallback_notice()
        notice = buf.getvalue()
        self.assertIn("FTS5 BM25 only", notice)
        hits = retriever.search("vfs_fruit", ["samba"])
        self.assertTrue(hits)
        retriever.close()

        quiet = MA.Retriever(cfg, json_mode=True)
        quiet.discover()
        buf = io.StringIO()
        with mock.patch("sys.stderr", buf):
            quiet.emit_fallback_notice()
        self.assertEqual(buf.getvalue(), "")
        quiet.close()

    def test_multi_bundle_discovers_extra_sqlite(self) -> None:
        write_bundle(
            self.fx.db_dir / "extra-bundle.sqlite",
            "extra",
            [
                (
                    "cockpit",
                    "cockpit.md",
                    "Cockpit",
                    "Cockpit storaged mounts USB disks on port 9090.",
                )
            ],
        )
        cfg = self.fx.cfg()
        retriever = MA.Retriever(cfg, json_mode=True)
        bundles = retriever.discover()
        names = {b.path.name for b in bundles}
        self.assertIn("manuals-bundle.sqlite", names)
        self.assertIn("local-state.sqlite", names)
        self.assertIn("extra-bundle.sqlite", names)
        self.assertNotIn("broken.sqlite", names)
        hits = retriever.search("Cockpit storaged USB", ["cockpit"])
        self.assertTrue(any(h.bundle == "extra-bundle.sqlite" for h in hits))
        retriever.close()

        proc = self.fx.run_cli(["--contexts", "--json"])
        self.assertEqual(proc.returncode, 0, proc.stderr)
        payload = json.loads(proc.stdout)
        self.assertIn("extra-bundle.sqlite", payload["bundles"])
        scopes = {row["scope"] for row in payload["scopes"]}
        self.assertIn("cockpit", scopes)

    def test_token_budget_cap(self) -> None:
        builder = MA.PromptBuilder(4096)
        hits = []
        for i in range(40):
            hits.append(
                MA.ChunkHit(
                    bundle="manuals-bundle.sqlite",
                    chunk_id=i,
                    scope="ubuntu",
                    citation=f"[manual:ubuntu/doc.md#H{i}]",
                    heading_path=f"H{i}",
                    content=("lorem ipsum dolor sit amet " * 80),
                    score=1.0 - i * 0.01,
                )
            )
        packed = builder.build(
            question="como aplico netplan?",
            concise=True,
            hits=hits,
            handoff="short handoff " * 20,
            history=[{"role": "user", "content": "hola " * 50}],
            resume_mode="short",
        )
        self.assertLessEqual(packed["prompt_tokens"], packed["max_prompt_tokens"])
        self.assertGreaterEqual(packed["generation_headroom"], 900)
        self.assertLessEqual(MA.token_est(builder.system_prompt(False)), 350)
        self.assertLessEqual(MA.token_est(builder.system_prompt(True)), 350)

    def test_handoff_three_versions_resume_and_list(self) -> None:
        store = MA.HandoffStore(self.fx.handoffs_dir)
        paths = []
        for slug in ("alpha", "bravo", "charlie"):
            paths.append(
                store.save(
                    slug,
                    profile="normal",
                    scopes="fandango3,arr",
                    goal=f"goal {slug}",
                    facts=[f"fact {slug}"],
                    blocker="None",
                    next_step="seguir",
                    extended=f"EXTENDED BODY {slug} unique-token-{slug}",
                    session_id="sess",
                    status_date="2026-12-29",
                )
            )
        names = [p.name for p in store.list_versions()]
        self.assertEqual(len(names), 3)
        self.assertTrue(names[0].startswith("v0001-"))
        self.assertTrue(names[1].startswith("v0002-"))
        self.assertTrue(names[2].startswith("v0003-"))
        self.assertTrue(paths[0].exists() and paths[1].exists())
        last = store.last_used_path()
        self.assertTrue(last.is_symlink())
        self.assertEqual(os.readlink(last), paths[2].name)
        self.assertFalse(os.readlink(last).startswith("/"))

        listed = self.fx.run_cli(["--list-handoffs"])
        self.assertEqual(listed.returncode, 0, listed.stderr)
        self.assertIn("3 versioned handoffs", listed.stdout)
        self.assertIn("goal alpha", listed.stdout)
        self.assertIn("goal bravo", listed.stdout)
        self.assertIn("goal charlie", listed.stdout)

        short = store.load("short")
        self.assertIn("goal charlie", short)
        self.assertNotIn("EXTENDED BODY charlie", short)
        self.assertNotIn(MA.SHORT_START, short)

        full = store.load("full")
        self.assertIn("SHORT CONTEXT", full)
        self.assertIn("EXTENDED BODY charlie", full)

        v1 = store.load("v0001:short")
        self.assertIn("goal alpha", v1)
        self.assertNotIn("EXTENDED BODY alpha", v1)

        cli_short = self.fx.run_cli(["--resume", "short"])
        self.assertEqual(cli_short.returncode, 0, cli_short.stderr)
        self.assertIn("goal charlie", cli_short.stdout)
        self.assertNotIn("EXTENDED BODY charlie", cli_short.stdout)

        cli_full = self.fx.run_cli(["--resume", "full"])
        self.assertIn("EXTENDED BODY charlie", cli_full.stdout)

        cli_v1 = self.fx.run_cli(["--resume", "v0001:short"])
        self.assertIn("goal alpha", cli_v1.stdout)

        save = self.fx.run_cli(["--save-handoff", "offline-save", "--json"])
        self.assertEqual(save.returncode, 0, save.stderr)
        payload = json.loads(save.stdout)
        self.assertTrue(payload["ok"])
        self.assertTrue(payload["saved"].startswith("v0004-"))
        self.assertEqual(os.readlink(store.last_used_path()), payload["saved"])

        bad = self.fx.run_cli(["--save-handoff", "../etc/passwd"])
        self.assertEqual(bad.returncode, 2)

    def test_short_fallback_without_markers(self) -> None:
        store = MA.HandoffStore(self.fx.handoffs_dir)
        path = store.save(
            "marked",
            profile="normal",
            scopes="all",
            goal="g",
            facts=["f"],
            blocker="None",
            next_step="n",
            extended="ext",
        )
        raw = "manual edit without markers\n" + ("x" * 2000)
        path.write_text(raw, encoding="utf-8")
        short, marked = store.extract_short(raw)
        self.assertFalse(marked)
        self.assertEqual(len(short), MA.SHORT_FALLBACK_CHARS)

    def test_quip_rotation_and_mute_paths(self) -> None:
        rotator = MA.QuipRotator(self.fx.quip_state)
        self.assertGreaterEqual(len(MA.QUIPS), 12)
        first = rotator.next_quip("ubuntu,portainer")
        second = rotator.next_quip("ubuntu,portainer")
        self.assertNotEqual(first, second)
        self.assertIn("ubuntu,portainer", first)

        args_base = dict(
            quiet_lore=False, no_quips=False, concise=False, json=False
        )
        mute_cases = [
            {"quiet_lore": True},
            {"no_quips": True},
            {"concise": True},
            {"json": True},
        ]
        for extra in mute_cases:
            ns = argparse.Namespace(**{**args_base, **extra})
            buf = io.StringIO()
            with mock.patch("sys.stderr", buf):
                emitted = rotator.emit("arr", ns)
            self.assertEqual(emitted, "")
            self.assertEqual(buf.getvalue(), "")

        with mock.patch.dict(os.environ, {"MURRAY_SILENT_LORE": "1"}):
            ns = argparse.Namespace(**args_base)
            buf = io.StringIO()
            with mock.patch("sys.stderr", buf):
                emitted = rotator.emit("arr", ns)
            self.assertEqual(emitted, "")
            self.assertEqual(buf.getvalue(), "")

        proc = self.fx.run_cli(["-c", "samba", "--json", "vfs_fruit"])
        self.assertEqual(proc.stderr, "")
        payload = json.loads(proc.stdout)
        self.assertIn("ok", payload)

        for flag in ("--quiet-lore", "--no-quips", "--concise"):
            proc = self.fx.run_cli(["-c", "samba", flag, "vfs_fruit"])
            self.assertNotIn("Murray:", proc.stderr)
            self.assertNotIn("foramen magnum", proc.stderr)

        proc = self.fx.run_cli(
            ["-c", "samba", "vfs_fruit"], extra_env={"MURRAY_SILENT_LORE": "1"}
        )
        self.assertNotIn("Murray:", proc.stderr)

        proc = self.fx.run_cli(["-c", "samba", "vfs_fruit"])
        self.assertIn("Murray:", proc.stderr)

    def test_status_date_rejects_path_traversal(self) -> None:
        proc = self.fx.run_cli(["--status-date", "../etc/passwd", "ram"])
        self.assertEqual(proc.returncode, 2)
        proc_ok = self.fx.run_cli(["--status-date", "2026-12-29", "--contexts"])
        self.assertEqual(proc_ok.returncode, 0)

    def test_security_negative_scan(self) -> None:
        src = ENGINE.read_text(encoding="utf-8")
        forbidden = [
            "samba.env",
            "config.xml",
            "docker.sock",
            "media-backup.env",
            "/opt/stacks/media/.env",
            "Bazarr",
        ]
        for needle in forbidden:
            self.assertNotIn(needle, src)

        opened: list[str] = []
        real_open = io.open

        def guarded_open(file, *args, **kwargs):
            path = str(file)
            opened.append(path)
            lowered = path.lower()
            for needle in (
                "samba.env",
                "config.xml",
                "docker.sock",
                "media-backup.env",
                "/opt/stacks/media/.env",
            ):
                if needle in lowered:
                    raise AssertionError(f"forbidden open: {path}")
            return real_open(file, *args, **kwargs)

        cfg = self.fx.cfg()
        with mock.patch("io.open", guarded_open), mock.patch("builtins.open", guarded_open):
            retriever = MA.Retriever(cfg, json_mode=True)
            retriever.discover()
            retriever.search("vfs_fruit", ["samba"])
            (cfg.kb_dir / "INDEX.md").read_text(encoding="utf-8")
            retriever.auto_route("429 prowlarr")
            retriever.close()
            store = MA.HandoffStore(cfg.handoffs_dir)
            store.save(
                "sec",
                profile="normal",
                scopes="samba",
                goal="g",
                facts=["f"],
                blocker="None",
                next_step="n",
                extended="e",
            )
        self.assertTrue(opened)
        joined = "\n".join(opened).lower()
        self.assertNotIn("samba.env", joined)
        self.assertNotIn("config.xml", joined)
        self.assertNotIn("docker.sock", joined)

        proc = self.fx.run_cli(["--contexts"])
        self.assertEqual(proc.returncode, 0, proc.stderr)

    def test_wrapper_prefers_python_and_is_executable(self) -> None:
        self.assertTrue(WRAPPER.is_file())
        self.assertTrue(os.access(WRAPPER, os.X_OK))
        env = os.environ.copy()
        env.update(self.fx.env)
        env["MURRAY_KB_PYTHON"] = sys.executable
        proc = subprocess.run(
            [str(WRAPPER), "--contexts", "--json"],
            check=False,
            capture_output=True,
            text=True,
            env=env,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        json.loads(proc.stdout)

    def test_large_latest_md_does_not_starve_manual_chunks(self) -> None:
        huge = (
            "# Status\n\n## Hardware\nRAM libre 12 GiB.\n\n## Docker\n"
            + ("container stats filler line for starvation test\n" * 400)
        )
        self.assertGreaterEqual(len(huge.encode("utf-8")), 15 * 1024)
        (self.fx.status_dir / "2026-12-29.md").write_text(huge, encoding="utf-8")
        cfg = self.fx.cfg()
        retriever = MA.Retriever(cfg, json_mode=True)
        builder = MA.PromptBuilder(4096)
        question = "Prowlarr 429 vfs_fruit netplan RAM"

        hits_combo, _ = MA.retrieve_for_question(
            cfg, retriever, question, "arr,status", None
        )
        packed_combo = builder.build(
            question=question, concise=True, hits=hits_combo, resume_mode="short"
        )
        combo_scopes = {h.scope for h in packed_combo["hits"]}
        self.assertIn("status", combo_scopes)
        self.assertIn("arr", combo_scopes)
        self.assertFalse(
            any(h.source == "status-file" and len(h.content) > 4000 for h in packed_combo["hits"])
        )

        hits_all, _ = MA.retrieve_for_question(cfg, retriever, question, "all", None)
        packed_all = builder.build(
            question=question, concise=True, hits=hits_all, resume_mode="short"
        )
        all_scopes = {h.scope for h in packed_all["hits"]}
        self.assertIn("status", all_scopes)
        self.assertTrue({"arr", "ubuntu", "samba"} & all_scopes)
        self.assertFalse(
            any(h.source == "status-file" and len(h.content) > 4000 for h in packed_all["hits"])
        )
        retriever.close()

    def test_question_preserved_on_prompt_overflow(self) -> None:
        builder = MA.PromptBuilder(4096)
        question = "DISTINCTIVE_QUESTION_TOKEN_vfs_fruit_1337x_keep_me"
        hits = []
        for i in range(50):
            hits.append(
                MA.ChunkHit(
                    bundle="manuals-bundle.sqlite",
                    chunk_id=i,
                    scope="ubuntu",
                    citation=f"[manual:ubuntu/doc.md#H{i}]",
                    heading_path=f"H{i}",
                    content=("overflow evidence payload " * 120),
                    score=1.0 - i * 0.01,
                )
            )
        packed = builder.build(
            question=question,
            concise=False,
            hits=hits,
            handoff=("HANDOFF BLOCK " * 200),
            history=[{"role": "user", "content": "historial previo " * 80}],
            resume_mode="full",
        )
        user = packed["messages"][-1]["content"]
        self.assertIn("QUESTION:\n" + question, user)
        self.assertTrue(user.rstrip().endswith(question))
        self.assertLessEqual(packed["prompt_tokens"], packed["max_prompt_tokens"])
        self.assertGreaterEqual(packed["generation_headroom"], 900)

    def test_quip_rotator_falls_back_when_primary_unwritable(self) -> None:
        blocked = self.fx.root / "blocked-quips"
        blocked.mkdir()
        primary = blocked / "quip-idx"
        fallback = self.fx.sessions_dir / ".quip-idx"
        os.chmod(blocked, 0o555)
        try:
            rotator = MA.QuipRotator(primary, fallback_state_file=fallback)
            first = rotator.next_quip("arr")
            second = rotator.next_quip("arr")
            self.assertNotEqual(first, second)
            self.assertTrue(fallback.is_file())
            self.assertFalse(primary.exists())
        finally:
            os.chmod(blocked, 0o755)

    def test_embedder_not_reinitialized_across_reload(self) -> None:
        cfg = self.fx.cfg()
        onnx = cfg.models_dir / MA.ONNX_FILENAME
        tok = cfg.models_dir / MA.TOKENIZER_FILENAME
        onnx.write_bytes(b"fake-onnx")
        tok.write_text("{}", encoding="utf-8")
        calls: list[tuple[str, str]] = []

        class FakeEmbedder:
            def __init__(self, onnx_path, tokenizer_path):
                calls.append((str(onnx_path), str(tokenizer_path)))

            def embed_query(self, text: str) -> list[float]:
                return [0.0] * MA.EMBED_DIM

        retriever = MA.Retriever(cfg, json_mode=True)
        retriever.discover()
        retriever.bundles[0].has_vec = True
        fake_mods = {
            "sqlite_vec": mock.MagicMock(),
            "onnxruntime": mock.MagicMock(),
            "tokenizers": mock.MagicMock(),
        }
        with mock.patch.dict(sys.modules, fake_mods), mock.patch.object(
            MA, "E5QueryEmbedder", FakeEmbedder
        ):
            retriever._init_embedder()
            first = retriever.embedder
            self.assertIsNotNone(first)
            retriever.search("vfs_fruit", ["samba"])
            retriever.reload_bundles()
            retriever.bundles[0].has_vec = True
            retriever._init_embedder()
            retriever.search("netplan apply", ["ubuntu"])
            self.assertIs(retriever.embedder, first)
            self.assertEqual(len(calls), 1)
        retriever.close()

    def test_auto_route_uses_index(self) -> None:
        cfg = self.fx.cfg()
        retriever = MA.Retriever(cfg, json_mode=True)
        retriever.discover()
        routed = retriever.auto_route("por que Prowlarr tira 429 en 1337x")
        self.assertIsNotNone(routed)
        assert routed is not None
        self.assertIn("fandango3", routed)
        self.assertIn("arr", routed)
        retriever.close()

    def test_default_evidence_max_is_1000(self) -> None:
        with mock.patch.dict(os.environ, {"LLM_EVIDENCE_MAX": ""}, clear=False):
            os.environ.pop("LLM_EVIDENCE_MAX", None)
            builder = MA.PromptBuilder(4096)
        self.assertEqual(builder.evidence_max, 1000)
        self.assertEqual(MA.resolve_evidence_max(deep=False), 1000)

    def test_deep_flag_raises_evidence_max_to_2000(self) -> None:
        parser = MA.build_parser()
        args = parser.parse_args(["--deep", "hola"])
        self.assertTrue(args.deep)
        self.assertEqual(MA.resolve_evidence_max(deep=True), 2000)
        builder = MA.PromptBuilder(4096, evidence_max=MA.resolve_evidence_max(deep=True))
        self.assertEqual(builder.evidence_max, 2000)

    def test_llm_evidence_max_env_override_and_clamp(self) -> None:
        with mock.patch.dict(os.environ, {"LLM_EVIDENCE_MAX": "1500"}, clear=False):
            self.assertEqual(MA.evidence_max_from_env(), 1500)
            builder = MA.PromptBuilder(4096)
            self.assertEqual(builder.evidence_max, 1500)
        with mock.patch.dict(os.environ, {"LLM_EVIDENCE_MAX": "50"}, clear=False):
            self.assertEqual(MA.evidence_max_from_env(), 200)
        with mock.patch.dict(os.environ, {"LLM_EVIDENCE_MAX": "9999"}, clear=False):
            self.assertEqual(MA.evidence_max_from_env(), 2200)
        with mock.patch.dict(os.environ, {"LLM_EVIDENCE_MAX": "1500"}, clear=False):
            self.assertEqual(MA.resolve_evidence_max(deep=True), 2000)

    def test_json_mode_emits_zero_stderr_progress(self) -> None:
        proc = self.fx.run_cli(["-c", "samba", "--json", "vfs_fruit"])
        self.assertEqual(proc.stderr, "")
        payload = json.loads(proc.stdout)
        self.assertIn("ok", payload)
        self.assertNotIn("[murray-ask]", proc.stderr)
        self.assertNotIn("asegurando murray-llm", proc.stderr)
        self.assertNotIn("evaluando prompt", proc.stderr)

    def test_rrf_fts_only_local_bundle_not_penalized_against_hybrid_bundle(self) -> None:
        cfg = self.fx.cfg()
        retriever = MA.Retriever(cfg, json_mode=True)
        retriever.discover()
        for bundle in retriever.bundles:
            bundle.has_vec = bundle.path.name == "manuals-bundle.sqlite"

        class FakeEmbedder:
            def embed_query(self, text: str) -> list[float]:
                return [0.0] * MA.EMBED_DIM

        retriever.embedder = FakeEmbedder()
        retriever.vector_ready = True

        def fake_vec(bundle, embedding, scopes):
            if not bundle.has_vec:
                return []
            hits = retriever._fts_bundle(
                bundle, MA.sanitize_fts_query("Prowlarr 429 Cloudflare"), scopes
            )
            out = []
            for hit in hits:
                out.append(
                    MA.ChunkHit(
                        bundle=hit.bundle,
                        chunk_id=hit.chunk_id,
                        scope=hit.scope,
                        citation=hit.citation,
                        heading_path=hit.heading_path,
                        content=hit.content,
                        source="r3",
                    )
                )
            return out

        retriever._vec_bundle = fake_vec  # type: ignore[method-assign]
        hits = retriever.search("Prowlarr 429 Cloudflare", ["fandango3", "arr"])
        self.assertTrue(hits)
        local = next(h for h in hits if h.scope == "fandango3")
        manual = next(h for h in hits if h.scope == "arr")
        self.assertGreater(
            local.score,
            manual.score,
            f"FTS-only fandango3 {local.score:.5f} should outrank dual-hit arr {manual.score:.5f}",
        )
        self.assertEqual(hits[0].scope, "fandango3")
        retriever.close()

    def test_pack_evidence_per_chunk_cap_prevents_single_chunk_monopoly(self) -> None:
        builder = MA.PromptBuilder(4096)
        hits = []
        for i in range(5):
            content = "chunkpayloadword " * 150
            self.assertGreaterEqual(MA.token_est(content), 600)
            hits.append(
                MA.ChunkHit(
                    bundle="manuals-bundle.sqlite",
                    chunk_id=i,
                    scope="ubuntu",
                    citation=f"[manual:ubuntu/big.md#H{i}]",
                    heading_path=f"H{i}",
                    content=content,
                    score=1.0 - i * 0.01,
                )
            )
        packed, used = builder.pack_evidence(hits, 1000)
        self.assertGreaterEqual(len(used), 3)
        self.assertLessEqual(MA.token_est(packed), 1000)
        for hit in used:
            self.assertIn(hit.citation, packed)
        built = builder.build(
            question="como aplico netplan en ubuntu?",
            concise=True,
            hits=hits,
        )
        user = built["messages"][-1]["content"]
        self.assertIn("QUESTION:\ncomo aplico netplan en ubuntu?", user)
        self.assertGreaterEqual(built["generation_headroom"], 900)
        self.assertLessEqual(built["prompt_tokens"], built["max_prompt_tokens"])

    def test_handoff_short_preserves_last_answer_with_many_hits(self) -> None:
        hits = [
            MA.ChunkHit(
                bundle="local-state.sqlite",
                chunk_id=i,
                scope="fandango3",
                citation=f"[kb:doc{i}.md#H]",
                heading_path="H",
                content=f"content {i}",
                score=0.05 - i * 0.001,
            )
            for i in range(6)
        ]
        answer = (
            "Prowlarr 429 se chequea con Byparr.\n"
            "El runbook vive en fandango3 y no hay que inventar comandos."
        )
        state = MA.SessionState(
            session_id="handoff-4c",
            last_hits=hits,
            last_answer=answer,
            last_question="por que 429?",
        )
        fields = MA.synthesize_handoff_fields(state)
        self.assertLessEqual(len(fields["facts"]), 5)
        self.assertTrue(fields["facts"][0].startswith("Resumen previo:"))
        self.assertIn("Prowlarr 429 se chequea con Byparr.", fields["facts"][0])
        self.assertNotIn("\n", fields["facts"][0])
        store = MA.HandoffStore(self.fx.handoffs_dir)
        path = store.save(
            "many-hits",
            profile="normal",
            scopes="fandango3,arr",
            goal=fields["goal"],
            facts=fields["facts"],
            blocker=fields["blocker"],
            next_step=fields["next_step"],
            extended=fields["extended"],
            session_id="handoff-4c",
            status_date="2026-12-29",
        )
        text = path.read_text(encoding="utf-8")
        short, marked = store.extract_short(text)
        self.assertTrue(marked)
        self.assertIn("## SHORT CONTEXT", short)
        self.assertIn("Prowlarr 429 se chequea con Byparr.", short)
        self.assertIn("Resumen previo:", short)

        empty = MA.synthesize_handoff_fields(MA.SessionState(session_id="empty"))
        self.assertEqual(
            empty["facts"],
            ["Sin respuesta LLM; handoff sintetizado offline desde el estado de sesion."],
        )

    def test_system_prompt_and_cleanup(self) -> None:
        builder = MA.PromptBuilder(4096)
        self.assertFalse(hasattr(builder, "evidence_min"))
        for concise in (True, False):
            text = builder.system_prompt(concise)
            self.assertIn("HANDOFF CONTEXT", text)
            self.assertIn("murray-ask", text)
            self.assertIn("-c", text)
            self.assertNotIn("un scope -c", text)
            self.assertNotIn("scope -c agregar", text)
            self.assertLess(MA.token_est(text), builder.system_cap)
        src = ENGINE.read_text(encoding="utf-8")
        self.assertNotIn("self.evidence_min", src)
        self.assertIn("/quiet-lore /deep /fresh", src)

    def test_json_mode_emits_zero_stderr_with_noisy_ctl(self) -> None:
        ctl = self.fx.root / "noisy-murray-llm-ctl"
        ctl.write_text(
            "#!/bin/sh\n"
            "printf 'noisy stdout from mock ctl\\n'\n"
            "printf 'noisy stderr from mock ctl\\n' >&2\n"
            "exit 0\n",
            encoding="utf-8",
        )
        os.chmod(ctl, 0o755)
        cfg = self.fx.cfg()
        cfg.ctl_bin = ctl
        buf = io.StringIO()
        with mock.patch("sys.stderr", buf):
            MA.ensure_profile(cfg, "normal", json_mode=True)
        err = buf.getvalue()
        self.assertEqual(err, "")
        self.assertEqual(len(err.encode("utf-8")), 0)

    def test_retriever_search_concurrent_four_threads(self) -> None:
        cfg = self.fx.cfg()
        retriever = MA.Retriever(cfg, json_mode=True)
        retriever.discover()
        errors: list[BaseException] = []
        hits_ok = []

        def worker() -> None:
            try:
                hits = retriever.search("vfs_fruit netplan portainer Prowlarr", None)
                hits_ok.append(bool(hits))
            except BaseException as exc:  # noqa: BLE001
                errors.append(exc)

        threads = [threading.Thread(target=worker) for _ in range(4)]
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join(timeout=10)
        retriever.close()
        self.assertEqual(errors, [])
        self.assertEqual(hits_ok, [True, True, True, True])

    def test_lazy_embedder_discover_skips_onnx_and_unload(self) -> None:
        cfg = self.fx.cfg()
        onnx = cfg.models_dir / MA.ONNX_FILENAME
        tok = cfg.models_dir / MA.TOKENIZER_FILENAME
        onnx.write_bytes(b"fake-onnx")
        tok.write_text("{}", encoding="utf-8")
        calls: list[str] = []

        class FakeEmbedder:
            def __init__(self, onnx_path, tokenizer_path):
                calls.append("init")

            def embed_query(self, text: str) -> list[float]:
                return [0.0] * MA.EMBED_DIM

        retriever = MA.Retriever(cfg, json_mode=True, lazy_embedder=True)
        retriever.discover()
        retriever.bundles[0].has_vec = True
        fake_mods = {
            "sqlite_vec": mock.MagicMock(),
            "onnxruntime": mock.MagicMock(),
            "tokenizers": mock.MagicMock(),
        }
        with mock.patch.dict(sys.modules, fake_mods), mock.patch.object(
            MA, "E5QueryEmbedder", FakeEmbedder
        ):
            retriever.discover()
            retriever.bundles[0].has_vec = True
            self.assertIsNone(retriever.embedder)
            self.assertFalse(retriever.vector_ready)
            self.assertEqual(calls, [])
            self.assertTrue(retriever.preload_embedder())
            self.assertIsNotNone(retriever.embedder)
            self.assertTrue(retriever.vector_ready)
            self.assertEqual(calls, ["init"])
            self.assertTrue(retriever.unload_embedder())
            self.assertIsNone(retriever.embedder)
            self.assertFalse(retriever.vector_ready)
            self.assertFalse(retriever.unload_embedder())
        retriever.close()

        defaults = MA.Retriever(cfg)
        self.assertFalse(defaults.lazy_embedder)
        defaults.close()

    def test_concurrent_handoff_session_and_quip_writes(self) -> None:
        store = MA.HandoffStore(self.fx.handoffs_dir)
        sessions = MA.SessionStore(self.fx.sessions_dir)
        rotator = MA.QuipRotator(self.fx.quip_state)
        errors: list[BaseException] = []
        saved: list[str] = []

        def save_handoff(idx: int) -> None:
            try:
                path = store.save(
                    f"thr-{idx}",
                    profile="normal",
                    scopes="samba",
                    goal=f"goal {idx}",
                    facts=[f"fact {idx}"],
                    blocker="None",
                    next_step="seguir",
                    extended=f"ext {idx}",
                )
                saved.append(path.name)
            except BaseException as exc:  # noqa: BLE001
                errors.append(exc)

        def save_session(idx: int) -> None:
            try:
                state = MA.SessionState(session_id=f"sess-{idx}", last_answer=f"ans {idx}")
                sessions.save(state)
            except BaseException as exc:  # noqa: BLE001
                errors.append(exc)

        def rotate_quip() -> None:
            try:
                rotator.next_quip("samba")
            except BaseException as exc:  # noqa: BLE001
                errors.append(exc)

        threads = (
            [threading.Thread(target=save_handoff, args=(i,)) for i in range(6)]
            + [threading.Thread(target=save_session, args=(i,)) for i in range(4)]
            + [threading.Thread(target=rotate_quip) for _ in range(4)]
        )
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join(timeout=10)
        self.assertEqual(errors, [])
        versions = sorted(p.name.split("-")[0] for p in store.list_versions())
        self.assertEqual(versions, [f"v{n:04d}" for n in range(1, 7)])
        self.assertEqual(len(set(saved)), 6)
        leftovers = [
            p.name
            for p in self.fx.handoffs_dir.iterdir()
            if ".tmp." in p.name or p.name.endswith(".json.tmp")
        ]
        self.assertEqual(leftovers, [])
        for idx in range(4):
            self.assertTrue((self.fx.sessions_dir / f"sess-{idx}.json").is_file())
            self.assertTrue((self.fx.sessions_dir / f"sess-{idx}.md").is_file())
        self.assertTrue(self.fx.quip_state.is_file())

    def test_heartbeat_touch_fn_and_default_signature(self) -> None:
        calls: list[str] = []

        def touch() -> None:
            calls.append("touch")

        hb = MA.Heartbeat(Path("/no/such/murray-llm-ctl"), interval=60.0, touch_fn=touch)
        hb._touch()
        self.assertEqual(calls, ["touch"])

        def boom() -> None:
            raise RuntimeError("touch failed")

        hb_err = MA.Heartbeat(Path("/no/such/ctl"), touch_fn=boom)
        hb_err._touch()
        default = MA.Heartbeat(Path("/no/such/ctl"))
        self.assertIsNone(default.touch_fn)
        default._touch()

    def test_startup_tracker_normal_solo_overtime_and_error(self) -> None:
        normal = MA.StartupTracker(
            "normal",
            fresh_snapshot=False,
            preload_embedder=True,
            timing_estimates=MA.DEFAULT_TIMING_ESTIMATES,
            model="Qwen3-4B-Instruct-2507-Q4_K_M.gguf",
        )
        remaining_seen = [normal.remaining_tasks()]
        events = [
            {
                "event": "step",
                "profile": "normal",
                "step_id": "check_mem",
                "label": "Comprobando MemAvailable",
                "elapsed_sec": 1,
                "remaining_steps": 2,
            },
            {
                "event": "step",
                "profile": "normal",
                "step_id": "start_container",
                "label": "Arrancando murray-llm",
                "elapsed_sec": 2,
                "remaining_steps": 1,
            },
            {
                "event": "step",
                "profile": "normal",
                "step_id": "wait_health",
                "label": "Esperando /health 200",
                "elapsed_sec": 3,
                "remaining_steps": 0,
            },
            {
                "event": "tick",
                "profile": "normal",
                "step_id": "wait_health",
                "label": "Esperando /health 200 (HTTP 000)",
                "elapsed_sec": 4,
                "remaining_steps": 1,
            },
            {
                "event": "done",
                "ok": True,
                "profile": "normal",
                "model": "Qwen3-4B-Instruct-2507-Q4_K_M.gguf",
                "already_running": False,
                "elapsed_sec": 5,
                "remaining_steps": 0,
            },
        ]
        for event in events:
            normal.apply_ctl_event(event)
            remaining_seen.append(normal.remaining_tasks())
        self.assertEqual(remaining_seen, sorted(remaining_seen, reverse=True))
        snap = normal.snapshot()
        self.assertGreaterEqual(snap["est_remaining_sec"], 0)
        self.assertEqual(snap["remaining_tasks"], 1)
        normal.mark_task("prepare_kb", "done")
        done = normal.snapshot()
        self.assertEqual(done["remaining_tasks"], 0)
        self.assertEqual(done["state"], "ready")
        self.assertLess(done["elapsed_sec"], done["est_total_sec"])
        self.assertEqual(done["est_remaining_sec"], 0)
        self.assertIs(done["overtime"], False)
        ids = [t["id"] for t in normal.tasks]
        self.assertEqual(ids, ["check_mem", "start_container", "wait_health", "prepare_kb"])

        solo = MA.StartupTracker(
            "solo",
            fresh_snapshot=True,
            preload_embedder=True,
            timing_estimates={"solo": {"total_sec": 2, "pause_sec": 1, "load_sec": 1}},
        )
        self.assertEqual(
            [t["id"] for t in solo.tasks],
            [
                "refresh_snapshot",
                "check_mem",
                "pause_media",
                "start_container",
                "wait_health",
                "prepare_kb",
            ],
        )
        solo.apply_ctl_event(
            {
                "event": "step",
                "step_id": "check_mem",
                "label": "Comprobando MemAvailable",
                "elapsed_sec": 1,
            }
        )
        solo.apply_ctl_event(
            {
                "event": "step",
                "step_id": "pause_media",
                "label": "Pausando contenedores de medios",
                "elapsed_sec": 20,
            }
        )
        over = solo.snapshot()
        self.assertTrue(over["overtime"])
        self.assertGreaterEqual(over["est_remaining_sec"], 0)
        line = MA.render_startup_progress(over)
        self.assertIn("quedan", line)
        self.assertIn("tardando más de lo estimado", line)
        for task_id in (
            "refresh_snapshot",
            "check_mem",
            "pause_media",
            "start_container",
            "wait_health",
            "prepare_kb",
        ):
            solo.mark_task(task_id, "done")
        solo_ready = solo.snapshot()
        self.assertEqual(solo_ready["state"], "ready")
        self.assertGreaterEqual(solo_ready["elapsed_sec"], solo_ready["est_total_sec"])
        self.assertEqual(solo_ready["est_remaining_sec"], 0)
        self.assertIs(solo_ready["overtime"], False)

        err = MA.StartupTracker("solo", preload_embedder=False)
        err.apply_ctl_event(
            {
                "event": "step",
                "step_id": "check_mem",
                "label": "Comprobando MemAvailable",
                "elapsed_sec": 1,
            }
        )
        err.apply_ctl_event(
            {
                "event": "step",
                "step_id": "pause_media",
                "label": "Pausando contenedores de medios",
                "elapsed_sec": 2,
            }
        )
        exact = "MemAvailable=12000 MiB < 15104 MiB para profile solo. Media restaurada."
        err.apply_ctl_event(
            {"event": "error", "ok": False, "profile": "solo", "error": exact, "elapsed_sec": 3}
        )
        failed = err.snapshot()
        self.assertEqual(failed["state"], "error")
        self.assertEqual(failed["error"], exact)
        active = next(t for t in failed["tasks"] if t["id"] == "pause_media")
        self.assertEqual(active["status"], "error")

        multiline = """{
  "state": "exited",
  "health_http": "000",
  "mem_available_mib": 14000,
  "llm_model_normal": "Qwen3-4B-Instruct-2507-Q4_K_M.gguf",
  "timing_estimates": {"normal": {"total_sec": 30, "load_sec": 22}}
}
"""
        parsed = MA.parse_ctl_json_stdout(multiline)
        self.assertEqual(parsed["mem_available_mib"], 14000)

    def _write_progress_ctl(self, path: Path) -> Path:
        path.write_text(
            """#!/usr/bin/env python3
import json
import sys
from pathlib import Path

log = Path(__file__).with_suffix(".log")
prev = log.read_text(encoding="utf-8") if log.exists() else ""
log.write_text(prev + " ".join(sys.argv[1:]) + "\\n", encoding="utf-8")
args = sys.argv[1:]
if args[:1] == ["status"]:
    payload = {
        "state": "exited",
        "health_http": "000",
        "profile": "stopped",
        "model": "",
        "rss": "skipped",
        "mem_available_mib": 16000,
        "llm_model_normal": "Qwen3-4B-Instruct-2507-Q4_K_M.gguf",
        "llm_model_solo": "Qwen3-30B-A3B-Instruct-2507-Q3_K_M.gguf",
        "llm_solo_keep_portal": True,
        "llm_evidence_max": 1000,
        "timing_estimates": {
            "normal": {"total_sec": 30, "load_sec": 22},
            "solo": {"total_sec": 170, "pause_sec": 18, "load_sec": 150},
        },
    }
    sys.stdout.write(json.dumps(payload, indent=2) + "\\n")
    raise SystemExit(0)
if args[:1] == ["ensure-up"]:
    profile = "solo" if "solo" in args else "normal"
    if "--progress-json" in args:
        steps = ["check_mem", "start_container", "wait_health"]
        if profile == "solo":
            steps = ["check_mem", "pause_media", "start_container", "wait_health"]
        for idx, step in enumerate(steps, start=1):
            remaining = 0 if step == "wait_health" else len(steps) - idx
            print(json.dumps({
                "event": "step",
                "profile": profile,
                "step_index": idx,
                "total_steps": len(steps),
                "remaining_steps": remaining,
                "step_id": step,
                "label": step,
                "elapsed_sec": idx,
                "est_total_sec": 30,
                "est_remaining_sec": 20,
                "overtime": False,
            }), flush=True)
        print(json.dumps({
            "event": "tick",
            "profile": profile,
            "step_id": "wait_health",
            "label": "Esperando /health 200 (HTTP 200)",
            "remaining_steps": 1,
            "elapsed_sec": 5,
            "est_total_sec": 30,
            "est_remaining_sec": 10,
            "overtime": False,
        }), flush=True)
        model = (
            "Qwen3-30B-A3B-Instruct-2507-Q3_K_M.gguf"
            if profile == "solo"
            else "Qwen3-4B-Instruct-2507-Q4_K_M.gguf"
        )
        print(json.dumps({
            "event": "done",
            "ok": True,
            "profile": profile,
            "model": model,
            "already_running": False,
            "elapsed_sec": 6,
            "remaining_steps": 0,
            "est_remaining_sec": 0,
        }), flush=True)
    raise SystemExit(0)
if args[:1] == ["touch"]:
    raise SystemExit(0)
raise SystemExit(0)
""",
            encoding="utf-8",
        )
        os.chmod(path, 0o755)
        return path

    def _run_main(self, argv: list[str], stdin_text: str = "") -> tuple[int, str, str]:
        stdin = io.StringIO(stdin_text)
        out_path = self.fx.root / "main-stdout.txt"
        err_path = self.fx.root / "main-stderr.txt"
        env = os.environ.copy()
        env.update(self.fx.env)
        with mock.patch.dict(os.environ, env, clear=False), mock.patch(
            "sys.stdin", stdin
        ), out_path.open("w+", encoding="utf-8") as stdout, err_path.open(
            "w+", encoding="utf-8"
        ) as stderr, mock.patch("sys.stdout", stdout), mock.patch(
            "sys.stderr", stderr
        ), mock.patch.object(
            MA, "is_interactive_tty", return_value=True
        ), mock.patch.object(
            MA.LLMClient, "health_ok", return_value=False
        ), mock.patch.object(
            MA.LLMClient,
            "stream_chat",
            return_value=iter(["respuesta-mock"]),
        ):
            rc = MA.main(argv)
            stdout.flush()
            stderr.flush()
        return (
            rc,
            out_path.read_text(encoding="utf-8"),
            err_path.read_text(encoding="utf-8"),
        )

    def test_cli_guided_wake_decline_leaves_murray_down(self) -> None:
        ctl = self._write_progress_ctl(self.fx.root / "progress-ctl")
        self.fx.env["MURRAY_CTL_BIN"] = str(ctl)
        rc, _out, err = self._run_main(["-c", "samba", "vfs_fruit"], "\n\n")
        self.assertEqual(rc, 0)
        self.assertIn("APAGADO (0 MB)", err)
        self.assertIn("Murray permanece apagado (0 MB).", err)
        log = ctl.with_suffix(".log")
        logged = log.read_text(encoding="utf-8") if log.exists() else ""
        self.assertNotIn("ensure-up", logged)
        self.assertIn("status --fast --json", logged)

    def test_cli_guided_wake_confirm_with_overrides(self) -> None:
        ctl = self._write_progress_ctl(self.fx.root / "progress-ctl-ok")
        self.fx.env["MURRAY_CTL_BIN"] = str(ctl)
        stdin_text = "m\nsolo\nc\nfandango3,arr\n\ns\n"
        rc, out, err = self._run_main(["-c", "samba", "vfs_fruit"], stdin_text)
        self.assertEqual(rc, 0, err)
        self.assertIn("APAGADO (0 MB)", err)
        self.assertIn("AVISO: profile solo pausa media:", err)
        self.assertIn("Tarea ", err)
        self.assertIn("quedan ", err)
        self.assertIn("respuesta-mock", out)
        logged = ctl.with_suffix(".log").read_text(encoding="utf-8")
        self.assertEqual(logged.count("ensure-up"), 1)
        self.assertIn("ensure-up --profile solo --progress-json", logged)
        self.assertIn("status --fast --json", logged)

    def test_cli_yes_skips_interactive_wizard(self) -> None:
        ctl = self._write_progress_ctl(self.fx.root / "progress-ctl-yes")
        self.fx.env["MURRAY_CTL_BIN"] = str(ctl)
        rc, out, err = self._run_main(["--yes", "-c", "samba", "vfs_fruit"], "")
        self.assertEqual(rc, 0, err)
        self.assertNotIn("¿Confirmás levantar Murray", err)
        self.assertNotIn("APAGADO (0 MB)", err)
        self.assertIn("respuesta-mock", out)
        logged = ctl.with_suffix(".log").read_text(encoding="utf-8")
        self.assertIn("ensure-up --profile normal", logged)
        self.assertNotIn("--progress-json", logged)

    def test_cli_json_zero_stderr_even_on_tty_with_noisy_ctl(self) -> None:
        ctl = self.fx.root / "noisy-json-ctl"
        ctl.write_text(
            "#!/bin/sh\n"
            "printf 'noisy stdout from mock ctl\\n'\n"
            "printf 'noisy stderr from mock ctl\\n' >&2\n"
            "exit 0\n",
            encoding="utf-8",
        )
        os.chmod(ctl, 0o755)
        self.fx.env["MURRAY_CTL_BIN"] = str(ctl)
        proc = self.fx.run_cli(["-c", "samba", "--json", "vfs_fruit"])
        self.assertEqual(proc.stderr, "")
        self.assertEqual(len(proc.stderr.encode("utf-8")), 0)
        rc, out, err = self._run_main(["-c", "samba", "--json", "vfs_fruit"], "s\n")
        self.assertEqual(err, "")
        self.assertEqual(len(err.encode("utf-8")), 0)
        payload = json.loads(out)
        self.assertIn("ok", payload)

    def test_help_still_exits_zero_and_nontty_noargs_exit_two(self) -> None:
        help_proc = self.fx.run_cli(["--help"])
        self.assertEqual(help_proc.returncode, 0)
        self.assertIn("--yes", help_proc.stdout)
        noargs = self.fx.run_cli([])
        self.assertEqual(noargs.returncode, 2)

    def _write_error_progress_ctl(self, path: Path, error: str) -> Path:
        path.write_text(
            f"""#!/usr/bin/env python3
import json
import sys
from pathlib import Path

log = Path(__file__).with_suffix(".log")
prev = log.read_text(encoding="utf-8") if log.exists() else ""
log.write_text(prev + " ".join(sys.argv[1:]) + "\\n", encoding="utf-8")
args = sys.argv[1:]
if args[:1] == ["status"]:
    payload = {{
        "state": "exited",
        "health_http": "000",
        "profile": "stopped",
        "model": "",
        "rss": "skipped",
        "mem_available_mib": 12000,
        "llm_model_normal": "Qwen3-4B-Instruct-2507-Q4_K_M.gguf",
        "llm_model_solo": "Qwen3-30B-A3B-Instruct-2507-Q3_K_M.gguf",
        "llm_solo_keep_portal": True,
        "llm_evidence_max": 1000,
        "timing_estimates": {{
            "normal": {{"total_sec": 30, "load_sec": 22}},
            "solo": {{"total_sec": 170, "pause_sec": 18, "load_sec": 150}},
        }},
    }}
    sys.stdout.write(json.dumps(payload, indent=2) + "\\n")
    raise SystemExit(0)
if args[:1] == ["ensure-up"]:
    profile = "solo" if "solo" in args else "normal"
    print(json.dumps({{
        "event": "step",
        "profile": profile,
        "step_id": "check_mem",
        "label": "Comprobando MemAvailable",
        "elapsed_sec": 1,
        "remaining_steps": 3,
    }}), flush=True)
    print(json.dumps({{
        "event": "error",
        "ok": False,
        "profile": profile,
        "error": {error!r},
        "elapsed_sec": 2,
    }}), flush=True)
    raise SystemExit(1)
raise SystemExit(0)
""",
            encoding="utf-8",
        )
        os.chmod(path, 0o755)
        return path

    def test_cli_guided_startup_error_exits_cleanly(self) -> None:
        exact = "MemAvailable=12000 MiB < 15104 MiB para profile solo. Media restaurada."
        ctl = self._write_error_progress_ctl(self.fx.root / "progress-ctl-err", exact)
        self.fx.env["MURRAY_CTL_BIN"] = str(ctl)
        rc, _out, err = self._run_main(
            ["-c", "samba", "vfs_fruit"], "m\nsolo\n\ns\n"
        )
        self.assertEqual(rc, 1)
        self.assertIn(f"murray-ask: {exact}", err)
        self.assertNotIn("Traceback", err)
        self.assertNotIn("Traceback (most recent call last)", err)

    def test_cli_preflight_q_cancels_and_invalid_scope_before_wake(self) -> None:
        ctl = self._write_progress_ctl(self.fx.root / "progress-ctl-q")
        self.fx.env["MURRAY_CTL_BIN"] = str(ctl)
        rc, _out, err = self._run_main(["-c", "samba", "vfs_fruit"], "q\n")
        self.assertEqual(rc, 0)
        self.assertIn("APAGADO (0 MB)", err)
        self.assertIn("Murray permanece apagado (0 MB).", err)
        log = ctl.with_suffix(".log")
        logged = log.read_text(encoding="utf-8") if log.exists() else ""
        self.assertNotIn("ensure-up", logged)

        ctl2 = self._write_progress_ctl(self.fx.root / "progress-ctl-bad-scope")
        self.fx.env["MURRAY_CTL_BIN"] = str(ctl2)
        rc2, _out2, err2 = self._run_main(
            ["-c", "samba", "vfs_fruit"], "c\nnot-a-scope\nq\n"
        )
        self.assertEqual(rc2, 0)
        self.assertIn("scope desconocido", err2)
        self.assertIn("Murray permanece apagado (0 MB).", err2)
        logged2 = ctl2.with_suffix(".log").read_text(encoding="utf-8")
        self.assertNotIn("ensure-up", logged2)

    def test_cli_contexts_via_main_skips_onnx_embedder(self) -> None:
        cfg = self.fx.cfg()
        onnx = cfg.models_dir / MA.ONNX_FILENAME
        tok = cfg.models_dir / MA.TOKENIZER_FILENAME
        onnx.write_bytes(b"fake-onnx")
        tok.write_text("{}", encoding="utf-8")
        con = sqlite3.connect(str(self.fx.db_dir / "manuals-bundle.sqlite"))
        con.execute("CREATE TABLE chunks_vec (chunk_id INTEGER PRIMARY KEY)")
        con.commit()
        con.close()
        inits: list[str] = []

        class FakeEmbedder:
            def __init__(self, onnx_path, tokenizer_path):
                inits.append("init")

            def embed_query(self, text: str) -> list[float]:
                return [0.0] * MA.EMBED_DIM

        fake_mods = {
            "sqlite_vec": mock.MagicMock(),
            "onnxruntime": mock.MagicMock(),
            "tokenizers": mock.MagicMock(),
        }
        with mock.patch.dict(sys.modules, fake_mods), mock.patch.object(
            MA, "E5QueryEmbedder", FakeEmbedder
        ), mock.patch.object(
            MA.Retriever, "_try_load_sqlite_vec", return_value=True
        ):
            rc, out, err = self._run_main(["--contexts"], "")
        self.assertEqual(rc, 0, err)
        self.assertIn("samba", out)
        self.assertEqual(inits, [])

    def test_prompt_builder_no_rag_is_compact_and_honest(self) -> None:
        builder = MA.PromptBuilder(4096)
        hits = [
            MA.ChunkHit(
                bundle="manuals-bundle.sqlite",
                chunk_id=1,
                scope="ubuntu",
                citation="[manual:ubuntu/netplan/cli.md#Netplan CLI]",
                heading_path="Netplan CLI",
                content="Use netplan apply after editing 50-wifi.yaml on Ubuntu Server.",
                score=0.9,
            )
        ]
        history = [{"role": "user", "content": "hola previa"}]
        for concise in (False, True):
            packed = builder.build(
                question="Hola calavera! contate un chiste!",
                concise=concise,
                hits=hits,
                handoff="HANDOFF BODY from earlier turn",
                history=history,
                resume_mode="short",
                no_rag=True,
            )
            system = packed["messages"][0]["content"]
            user = packed["messages"][-1]["content"]
            self.assertEqual(packed["hits"], [])
            self.assertEqual(packed["evidence_budget"], 0)
            self.assertNotIn("EVIDENCE:", user)
            self.assertIn("HANDOFF CONTEXT:", user)
            self.assertIn("hola previa", json.dumps(packed["messages"], ensure_ascii=False))
            self.assertLessEqual(MA.token_est(system), 140)
            self.assertLessEqual(MA.token_est(system), builder.system_cap)
            self.assertNotIn("-c <scope>", system)
            self.assertNotIn("murray-ask con otro -c", system)
            self.assertIn("KB", system)
            self.assertIn("fandango3", system)
            self.assertLessEqual(packed["prompt_tokens"], 350)

    def test_llmclient_stream_chat_cancel_and_errors(self) -> None:
        hang = threading.Event()
        disconnected = threading.Event()
        mode = {"value": "hang"}

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, fmt, *args):
                return

            def do_POST(self):  # noqa: N802
                length = int(self.headers.get("Content-Length") or "0")
                if length:
                    self.rfile.read(length)
                if mode["value"] == "http500":
                    body = b'{"error":"boom"}'
                    self.send_response(500)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                    return
                if mode["value"] == "hang":
                    self.send_response(200)
                    self.send_header("Content-Type", "text/event-stream")
                    self.end_headers()
                    try:
                        self.wfile.flush()
                    except OSError:
                        disconnected.set()
                        return
                    deadline = time.monotonic() + 6.0
                    while time.monotonic() < deadline and not hang.is_set():
                        try:
                            readable, _, _ = select.select([self.connection], [], [], 0.1)
                        except (OSError, ValueError):
                            disconnected.set()
                            return
                        if readable:
                            try:
                                peek = self.connection.recv(1, socket.MSG_PEEK)
                            except OSError:
                                disconnected.set()
                                return
                            if peek == b"":
                                disconnected.set()
                                return
                    return
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.end_headers()
                payload = json.dumps({"choices": [{"delta": {"content": "Hola"}}]})
                self.wfile.write(f"data: {payload}\n\n".encode("utf-8"))
                self.wfile.write(b"data: [DONE]\n\n")
                self.wfile.flush()

        httpd = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        thread = threading.Thread(target=httpd.serve_forever, daemon=True)
        thread.start()
        try:
            cfg = self.fx.cfg()
            cfg.port = int(httpd.server_address[1])
            client = MA.LLMClient(cfg)
            messages = [{"role": "user", "content": "hola"}]

            mode["value"] = "ok"
            tokens = list(
                client.stream_chat(
                    messages, think=False, profile="normal", max_tokens=128
                )
            )
            self.assertEqual(tokens, ["Hola"])

            mode["value"] = "http500"
            with self.assertRaises(RuntimeError) as raised:
                list(
                    client.stream_chat(
                        messages, think=False, profile="normal", max_tokens=128
                    )
                )
            self.assertIn("HTTP 500", str(raised.exception))

            mode["value"] = "hang"
            cancel_event = threading.Event()
            result: dict[str, object] = {}

            def _run_cancel() -> None:
                t0 = time.monotonic()
                try:
                    result["tokens"] = list(
                        client.stream_chat(
                            messages,
                            think=False,
                            profile="normal",
                            max_tokens=128,
                            cancel_event=cancel_event,
                        )
                    )
                    result["raised"] = None
                except Exception as exc:  # noqa: BLE001
                    result["raised"] = exc
                result["elapsed"] = time.monotonic() - t0

            worker = threading.Thread(target=_run_cancel)
            worker.start()
            time.sleep(0.15)
            cancel_event.set()
            worker.join(timeout=1.5)
            self.assertFalse(worker.is_alive())
            self.assertIsNone(result.get("raised"))
            self.assertEqual(result.get("tokens"), [])
            self.assertLess(float(result.get("elapsed") or 99), 1.5)
            self.assertTrue(disconnected.wait(1.5))
        finally:
            hang.set()
            httpd.shutdown()
            httpd.server_close()

    def test_extract_and_strip_diag_tool_calls(self) -> None:
        text = (
            'antes <murray_tool>{"tool":"diag","domain":"arr","service":"prowlarr","tail":40}'
            "</murray_tool> despues"
        )
        calls = MA.extract_tool_calls(text)
        self.assertEqual(len(calls), 1)
        self.assertEqual(calls[0]["domain"], "arr")
        self.assertEqual(calls[0]["service"], "prowlarr")
        stripped = MA.strip_tool_tags(text)
        self.assertNotIn("murray_tool", stripped)
        self.assertIn("antes", stripped)
        self.assertIn("despues", stripped)
        self.assertEqual(MA.extract_tool_calls("sin tools"), [])

    def test_format_diag_for_prompt_respects_token_cap(self) -> None:
        payload = {
            "ok": True,
            "domain": "summary",
            "issues": [{"code": f"issue-{i}", "detail": "x" * 80} for i in range(40)],
            "warnings": ["w" * 40] * 20,
            "summary": {"blob": "y" * 4000},
        }
        compact = MA.format_diag_for_prompt(payload, token_cap=80)
        self.assertLessEqual(MA.token_est(compact), 80)
        self.assertTrue(compact)

    def test_cli_diag_summary_does_not_wake_llm(self) -> None:
        mock = self.fx.root / "mock-murray-diag"
        mock.write_text(
            "#!/bin/sh\n"
            "printf '%s\\n' '{\"ok\":true,\"domain\":\"summary\",\"issues\":[],\"warnings\":[]}'\n",
            encoding="utf-8",
        )
        mock.chmod(0o755)
        result = self.fx.run_cli(
            ["--diag", "summary", "--json"],
            extra_env={
                "MURRAY_DIAG_SOCK": str(self.fx.root / "missing-diag.sock"),
                "MURRAY_DIAG_BIN": str(mock),
            },
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        payload = json.loads(result.stdout)
        self.assertTrue(payload["ok"])
        self.assertEqual(payload["domain"], "summary")
        self.assertEqual(result.stderr.strip(), "")

    def test_diag_tool_loop_caps_at_three_steps(self) -> None:
        cfg = self.fx.cfg()
        builder = MA.PromptBuilder(4096)
        queries: list[str] = []

        class FakeDiag:
            def query(self, domain="summary", service=None, tail=40, include_stats=False):
                queries.append(domain)
                return {"ok": True, "domain": domain, "issues": [], "warnings": []}

        class FakeLLM:
            def __init__(self) -> None:
                self.calls = 0

            def stream_chat(self, messages, *, think, profile, max_tokens, cancel_event=None):
                self.calls += 1
                if self.calls <= 3:
                    yield '<murray_tool>{"tool":"diag","domain":"os"}</murray_tool>'
                else:
                    yield "listo"

        answer, _packed = MA.ask_llm(
            cfg,
            builder,
            FakeLLM(),  # type: ignore[arg-type]
            question="estado del host",
            concise=True,
            think=False,
            profile="normal",
            hits=[],
            handoff="",
            history=[],
            resume_mode="short",
            stream=False,
            diag_client=FakeDiag(),  # type: ignore[arg-type]
            allow_diag_tools=True,
        )
        self.assertEqual(answer, "listo")
        self.assertEqual(len(queries), 3)
        self.assertEqual(queries, ["os", "os", "os"])

    def _enable_demonioeh_env(self) -> dict[str, str]:
        run_dir = self.fx.root / "dem-run"
        state_dir = self.fx.root / "dem-state"
        env_file = self.fx.root / "dem.env"
        run_dir.mkdir(exist_ok=True)
        state_dir.mkdir(exist_ok=True)
        env_file.write_text("LLM_DEMONIOEH_ENABLED=1\n", encoding="utf-8")
        return {
            "MURRAY_DEMONIOEH_RUN_DIR": str(run_dir),
            "MURRAY_DEMONIOEH_STATE_DIR": str(state_dir),
            "ENV_FILE": str(env_file),
            "MURRAY_DEMONIOEH_SOCK": str(self.fx.root / "missing-exec.sock"),
            "MURRAY_DEMONIOEH_PYTHON": sys.executable,
        }

    def test_extract_python_exec_tool_calls_keeps_diag(self) -> None:
        text = (
            'x <murray_tool>{"tool":"diag","domain":"os"}</murray_tool> '
            '<murray_tool>{"tool":"python_exec","slug":"hello","code":"print(1)\\n","summary":"s"}</murray_tool>'
        )
        calls = MA.extract_tool_calls(text)
        self.assertEqual([c["tool"] for c in calls], ["diag", "python_exec"])
        self.assertEqual(calls[1]["slug"], "hello")
        prompt = MA.format_demonioeh_for_prompt(
            {"ok": True, "status": "executed", "run_id": "abc123", "stdout": "ok", "exit_code": 0}
        )
        self.assertIn("abc123", prompt)
        self.assertLessEqual(len(prompt), 2400)

    def test_demonioeh_client_local_fallback_status_arm(self) -> None:
        env = self._enable_demonioeh_env()
        with mock.patch.dict(os.environ, env, clear=False):
            client = MA.DemonioehClient(
                env["MURRAY_DEMONIOEH_SOCK"], allow_local_fallback=True
            )
            status = client.status()
            self.assertTrue(status["ok"])
            self.assertTrue(status["enabled"])
            self.assertFalse(status["armed"])
            armed = client.arm("supervised", ttl_sec=120, armed_by="cli")
            self.assertTrue(armed["ok"])
            self.assertEqual(armed["mode"], "supervised")
            live = MA.live_demonioeh_mode(client)
            self.assertEqual(live, "supervised")
            client.disarm(reason="cli")
            self.assertEqual(MA.live_demonioeh_mode(client), "off")

        blocked = MA.DemonioehClient(
            str(self.fx.root / "no-sock"), allow_local_fallback=False
        )
        with self.assertRaises(RuntimeError) as ctx:
            blocked.status()
        self.assertIn("demonioeh_unavailable", str(ctx.exception))

    def test_supervised_loop_approve_and_reject(self) -> None:
        env = self._enable_demonioeh_env()
        cfg = self.fx.cfg()
        builder = MA.PromptBuilder(4096)
        code = "print('demonioeh-ok')\n"
        tool = (
            '<murray_tool>{"tool":"python_exec","slug":"hello","summary":"safe","code":'
            + json.dumps(code)
            + "}</murray_tool>"
        )

        class FakeLLM:
            def __init__(self) -> None:
                self.calls = 0

            def stream_chat(self, messages, *, think, profile, max_tokens, cancel_event=None):
                self.calls += 1
                if self.calls == 1:
                    yield tool
                else:
                    yield "aprobado"

        with mock.patch.dict(os.environ, env, clear=False):
            client = MA.DemonioehClient(env["MURRAY_DEMONIOEH_SOCK"], allow_local_fallback=True)
            client.arm("supervised", ttl_sec=120)
            answer, packed = MA.ask_llm(
                cfg,
                builder,
                FakeLLM(),  # type: ignore[arg-type]
                question="corre el script",
                concise=True,
                think=False,
                profile="normal",
                hits=[],
                handoff="",
                history=[],
                resume_mode="short",
                stream=False,
                demonioeh_client=client,
                demonioeh_mode="supervised",
                input_fn=lambda _prompt: "A",
            )
            self.assertEqual(answer, "aprobado")
            self.assertIn("TOOL RESULTS:", packed["messages"][-1]["content"])
            self.assertIn("conquistar el mundo", packed["messages"][0]["content"])

            class FakeLLMReject(FakeLLM):
                def stream_chat(self, messages, *, think, profile, max_tokens, cancel_event=None):
                    self.calls += 1
                    if self.calls == 1:
                        yield tool
                    else:
                        yield "rechazado"

            answer, _packed = MA.ask_llm(
                cfg,
                builder,
                FakeLLMReject(),  # type: ignore[arg-type]
                question="no lo corras",
                concise=True,
                think=False,
                profile="normal",
                hits=[],
                handoff="",
                history=[],
                resume_mode="short",
                stream=False,
                demonioeh_client=client,
                demonioeh_mode="supervised",
                input_fn=lambda _prompt: "R",
            )
            self.assertEqual(answer, "rechazado")

    def test_unchained_loop_multistep(self) -> None:
        env = self._enable_demonioeh_env()
        cfg = self.fx.cfg()
        builder = MA.PromptBuilder(4096)
        tool = '<murray_tool>{"tool":"python_exec","slug":"hello","code":"print(\'u-ok\')\\n"}</murray_tool>'

        class FakeLLM:
            def __init__(self) -> None:
                self.calls = 0

            def stream_chat(self, messages, *, think, profile, max_tokens, cancel_event=None):
                self.calls += 1
                if self.calls <= 2:
                    yield tool
                else:
                    yield "listo-unchained"

        with mock.patch.dict(os.environ, env, clear=False):
            client = MA.DemonioehClient(env["MURRAY_DEMONIOEH_SOCK"], allow_local_fallback=True)
            client.arm("unchained", ttl_sec=120)
            answer, packed = MA.ask_llm(
                cfg,
                builder,
                FakeLLM(),  # type: ignore[arg-type]
                question="itera",
                concise=True,
                think=False,
                profile="normal",
                hits=[],
                handoff="",
                history=[],
                resume_mode="short",
                stream=False,
                demonioeh_client=client,
                demonioeh_mode="unchained",
            )
            self.assertEqual(answer, "listo-unchained")
            self.assertIn("u-ok", packed["messages"][-1]["content"])

    def test_repl_demonioeh_status_arm_disarm(self) -> None:
        env = self._enable_demonioeh_env()
        with mock.patch.dict(os.environ, {**self.fx.env, **env}, clear=False):
            cfg = MA.Config.from_env()
            retriever = MA.Retriever(cfg, json_mode=True, lazy_embedder=True)
            store = MA.HandoffStore(cfg.handoffs_dir)
            builder = MA.PromptBuilder(4096)
            client = MA.LLMClient(cfg)
            quips = MA.QuipRotator(
                cfg.quip_state, fallback_state_file=cfg.sessions_dir / ".quip-idx"
            )
            sessions = MA.SessionStore(cfg.sessions_dir)
            state = MA.SessionState(session_id="repl-demonioeh")
            args = argparse.Namespace(
                resume="none",
                context=None,
                concise=True,
                quiet_lore=True,
                no_quips=True,
                status_date=None,
                fresh=False,
                solo=False,
                think=False,
                show_sources=False,
                allow_diag_tools=False,
                demonioeh=None,
                demonioeh_ttl=1800,
                demonioeh_sock=env["MURRAY_DEMONIOEH_SOCK"],
            )
            lines = iter(
                [
                    "/demonioeh status",
                    "/demonioeh arm supervised 120",
                    "/demonioeh runs",
                    "/demonioeh disarm",
                    "/quit",
                ]
            )
            buf = io.StringIO()
            with mock.patch("sys.stdin.isatty", return_value=False):
                with mock.patch("builtins.input", side_effect=lambda *_a, **_k: next(lines)):
                    with mock.patch("sys.stdout", buf):
                        rc = MA.run_repl(
                            cfg, args, retriever, store, builder, client, quips, sessions, state
                        )
            self.assertEqual(rc, 0)
            out = buf.getvalue()
            self.assertIn('"armed": false', out)
            self.assertIn('"mode": "supervised"', out)


if __name__ == "__main__":
    suite = unittest.defaultTestLoader.loadTestsFromTestCase(MurrayAskTests)
    result = unittest.TextTestRunner(verbosity=2).run(suite)
    print(f"{result.testsRun - len(result.failures) - len(result.errors)} PASS / {len(result.failures) + len(result.errors)} FAIL")
    sys.exit(0 if result.wasSuccessful() else 1)
