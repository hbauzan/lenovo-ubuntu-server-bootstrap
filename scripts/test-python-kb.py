#!/usr/bin/env python3
"""Deterministic offline tests for the Phase 6 Python 3.14 KB pipeline."""
from __future__ import annotations

import hashlib
import importlib.util
import json
import os
import sqlite3
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

REPO_ROOT = Path(__file__).resolve().parent.parent
KB_BUILDER = REPO_ROOT / "kb-builder"
SCRIPTS = REPO_ROOT / "scripts"
PYTHON_MANIFEST = KB_BUILDER / "python-manifest.yml"
HARD_CAP_BYTES = 20 * 1024 * 1024 * 1024
CANONICAL_MANUAL_SCOPES = [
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


def load_module(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"cannot load {path}")
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def parse_simple_yaml(path: Path) -> dict:
    """Minimal YAML subset loader for the pinned catalog (stdlib only)."""
    data: dict = {}
    current_list: str | None = None
    current_map_list: str | None = None
    current_item: dict | None = None
    for raw in path.read_text(encoding="utf-8").splitlines():
        if not raw.strip() or raw.lstrip().startswith("#"):
            continue
        indent = len(raw) - len(raw.lstrip(" "))
        line = raw.strip()
        if indent == 0 and line.endswith(":") and ":" == line[-1] and line.count(":") == 1:
            key = line[:-1]
            data[key] = []
            current_list = None
            current_map_list = key
            current_item = None
            continue
        if indent == 0 and ":" in line:
            key, value = line.split(":", 1)
            value = value.strip().strip('"')
            if value == "":
                data[key] = []
                current_list = key
                current_map_list = None
                current_item = None
            else:
                if value.isdigit():
                    data[key] = int(value)
                else:
                    data[key] = value
                current_list = None
                current_map_list = None
                current_item = None
            continue
        if line.startswith("- ") and current_map_list and indent == 2 and ":" in line:
            current_item = {}
            data[current_map_list].append(current_item)
            rest = line[2:]
            key, value = rest.split(":", 1)
            current_item[key.strip()] = value.strip().strip('"')
            continue
        if line.startswith("- ") and current_map_list and indent == 2:
            data[current_map_list].append(line[2:].strip().strip('"'))
            current_item = None
            continue
        if line.startswith("- ") and current_list:
            data[current_list].append(line[2:].strip().strip('"'))
            continue
        if current_item is not None and ":" in line:
            key, value = line.split(":", 1)
            parsed: object = value.strip().strip('"')
            if isinstance(parsed, str) and parsed.startswith("[") and parsed.endswith("]"):
                inner = parsed[1:-1].strip()
                parsed = [part.strip() for part in inner.split(",") if part.strip()] if inner else []
            current_item[key.strip()] = parsed
            continue
        if current_map_list and line.startswith("- ") is False and ":" in line and indent >= 2:
            if current_item is None:
                current_item = {}
                data[current_map_list].append(current_item)
            key, value = line.split(":", 1)
            current_item[key.strip()] = value.strip().strip('"')
    return data


def write_harvest(root: Path) -> None:
    stdlib = root / "python-stdlib"
    sysadmin = root / "python-sysadmin"
    stdlib.mkdir(parents=True)
    sysadmin.mkdir(parents=True)
    (stdlib / "subprocess.rst").write_text(
        "# subprocess\n\n"
        "The subprocess module allows you to spawn new processes, connect to their "
        "input/output/error pipes, and obtain their return codes. Use subprocess.run.\n",
        encoding="utf-8",
    )
    (stdlib / "sqlite3.rst").write_text(
        "# sqlite3\n\n"
        "sqlite3 is the DB-API 2.0 interface for SQLite databases. Call sqlite3.connect "
        "and execute parameterized SQL.\n",
        encoding="utf-8",
    )
    (stdlib / "http.client.rst").write_text(
        "# http.client\n\n"
        "http.client implements HTTP and HTTPS protocol clients via HTTPConnection.\n",
        encoding="utf-8",
    )
    (stdlib / "socket.rst").write_text(
        "# socket\n\n"
        "The socket module provides low-level networking sockets for TCP and Unix.\n",
        encoding="utf-8",
    )
    (stdlib / "pathlib.rst").write_text(
        "# pathlib\n\n"
        "pathlib offers Path objects for filesystem paths with read_text and write_text.\n",
        encoding="utf-8",
    )
    (sysadmin / "venv.rst").write_text(
        "# venv\n\n"
        "The venv module creates isolated Python environments. On fandango3 the KB "
        "runtime lives in /opt/murray-kb-venv and stays stdlib-first.\n",
        encoding="utf-8",
    )


def run_cmd(args: list[str], cwd: Path | None = None, env: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
    merged = os.environ.copy()
    if env:
        merged.update(env)
    return subprocess.run(
        args,
        cwd=str(cwd or REPO_ROOT),
        env=merged,
        check=False,
        capture_output=True,
        text=True,
    )


def build_python_bundle(harvest: Path, db_path: Path) -> dict:
    proc = run_cmd(
        [
            sys.executable,
            "-B",
            str(KB_BUILDER / "build_index.py"),
            "--harvest",
            str(harvest),
            "--db",
            str(db_path),
            "--bundle-id",
            "python-core",
            "--no-vectors",
        ]
    )
    if proc.returncode != 0:
        raise AssertionError(f"build_index failed: {proc.stderr or proc.stdout}")
    manifest_path = db_path.parent / "manifest.json"
    return json.loads(manifest_path.read_text(encoding="utf-8"))


def compress_release(sqlite_path: Path, release_dir: Path) -> None:
    release_dir.mkdir(parents=True, exist_ok=True)
    zst = release_dir / "python-bundle.sqlite.zst"
    proc = run_cmd(["zstd", "-q", "-T1", "-f", str(sqlite_path), "-o", str(zst)])
    if proc.returncode != 0:
        raise AssertionError(f"zstd failed: {proc.stderr}")
    manifest_src = sqlite_path.parent / "manifest.json"
    manifest_dst = release_dir / "manifest.json"
    manifest_dst.write_text(manifest_src.read_text(encoding="utf-8"), encoding="utf-8")
    sums = release_dir / "SHA256SUMS"
    sums.write_text(
        f"{sha256_file(zst)}  python-bundle.sqlite.zst\n"
        f"{sha256_file(manifest_dst)}  manifest.json\n",
        encoding="utf-8",
    )


class PythonKbTests(unittest.TestCase):
    def test_python_manifest_schema(self) -> None:
        self.assertTrue(PYTHON_MANIFEST.is_file())
        manifest = parse_simple_yaml(PYTHON_MANIFEST)
        self.assertEqual(manifest.get("schema_version"), 1)
        self.assertEqual(manifest.get("bundle_id"), "python-core")
        self.assertLessEqual(int(manifest.get("hard_cap_bytes") or 0), HARD_CAP_BYTES)
        scopes = manifest.get("canonical_scopes") or []
        self.assertIn("python-stdlib", scopes)
        self.assertIn("python-sysadmin", scopes)
        git_sources = manifest.get("git_sources") or []
        self.assertTrue(git_sources)
        joined = json.dumps(git_sources)
        self.assertIn("Doc/library", joined)
        self.assertIn("Doc/howto", joined)
        self.assertIn("Doc/reference", joined)
        self.assertIn("3.14", joined)

    def test_synthetic_build_dynamic_scopes_and_verify(self) -> None:
        with tempfile.TemporaryDirectory(prefix="python-kb-build-") as tmp:
            root = Path(tmp)
            harvest = root / "harvest"
            out = root / "out"
            harvest.mkdir()
            out.mkdir()
            write_harvest(harvest)
            db_path = out / "python-bundle.sqlite"
            manifest = build_python_bundle(harvest, db_path)
            self.assertEqual(manifest.get("bundle_id"), "python-core")
            self.assertEqual(manifest.get("scopes"), ["python-stdlib", "python-sysadmin"])
            self.assertNotEqual(manifest.get("scopes"), CANONICAL_MANUAL_SCOPES)
            self.assertTrue(db_path.is_file())
            self.assertFalse(db_path.with_name(db_path.name + ".tmp").exists())

            con = sqlite3.connect(str(db_path))
            citations = [row[0] for row in con.execute("SELECT citation FROM chunks")]
            con.close()
            self.assertTrue(citations)
            self.assertFalse(any("python-stdlib/python-stdlib/" in c for c in citations))
            self.assertFalse(any("python-sysadmin/python-sysadmin/" in c for c in citations))

            verify = run_cmd(
                [
                    sys.executable,
                    "-B",
                    str(KB_BUILDER / "verify_bundle.py"),
                    "--db",
                    str(db_path),
                    "--harvest",
                    str(harvest),
                    "--profile",
                    "auto",
                    "--no-vectors",
                ]
            )
            self.assertEqual(verify.returncode, 0, verify.stderr or verify.stdout)
            self.assertIn("[verify] PASS", verify.stdout)
            self.assertIn("profile=python", verify.stdout)

    def test_write_lock_python_zst_and_sha256sums_fallback(self) -> None:
        with tempfile.TemporaryDirectory(prefix="python-kb-lock-") as tmp:
            root = Path(tmp)
            harvest = root / "harvest"
            out = root / "out"
            harvest.mkdir()
            out.mkdir()
            write_harvest(harvest)
            db_path = out / "python-bundle.sqlite"
            build_python_bundle(harvest, db_path)
            release = root / "release"
            compress_release(db_path, release)
            lock_with_zst = root / "python-lock-zst.json"
            proc = run_cmd(
                [
                    sys.executable,
                    "-B",
                    str(KB_BUILDER / "write_lock.py"),
                    "--manifest",
                    str(release / "manifest.json"),
                    "--zst",
                    str(release / "python-bundle.sqlite.zst"),
                    "--sha256sums",
                    str(release / "SHA256SUMS"),
                    "--release-tag",
                    "python-v2026.12.31",
                    "--out",
                    str(lock_with_zst),
                ]
            )
            self.assertEqual(proc.returncode, 0, proc.stderr or proc.stdout)
            lock = json.loads(lock_with_zst.read_text(encoding="utf-8"))
            self.assertEqual(lock.get("bundle_id"), "python-core")
            self.assertEqual(lock.get("zst_sha256"), sha256_file(release / "python-bundle.sqlite.zst"))

            lock_fallback = root / "python-lock-fallback.json"
            proc = run_cmd(
                [
                    sys.executable,
                    "-B",
                    str(KB_BUILDER / "write_lock.py"),
                    "--manifest",
                    str(release / "manifest.json"),
                    "--sha256sums",
                    str(release / "SHA256SUMS"),
                    "--release-tag",
                    "python-v2026.12.31",
                    "--out",
                    str(lock_fallback),
                ]
            )
            self.assertEqual(proc.returncode, 0, proc.stderr or proc.stdout)
            fallback = json.loads(lock_fallback.read_text(encoding="utf-8"))
            self.assertEqual(fallback.get("zst_sha256"), sha256_file(release / "python-bundle.sqlite.zst"))

    def test_retriever_discovers_python_scopes(self) -> None:
        ma = load_module("murray_ask_python_kb", SCRIPTS / "murray-ask.py")
        with tempfile.TemporaryDirectory(prefix="python-kb-retriever-") as tmp:
            root = Path(tmp)
            harvest = root / "harvest"
            out = root / "out"
            ai_root = root / "ai-kb"
            db_dir = ai_root / "db"
            kb_dir = root / "kb"
            harvest.mkdir()
            out.mkdir()
            db_dir.mkdir(parents=True)
            kb_dir.mkdir()
            (kb_dir / "INDEX.md").write_text("# Index\n", encoding="utf-8")
            write_harvest(harvest)
            built = out / "python-bundle.sqlite"
            build_python_bundle(harvest, built)
            (db_dir / "python-bundle.sqlite").write_bytes(built.read_bytes())

            local_db = db_dir / "local-state.sqlite"
            con = sqlite3.connect(str(local_db))
            con.executescript(
                """
                CREATE TABLE bundle_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
                CREATE TABLE documents (
                  doc_id INTEGER PRIMARY KEY, bundle_id TEXT NOT NULL, scope TEXT NOT NULL,
                  source_name TEXT NOT NULL, rel_path TEXT NOT NULL, title TEXT NOT NULL,
                  source_ref TEXT NOT NULL, UNIQUE(bundle_id, scope, rel_path)
                );
                CREATE TABLE chunks (
                  chunk_id INTEGER PRIMARY KEY, doc_id INTEGER NOT NULL, scope TEXT NOT NULL,
                  heading_path TEXT NOT NULL, chunk_index INTEGER NOT NULL, token_est INTEGER NOT NULL,
                  content TEXT NOT NULL, citation TEXT NOT NULL
                );
                CREATE VIRTUAL TABLE chunks_fts USING fts5(
                  heading_path, content, scope UNINDEXED, citation UNINDEXED,
                  content='chunks', content_rowid='chunk_id',
                  tokenize='unicode61 remove_diacritics 2'
                );
                CREATE TRIGGER chunks_ai AFTER INSERT ON chunks BEGIN
                  INSERT INTO chunks_fts(rowid, heading_path, content, scope, citation)
                  VALUES (new.chunk_id, new.heading_path, new.content, new.scope, new.citation);
                END;
                """
            )
            con.execute("INSERT INTO bundle_meta(key, value) VALUES ('schema_version', '1')")
            con.execute("INSERT INTO bundle_meta(key, value) VALUES ('bundle_id', 'local-state')")
            con.execute(
                """
                INSERT INTO documents(bundle_id, scope, source_name, rel_path, title, source_ref)
                VALUES ('local-state', 'fandango3', 'INDEX.md', 'INDEX.md', 'Index', 'kb')
                """
            )
            con.execute(
                """
                INSERT INTO chunks(doc_id, scope, heading_path, chunk_index, token_est, content, citation)
                VALUES (1, 'fandango3', 'Index', 0, 4, 'fandango3 curated index', '[kb:INDEX.md#Index]')
                """
            )
            con.commit()
            con.close()

            env = {
                "AI_ROOT": str(ai_root),
                "MURRAY_KB_DIR": str(kb_dir),
                "MURRAY_SILENT_LORE": "1",
            }
            with mock.patch.dict(os.environ, env, clear=False):
                cfg = ma.Config.from_env()
                retriever = ma.Retriever(cfg, json_mode=True, lazy_embedder=True)
                handles = retriever.discover()
                names = sorted(h.path.name for h in handles)
                self.assertIn("python-bundle.sqlite", names)
                self.assertIn("local-state.sqlite", names)
                scopes = retriever.available_scopes()
                self.assertIn("python-stdlib", scopes)
                self.assertIn("python-sysadmin", scopes)
                stdlib_hits = retriever.search("subprocess spawn processes", retriever.parse_scopes("python-stdlib"))
                self.assertTrue(stdlib_hits)
                self.assertTrue(all(hit.scope == "python-stdlib" for hit in stdlib_hits))
                sysadmin_hits = retriever.search("murray-kb-venv stdlib-first", retriever.parse_scopes("python-sysadmin"))
                self.assertTrue(sysadmin_hits)
                self.assertTrue(all(hit.scope == "python-sysadmin" for hit in sysadmin_hits))
                retriever.close()

    def test_murray_kb_sync_help_and_offline_python_install(self) -> None:
        help_proc = run_cmd(["bash", str(SCRIPTS / "murray-kb-sync.sh"), "--help"])
        self.assertEqual(help_proc.returncode, 0, help_proc.stderr)
        self.assertIn("--with-python", help_proc.stdout)
        self.assertIn("--python-only", help_proc.stdout)

        with tempfile.TemporaryDirectory(prefix="python-kb-sync-") as tmp:
            root = Path(tmp)
            harvest = root / "harvest"
            out = root / "out"
            release = root / "release"
            ai_root = root / "ai-kb"
            kb_dir = root / "kb"
            harvest.mkdir()
            out.mkdir()
            kb_dir.mkdir()
            (kb_dir / "INDEX.md").write_text("# Index\n\nlocal fixture\n", encoding="utf-8")
            write_harvest(harvest)
            db_path = out / "python-bundle.sqlite"
            build_python_bundle(harvest, db_path)
            compress_release(db_path, release)

            env = {
                "AI_ROOT": str(ai_root),
                "KB_DIR": str(kb_dir),
                "STACK_DIR": str(root / "missing-stack"),
                "MURRAY_KB_PYTHON": sys.executable,
                "PYTHON_RELEASE_DIR": str(release),
                "SKIP_EMBED_MODELS": "1",
            }
            proc = run_cmd(["bash", str(SCRIPTS / "murray-kb-sync.sh"), "--python-only"], env=env)
            self.assertEqual(proc.returncode, 0, proc.stderr or proc.stdout)
            installed = ai_root / "db" / "python-bundle.sqlite"
            manifest = ai_root / "db" / "python-manifest.json"
            self.assertTrue(installed.is_file())
            self.assertTrue(manifest.is_file())
            self.assertFalse((ai_root / "db" / ".staging").exists())
            payload = json.loads(manifest.read_text(encoding="utf-8"))
            self.assertEqual(payload.get("bundle_id"), "python-core")

            bad_release = root / "bad-release"
            compress_release(db_path, bad_release)
            (bad_release / "SHA256SUMS").write_text(
                "0" * 64 + "  python-bundle.sqlite.zst\n" + "0" * 64 + "  manifest.json\n",
                encoding="utf-8",
            )
            bad_root = root / "ai-kb-bad"
            bad_env = dict(env)
            bad_env["AI_ROOT"] = str(bad_root)
            bad_env["PYTHON_RELEASE_DIR"] = str(bad_release)
            bad = run_cmd(["bash", str(SCRIPTS / "murray-kb-sync.sh"), "--python-only"], env=bad_env)
            self.assertNotEqual(bad.returncode, 0)
            self.assertFalse((bad_root / "db" / "python-bundle.sqlite").exists())

            cap_root = root / "ai-kb-cap"
            cap_db = cap_root / "db"
            cap_db.mkdir(parents=True)
            planted = cap_db / "manuals-bundle.sqlite"
            with planted.open("wb") as fh:
                fh.truncate(HARD_CAP_BYTES)
            cap_env = dict(env)
            cap_env["AI_ROOT"] = str(cap_root)
            cap = run_cmd(["bash", str(SCRIPTS / "murray-kb-sync.sh"), "--python-only"], env=cap_env)
            self.assertNotEqual(cap.returncode, 0)
            self.assertIn("20 GB cap", cap.stderr)
            self.assertFalse((cap_db / "python-bundle.sqlite").exists())

            with_python_root = root / "ai-kb-with"
            manuals_release = root / "manuals-release"
            manuals_release.mkdir()
            manuals_sqlite = root / "manuals-bundle.sqlite"
            # Minimal manuals sqlite is unnecessary: --with-python still syncs manuals.
            # Provide a tiny valid zstd payload with matching SHA256SUMS.
            dummy = root / "dummy-manuals.sqlite"
            dummy.write_bytes(b"manuals-fixture-bytes")
            zstd = run_cmd(["zstd", "-q", "-T1", "-f", str(dummy), "-o", str(manuals_release / "manuals-bundle.sqlite.zst")])
            self.assertEqual(zstd.returncode, 0, zstd.stderr)
            (manuals_release / "manifest.json").write_text('{"bundle_id":"manuals-core"}\n', encoding="utf-8")
            (manuals_release / "SHA256SUMS").write_text(
                f"{sha256_file(manuals_release / 'manuals-bundle.sqlite.zst')}  manuals-bundle.sqlite.zst\n"
                f"{sha256_file(manuals_release / 'manifest.json')}  manifest.json\n",
                encoding="utf-8",
            )
            with_env = dict(env)
            with_env["AI_ROOT"] = str(with_python_root)
            with_env["MANUALS_RELEASE_DIR"] = str(manuals_release)
            with_proc = run_cmd(["bash", str(SCRIPTS / "murray-kb-sync.sh"), "--with-python"], env=with_env)
            self.assertEqual(with_proc.returncode, 0, with_proc.stderr or with_proc.stdout)
            self.assertTrue((with_python_root / "db" / "manuals-bundle.sqlite").is_file())
            self.assertTrue((with_python_root / "db" / "python-bundle.sqlite").is_file())
            self.assertTrue((with_python_root / "db" / "python-manifest.json").is_file())
            del manuals_sqlite

    def test_refresh_offline_kb_dry_run_default_and_python(self) -> None:
        before = run_cmd(["git", "status", "--porcelain"])
        default = run_cmd(["bash", str(SCRIPTS / "refresh-offline-kb.sh"), "--dry-run"])
        self.assertEqual(default.returncode, 0, default.stderr or default.stdout)
        default_blob = default.stdout + default.stderr
        self.assertIn("manuals-lock.json", default_blob)
        self.assertIn("kb-v", default_blob)
        self.assertIn("DRY-RUN", default_blob)

        python = run_cmd(["bash", str(SCRIPTS / "refresh-offline-kb.sh"), "--bundle", "python", "--dry-run"])
        self.assertEqual(python.returncode, 0, python.stderr or python.stdout)
        python_blob = python.stdout + python.stderr
        self.assertIn("python-manifest.yml", python_blob)
        self.assertIn("python-lock.json", python_blob)
        self.assertIn("python-v", python_blob)
        self.assertIn("murray-kb-sync --with-python", python_blob)

        after = run_cmd(["git", "status", "--porcelain"])
        self.assertEqual(before.stdout, after.stdout)


if __name__ == "__main__":
    suite = unittest.defaultTestLoader.loadTestsFromTestCase(PythonKbTests)
    result = unittest.TextTestRunner(verbosity=2).run(suite)
    failed = len(result.failures) + len(result.errors)
    print(f"{result.testsRun - failed} PASS / {failed} FAIL")
    sys.exit(0 if result.wasSuccessful() else 1)
