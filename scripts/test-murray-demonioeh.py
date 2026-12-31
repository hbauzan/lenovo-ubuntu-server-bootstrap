#!/usr/bin/env python3
"""Offline deterministic tests for Murray Super Demonioeh."""
from __future__ import annotations

import importlib.util
import json
import os
import socket
import stat
import subprocess
import sys
import tempfile
import time
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
ENGINE = REPO_ROOT / "scripts" / "murray-demonioeh.py"
BROKER = REPO_ROOT / "scripts" / "murray-demonioeh-exec.sh"

MEDIA_PASS = "SuperSecretMediaPass99"
PROWLARR_KEY = "prowlarrdeadbeef0123456789abcdef"
BEARER = "BearerTokenLeakValue55"
PEM_BODY = "MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC7FAKESECRETTESTKEYMATERIAL0123456789"


def load_engine():
    spec = importlib.util.spec_from_file_location("murray_demonioeh", ENGINE)
    if spec is None or spec.loader is None:
        raise RuntimeError("cannot load murray-demonioeh.py")
    mod = importlib.util.module_from_spec(spec)
    sys.modules["murray_demonioeh"] = mod
    spec.loader.exec_module(mod)
    return mod


MD = load_engine()


class Fixture:
    def __init__(self, enabled: bool = True) -> None:
        self.tmp = tempfile.TemporaryDirectory(prefix="murray-demonioeh-")
        self.root = Path(self.tmp.name)
        self.run_dir = self.root / "run"
        self.state_dir = self.root / "state"
        self.env_file = self.root / ".env"
        self.backup_env = self.root / "backup.env"
        self.config_root = self.root / "config"
        self.run_dir.mkdir()
        self.state_dir.mkdir()
        (self.config_root / "prowlarr").mkdir(parents=True)
        self.env_file.write_text(
            f"LLM_DEMONIOEH_ENABLED={'1' if enabled else '0'}\nMEDIA_PASS={MEDIA_PASS}\n",
            encoding="utf-8",
        )
        self.backup_env.write_text("BACKUP_ENCRYPTION_KEY=BackupEncryptionKey77\n", encoding="utf-8")
        (self.config_root / "prowlarr" / "config.xml").write_text(
            f"<Config><ApiKey>{PROWLARR_KEY}</ApiKey></Config>\n",
            encoding="utf-8",
        )
        self.cfg = MD.DemonioehConfig(
            run_dir=self.run_dir,
            state_dir=self.state_dir,
            env_file=self.env_file,
            backup_env=self.backup_env,
            config_root=self.config_root,
            python_bin=sys.executable,
            enabled_override=enabled,
        )
        self.engine = MD.DemonioehEngine(self.cfg)

    def close(self) -> None:
        self.tmp.cleanup()

    def env(self) -> dict[str, str]:
        env = os.environ.copy()
        env.update(
            {
                "MURRAY_DEMONIOEH_RUN_DIR": str(self.run_dir),
                "MURRAY_DEMONIOEH_STATE_DIR": str(self.state_dir),
                "ENV_FILE": str(self.env_file),
                "BACKUP_ENV": str(self.backup_env),
                "CONFIG_ROOT": str(self.config_root),
                "MURRAY_DEMONIOEH_PYTHON": sys.executable,
                "MURRAY_DEMONIOEH_BIN": str(ENGINE),
                "LLM_DEMONIOEH_ENABLED": "1" if self.cfg.enabled_override else "0",
            }
        )
        return env


SAFE_CODE = "print('demonioeh-ok')\n"
SSH_CODE = "open('/etc/ssh/sshd_config','w').write('x')\n"
NET_CODE = "open('/etc/netplan/99-bad.yaml','w').write('x')\n"
DISK_CODE = "import os\nos.system('mkfs.ext4 /dev/sda1')\n"
RM_CODE = "import shutil\nshutil.rmtree('/')\n"


class DemonioehTests(unittest.TestCase):
    def setUp(self) -> None:
        self.fx = Fixture(enabled=True)

    def tearDown(self) -> None:
        self.fx.close()

    def test_disabled_by_default(self) -> None:
        fx = Fixture(enabled=False)
        try:
            status = fx.engine.status()
            self.assertTrue(status["ok"])
            self.assertFalse(status["enabled"])
            self.assertFalse(status["armed"])
            with self.assertRaises(MD.DemonioehError) as ctx:
                fx.engine.arm("supervised")
            self.assertEqual(ctx.exception.code, "demonioeh_disabled")
            with self.assertRaises(MD.DemonioehError) as ctx:
                fx.engine.propose("x", SAFE_CODE)
            self.assertEqual(ctx.exception.code, "demonioeh_disabled")
            with self.assertRaises(MD.DemonioehError) as ctx:
                fx.engine.run("x", SAFE_CODE)
            self.assertEqual(ctx.exception.code, "demonioeh_disabled")
        finally:
            fx.close()

    def test_arm_disarm_and_ttl_expiry(self) -> None:
        armed = self.fx.engine.arm("supervised", ttl_sec=120)
        self.assertTrue(armed["ok"])
        self.assertEqual(armed["mode"], "supervised")
        status = self.fx.engine.status()
        self.assertTrue(status["armed"])
        self.fx.engine.disarm()
        self.assertFalse(self.fx.engine.status()["armed"])

        self.fx.engine.arm("unchained", ttl_sec=60)
        arm_path = self.fx.run_dir / "arm.json"
        payload = json.loads(arm_path.read_text(encoding="utf-8"))
        payload["expires_at_utc"] = (datetime.now(timezone.utc) - timedelta(seconds=5)).strftime(
            "%Y-%m-%dT%H:%M:%SZ"
        )
        arm_path.write_text(json.dumps(payload), encoding="utf-8")
        expired = self.fx.engine.status()
        self.assertFalse(expired["armed"])
        self.assertEqual(expired["mode"], "off")

    def test_py_compile_rejects_syntax_error(self) -> None:
        self.fx.engine.arm("supervised")
        with self.assertRaises(MD.DemonioehError) as ctx:
            self.fx.engine.propose("bad", "def oops(\n")
        self.assertEqual(ctx.exception.code, "py_compile_failed")

    def test_circuit_breakers_block_and_override(self) -> None:
        self.fx.engine.arm("unchained")
        cases = {
            "ssh_lockout": SSH_CODE,
            "network_lockout": NET_CODE,
            "disk_format": DISK_CODE,
            "destructive_delete": RM_CODE,
        }
        for name, code in cases.items():
            safety = MD.check_script_safety(code)
            self.assertIn(name, safety["breaker_hits"], name)
            with self.assertRaises(MD.DemonioehError) as ctx:
                self.fx.engine.run(name, code)
            self.assertEqual(ctx.exception.code, "blocked_by_circuit_breaker")
            with self.assertRaises(MD.DemonioehError) as ctx:
                self.fx.engine.propose(name, code)
            self.assertEqual(ctx.exception.code, "blocked_by_circuit_breaker")
        audit = (self.fx.state_dir / "audit.jsonl").read_text(encoding="utf-8")
        self.assertIn("blocked_by_circuit_breaker", audit)
        harmless = "print('override-ok')\n# mkfs mention only in comment is still blocked unless override\n"
        # override path uses a blocked disk_format snippet that only prints, still matches regex
        blocked = "print('would-format')\n# mkfs\n"
        result = self.fx.engine.run("ovr", blocked, override_circuit_breaker=True)
        self.assertEqual(result["exit_code"], 0)
        self.assertIn("would-format", result["stdout"])
        del harmless

    def test_supervised_propose_approve_reject_and_toctou(self) -> None:
        self.fx.engine.arm("supervised")
        with self.assertRaises(MD.DemonioehError) as ctx:
            self.fx.engine.run("nope", SAFE_CODE)
        self.assertEqual(ctx.exception.code, "requires_approval_use_propose")
        proposal = self.fx.engine.propose("hello", SAFE_CODE, summary="safe")
        self.assertEqual(proposal["status"], "pending_approval")
        script = Path(proposal["script_path"])
        self.assertTrue(script.is_file())
        pending = self.fx.state_dir / "pending" / f"{proposal['proposal_id']}.json"
        self.assertTrue(pending.is_file())
        executed = self.fx.engine.approve(proposal["proposal_id"])
        self.assertEqual(executed["exit_code"], 0)
        self.assertIn("demonioeh-ok", executed["stdout"])

        proposal2 = self.fx.engine.propose("hello2", SAFE_CODE)
        Path(proposal2["script_path"]).write_text("print('tampered')\n", encoding="utf-8")
        with self.assertRaises(MD.DemonioehError) as ctx:
            self.fx.engine.approve(proposal2["proposal_id"])
        self.assertEqual(ctx.exception.code, "script_tampered")

        proposal3 = self.fx.engine.propose("hello3", SAFE_CODE)
        rejected = self.fx.engine.reject(proposal3["proposal_id"], reason="no")
        self.assertEqual(rejected["status"], "rejected")
        audit = (self.fx.state_dir / "audit.jsonl").read_text(encoding="utf-8")
        self.assertIn('"event": "reject"', audit)

    def test_unchained_run_executes_and_audits(self) -> None:
        self.fx.engine.arm("unchained")
        result = self.fx.engine.run("hello", SAFE_CODE)
        self.assertEqual(result["exit_code"], 0)
        self.assertEqual(result["stdout"].strip(), "demonioeh-ok")
        audit = (self.fx.state_dir / "audit.jsonl").read_text(encoding="utf-8")
        self.assertIn('"event": "execute"', audit)

    def test_timeout_kills_long_script(self) -> None:
        self.fx.engine.arm("unchained")
        started = time.monotonic()
        result = self.fx.engine.run("sleepy", "import time\ntime.sleep(10)\n", timeout_sec=1)
        elapsed = time.monotonic() - started
        self.assertTrue(result["timed_out"])
        self.assertEqual(result["exit_code"], -9)
        self.assertLess(elapsed, 5.0)

    def test_secret_scrubbing_in_output_and_audit(self) -> None:
        self.fx.engine.arm("unchained")
        code = (
            "print('MEDIA_PASS=' + %r)\n"
            "print('<ApiKey>%s</ApiKey>')\n"
            "print('Authorization: Bearer %s')\n"
            "print('-----BEGIN PRIVATE KEY-----')\n"
            "print(%r)\n"
            "print('-----END PRIVATE KEY-----')\n"
        ) % (MEDIA_PASS, PROWLARR_KEY, BEARER, PEM_BODY)
        result = self.fx.engine.run("leak", code)
        blob = result["stdout"] + result["stderr"]
        for needle in (MEDIA_PASS, PROWLARR_KEY, BEARER, PEM_BODY):
            self.assertNotIn(needle, blob)
        self.assertIn("[REDACTED]", blob)
        MD.DIAG.assert_no_secret_leaks(blob, self.fx.engine.secrets())
        audit = (self.fx.state_dir / "audit.jsonl").read_text(encoding="utf-8")
        for needle in (MEDIA_PASS, PROWLARR_KEY, BEARER, PEM_BODY):
            self.assertNotIn(needle, audit)
        MD.DIAG.assert_no_secret_leaks(audit, self.fx.engine.secrets())

    def test_backup_and_rollback_restores_content_and_mode(self) -> None:
        target = self.fx.root / "target.conf"
        target.write_text("original\n", encoding="utf-8")
        os.chmod(target, 0o640)
        self.fx.engine.arm("unchained")
        code = f"from pathlib import Path\nPath({str(target)!r}).write_text('mutated\\n')\n"
        result = self.fx.engine.run("mutate", code, backup_targets=[str(target)])
        self.assertEqual(result["exit_code"], 0)
        self.assertEqual(target.read_text(encoding="utf-8"), "mutated\n")
        restored = self.fx.engine.rollback(result["run_id"])
        self.assertIn(str(target), restored["restored"])
        self.assertEqual(target.read_text(encoding="utf-8"), "original\n")
        self.assertEqual(stat.S_IMODE(target.stat().st_mode), 0o640)

    def test_cli_status_default_disabled(self) -> None:
        env = os.environ.copy()
        env["MURRAY_DEMONIOEH_RUN_DIR"] = str(self.fx.root / "cli-run")
        env["MURRAY_DEMONIOEH_STATE_DIR"] = str(self.fx.root / "cli-state")
        env["ENV_FILE"] = str(self.fx.root / "missing.env")
        env.pop("LLM_DEMONIOEH_ENABLED", None)
        proc = subprocess.run(
            [sys.executable, "-B", str(ENGINE), "status", "--json"],
            check=False,
            capture_output=True,
            text=True,
            env=env,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        payload = json.loads(proc.stdout)
        self.assertTrue(payload["ok"])
        self.assertFalse(payload["enabled"])
        self.assertFalse(payload["armed"])

    def test_cli_status_json_is_single_line_in_both_positions(self) -> None:
        env = self.fx.env()
        for argv in (["--json", "status"], ["status", "--json"]):
            proc = subprocess.run(
                [sys.executable, "-B", str(ENGINE), *argv],
                check=False,
                capture_output=True,
                text=True,
                env=env,
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual(len(proc.stdout.strip().splitlines()), 1, argv)
            self.assertTrue(json.loads(proc.stdout)["ok"], argv)

    def _broker_call(self, payload: dict | str, env: dict[str, str]) -> tuple[int, str, bool]:
        parent, child = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
        proc = subprocess.Popen(
            ["bash", str(BROKER)],
            stdin=child,
            stdout=child,
            stderr=subprocess.PIPE,
            env=env,
            close_fds=True,
        )
        child.close()
        reset = False
        chunks: list[bytes] = []
        raw = payload if isinstance(payload, str) else json.dumps(payload)
        try:
            parent.sendall(raw.encode("utf-8") + b"\n")
            while True:
                try:
                    buf = parent.recv(65536)
                except ConnectionResetError:
                    reset = True
                    break
                if not buf:
                    break
                chunks.append(buf)
        except ConnectionResetError:
            reset = True
        finally:
            parent.close()
        rc = proc.wait(timeout=15)
        if proc.stderr:
            proc.stderr.close()
        return rc, b"".join(chunks).decode("utf-8", errors="replace"), reset

    def test_broker_fuzz_too_long_disabled_and_happy_path(self) -> None:
        fx = Fixture(enabled=False)
        try:
            env = fx.env()
            rc, out, reset = self._broker_call({"action": "EVAL", "cmd": "id"}, env)
            self.assertNotEqual(rc, 0)
            self.assertIn("forbidden_request", out)
            self.assertFalse(reset)

            long_payload = json.dumps({"action": "STATUS", "pad": "A" * (49 * 1024)})
            rc, out, reset = self._broker_call(long_payload, env)
            self.assertNotEqual(rc, 0)
            self.assertIn("request_too_long", out)
            self.assertFalse(reset)

            rc, out, reset = self._broker_call({"action": "ARM", "mode": "supervised"}, env)
            self.assertNotEqual(rc, 0)
            self.assertIn("demonioeh_disabled", out)

            rc, out, reset = self._broker_call({"action": "STATUS"}, env)
            self.assertEqual(rc, 0, out)
            status = json.loads(out)
            self.assertTrue(status["ok"])
            self.assertFalse(status["enabled"])
        finally:
            fx.close()

        fx = Fixture(enabled=True)
        try:
            env = fx.env()
            rc, out, _reset = self._broker_call({"action": "STATUS"}, env)
            self.assertEqual(rc, 0, out)
            rc, out, _reset = self._broker_call(
                {"action": "ARM", "mode": "supervised", "ttl_sec": 1800}, env
            )
            self.assertEqual(rc, 0, out)
            rc, out, _reset = self._broker_call(
                {"action": "PROPOSE", "slug": "hello", "code": SAFE_CODE}, env
            )
            self.assertEqual(rc, 0, out)
            proposal = json.loads(out)
            self.assertEqual(proposal["status"], "pending_approval")
            rc, out, _reset = self._broker_call(
                {"action": "APPROVE", "proposal_id": proposal["proposal_id"]}, env
            )
            self.assertEqual(rc, 0, out)
            executed = json.loads(out)
            self.assertEqual(executed["exit_code"], 0)
            rc, out, _reset = self._broker_call({"action": "DISARM"}, env)
            self.assertEqual(rc, 0, out)
        finally:
            fx.close()

    def test_proposal_id_path_traversal_rejected(self) -> None:
        self.fx.engine.arm("supervised")
        for proposal_id in ("p-../../evil", "p-/../foo"):
            with self.assertRaises(MD.DemonioehError) as ctx:
                self.fx.engine.approve(proposal_id)
            self.assertEqual(ctx.exception.code, "invalid_proposal_id")
            with self.assertRaises(MD.DemonioehError) as ctx:
                self.fx.engine.reject(proposal_id)
            self.assertEqual(ctx.exception.code, "invalid_proposal_id")

    def test_load_diag_module_extensionless_binary(self) -> None:
        with tempfile.TemporaryDirectory(prefix="murray-diag-bin-") as td:
            candidate = Path(td) / "murray-diag"
            candidate.write_bytes((REPO_ROOT / "scripts" / "murray-diag.py").read_bytes())
            previous = os.environ.get("MURRAY_DIAG_BIN")
            os.environ["MURRAY_DIAG_BIN"] = str(candidate)
            try:
                loaded = MD.load_diag_module()
                self.assertTrue(callable(getattr(loaded, "redact_text", None)))
                self.assertEqual(loaded.redact_text("ok", []), "ok")
            finally:
                if previous is None:
                    os.environ.pop("MURRAY_DIAG_BIN", None)
                else:
                    os.environ["MURRAY_DIAG_BIN"] = previous
                MD.DIAG = MD.load_diag_module()

    def test_broker_rejects_bad_types_and_flag_injection(self) -> None:
        env = self.fx.env()
        cases = (
            {"action": "ARM", "mode": "supervised", "ttl_sec": "abc"},
            {"action": "ARM", "mode": "supervised", "ttl_sec": True},
            {"action": "PROPOSE", "slug": "x", "code": "print(1)\n", "backup_targets": "/etc/hosts"},
            {"action": "APPROVE", "proposal_id": "--override-circuit-breaker"},
            {"action": "ROLLBACK", "run_id": "--help"},
        )
        for payload in cases:
            rc, out, reset = self._broker_call(payload, env)
            self.assertNotEqual(rc, 0, payload)
            self.assertFalse(reset, payload)
            self.assertNotIn("Traceback", out, payload)
            data = json.loads(out)
            self.assertFalse(data["ok"], payload)
            self.assertEqual(data["error"], "forbidden_request", payload)

    def test_capture_is_byte_bounded_and_rollback_missing_backup(self) -> None:
        self.fx.engine.arm("unchained")
        noisy = self.fx.engine.run("noisy", "print('A' * 200000)\n")
        self.assertEqual(noisy["exit_code"], 0)
        self.assertLessEqual(len(noisy["stdout"].encode("utf-8")), MD.CAPTURE_BYTES)

        target = self.fx.root / "missing-backup.conf"
        target.write_text("original\n", encoding="utf-8")
        result = self.fx.engine.run(
            "mutate",
            f"from pathlib import Path\nPath({str(target)!r}).write_text('mutated\\n')\n",
            backup_targets=[str(target)],
        )
        backup_dir = self.fx.state_dir / "backups" / result["run_id"]
        for child in backup_dir.iterdir():
            if child.name != "manifest.json":
                child.unlink()
        with self.assertRaises(MD.DemonioehError) as ctx:
            self.fx.engine.rollback(result["run_id"])
        self.assertEqual(ctx.exception.code, "backup_file_missing")


if __name__ == "__main__":
    suite = unittest.defaultTestLoader.loadTestsFromTestCase(DemonioehTests)
    result = unittest.TextTestRunner(verbosity=2).run(suite)
    failed = len(result.failures) + len(result.errors)
    print(f"{result.testsRun - failed} PASS / {failed} FAIL")
    sys.exit(0 if result.wasSuccessful() else 1)
