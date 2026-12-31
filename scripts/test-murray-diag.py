#!/usr/bin/env python3
"""Offline deterministic tests for murray-diag.py."""
from __future__ import annotations

import importlib.util
import io
import json
import os
import sys
import tempfile
import time
import unittest
from pathlib import Path
from typing import Any
from unittest import mock

REPO_ROOT = Path(__file__).resolve().parent.parent
ENGINE = REPO_ROOT / "scripts" / "murray-diag.py"

MEDIA_PASS = "SuperSecretMediaPass99"
PLEX_CLAIM = "claim-SuperSecretPlex88"
BACKUP_KEY = "BackupEncryptionKey77"
PROWLARR_KEY = "prowlarrdeadbeef0123456789abcdef"
BAZARR_KEY = "bazarrdeadbeef0123456789abcdef01"
BEARER = "BearerTokenLeakValue55"
URL_PASS = "UrlPasswordLeak44"
PEM_BODY = "MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC7FAKESECRETTESTKEYMATERIAL0123456789"


def load_engine():
    spec = importlib.util.spec_from_file_location("murray_diag", ENGINE)
    if spec is None or spec.loader is None:
        raise RuntimeError("cannot load murray-diag.py")
    mod = importlib.util.module_from_spec(spec)
    sys.modules["murray_diag"] = mod
    spec.loader.exec_module(mod)
    return mod


MD = load_engine()


def inspect_payload(name: str, **overrides: Any) -> dict[str, Any]:
    payload = {
        "Name": f"/{name}",
        "RestartCount": overrides.get("restart_count", 0),
        "Image": f"sha256:{name}",
        "State": {
            "Status": overrides.get("status", "running"),
            "ExitCode": overrides.get("exit_code", 0),
            "OOMKilled": overrides.get("oom_killed", False),
            "StartedAt": "2026-12-31T00:00:00Z",
            "Health": {"Status": overrides.get("health", "healthy")},
        },
        "Config": {
            "Env": [
                f"MEDIA_PASS={MEDIA_PASS}",
                "SECRET_TOKEN=should-never-appear",
            ]
        },
        "Mounts": overrides.get(
            "mounts",
            [{"Source": "/srv/media", "Destination": "/data", "RW": True}],
        ),
        "NetworkSettings": {
            "Networks": {"media_net": {"IPAddress": "172.18.0.2"}},
            "Ports": overrides.get("ports", {"80/tcp": [{"HostPort": "80"}], "443/tcp": [{"HostPort": "443"}]}),
        },
    }
    return payload


class FakeHost:
    def __init__(self, root: Path) -> None:
        self.root = root
        self.proc = root / "proc"
        self.sys = root / "sys"
        self.stack = root / "stack"
        self.config = self.stack / "config"
        self.media = root / "media"
        self.ai = root / "ai-kb"
        self.calls: list[list[str]] = []
        self.http_calls: list[str] = []
        self.http_headers: list[dict[str, str]] = []
        self.timeouts: list[float] = []
        self.max_bytes_seen: list[int] = []
        self.missing_bins: set[str] = set()
        self.http_down: set[str] = set()
        self.inspect_overrides: dict[str, dict[str, Any]] = {}
        self.cmd_timeout_on: set[tuple[str, ...]] = set()
        self._write_fixtures()

    def _write_fixtures(self) -> None:
        (self.proc / "pressure").mkdir(parents=True)
        (self.sys / "class" / "hwmon" / "hwmon0").mkdir(parents=True)
        (self.sys / "class" / "thermal" / "thermal_zone0").mkdir(parents=True)
        (self.stack).mkdir(parents=True)
        (self.config / "prowlarr").mkdir(parents=True)
        (self.config / "sonarr").mkdir(parents=True)
        (self.config / "radarr").mkdir(parents=True)
        (self.config / "lidarr").mkdir(parents=True)
        (self.config / "bazarr" / "config").mkdir(parents=True)
        (self.media / "torrents").mkdir(parents=True)
        (self.media / "library").mkdir(parents=True)
        (self.ai / "status").mkdir(parents=True)
        (self.ai / "db").mkdir(parents=True)
        (self.root / "netplan").mkdir(parents=True)
        (self.root / "os-release").write_text(
            'PRETTY_NAME="Ubuntu 26.04.1 LTS"\nID=ubuntu\nVERSION_ID="26.04"\n',
            encoding="utf-8",
        )
        (self.proc / "uptime").write_text("12345.67 890.12\n", encoding="utf-8")
        (self.proc / "loadavg").write_text("0.10 0.20 0.30 1/200 1234\n", encoding="utf-8")
        (self.proc / "meminfo").write_text(
            "MemTotal:       18874368 kB\nMemAvailable:    8388608 kB\nSwapTotal:       8388608 kB\nSwapFree:        8388608 kB\n",
            encoding="utf-8",
        )
        (self.proc / "pressure" / "cpu").write_text("some avg10=0.00 avg60=0.00 avg300=0.00 total=1\n", encoding="utf-8")
        (self.proc / "pressure" / "memory").write_text("some avg10=0.00 avg60=0.00 avg300=0.00 total=1\n", encoding="utf-8")
        (self.proc / "pressure" / "io").write_text("some avg10=0.00 avg60=0.00 avg300=0.00 total=1\n", encoding="utf-8")
        (self.sys / "class" / "hwmon" / "hwmon0" / "name").write_text("coretemp\n", encoding="utf-8")
        (self.sys / "class" / "hwmon" / "hwmon0" / "temp1_input").write_text("47000\n", encoding="utf-8")
        (self.sys / "class" / "hwmon" / "hwmon0" / "temp1_label").write_text("Package id 0\n", encoding="utf-8")
        (self.stack / ".env").write_text(
            f"BIND_ADDR=0.0.0.0\nMEDIA_PASS={MEDIA_PASS}\nPLEX_CLAIM={PLEX_CLAIM}\nCONFIG_ROOT={self.config}\n",
            encoding="utf-8",
        )
        (self.root / "backup.env").write_text(f"BACKUP_ENCRYPTION_KEY={BACKUP_KEY}\n", encoding="utf-8")
        (self.config / "prowlarr" / "config.xml").write_text(
            f"<Config><ApiKey>{PROWLARR_KEY}</ApiKey></Config>\n",
            encoding="utf-8",
        )
        for svc, key in (
            ("sonarr", "sonarrdeadbeef0123456789abcdef01"),
            ("radarr", "radarrdeadbeef0123456789abcdef01"),
            ("lidarr", "lidarrdeadbeef0123456789abcdef01"),
        ):
            (self.config / svc / "config.xml").write_text(f"<Config><ApiKey>{key}</ApiKey></Config>\n", encoding="utf-8")
        (self.config / "bazarr" / "config" / "config.yaml").write_text(
            f"auth:\n  apikey: {BAZARR_KEY}\n",
            encoding="utf-8",
        )
        netplan = self.root / "netplan" / "50-wifi.yaml"
        netplan.write_text("network: {}\n", encoding="utf-8")
        os.chmod(netplan, 0o600)
        (self.root / "resolv.conf").write_text("nameserver 192.168.1.1\n", encoding="utf-8")
        (self.ai / "status" / "latest.md").write_text("# Status\n\nok\n", encoding="utf-8")
        (self.ai / "db" / "manuals-bundle.sqlite").write_bytes(b"sqlite")
        (self.ai / "db" / "python-bundle.sqlite").write_bytes(b"sqlite")
        dri = self.root / "renderD128"
        dri.write_bytes(b"dri")
        self.dri = dri

    def ctx(self, **overrides: Any) -> Any:
        ctx = MD.DiagContext(
            proc_root=self.proc,
            sys_root=self.sys,
            env_file=self.stack / ".env",
            backup_env=self.root / "backup.env",
            config_root=self.config,
            stack_dir=self.stack,
            media_root=self.media,
            ai_root=self.ai,
            os_release=self.root / "os-release",
            netplan_dir=self.root / "netplan",
            resolv_conf=self.root / "resolv.conf",
            dri_path=self.dri,
            cmd_runner=self.cmd_runner,
            http_probe=self.http_probe,
        )
        for key, value in overrides.items():
            setattr(ctx, key, value)
        ctx.refresh_secrets()
        return ctx

    def cmd_runner(self, argv: list[str], timeout: float = 5.0, max_bytes: int = 65536) -> dict[str, Any]:
        self.calls.append(list(argv))
        self.timeouts.append(float(timeout))
        self.max_bytes_seen.append(int(max_bytes))
        binary = argv[0]
        if binary in self.missing_bins:
            return {
                "ok": False,
                "argv": list(argv),
                "returncode": None,
                "stdout": "",
                "stderr": "",
                "error": "missing",
                "truncated": False,
            }
        if tuple(argv) in self.cmd_timeout_on:
            return {
                "ok": False,
                "argv": list(argv),
                "returncode": None,
                "stdout": "",
                "stderr": "timed out",
                "error": "timeout",
                "truncated": False,
            }
        stdout = self._stdout_for(argv)
        truncated = False
        raw = stdout.encode("utf-8")
        if len(raw) > max_bytes:
            stdout = raw[:max_bytes].decode("utf-8", errors="ignore") + "\n[truncated]"
            truncated = True
        return {
            "ok": True,
            "argv": list(argv),
            "returncode": 0,
            "stdout": stdout,
            "stderr": "",
            "error": None,
            "truncated": truncated,
        }

    def _stdout_for(self, argv: list[str]) -> str:
        if argv[:2] == ["uname", "-r"]:
            return "6.17.0-generic\n"
        if argv[:3] == ["systemctl", "--failed", "--plain"]:
            return ""
        if argv[:2] == ["systemctl", "show"]:
            unit = argv[-1]
            return f"LoadState=loaded\nActiveState=active\nSubState=running\nUnitFileState=enabled\nId={unit}\n"
        if argv[:2] == ["systemctl", "is-active"]:
            return "active\n"
        if argv[0] == "journalctl":
            return (
                "2026-12-31T00:00:00+00:00 fandango3 kernel: disk ok\n"
                f"MEDIA_PASS={MEDIA_PASS}\n"
                f"Authorization: Bearer {BEARER}\n"
            )
        if argv[:3] == ["ip", "-br", "addr"]:
            return "lo UNKNOWN 127.0.0.1/8\nwlp3s0 UP 192.168.1.200/24\n"
        if argv[:2] == ["ip", "route"]:
            return "default via 192.168.1.1 dev wlp3s0\n"
        if argv[:2] == ["iw", "dev"]:
            return "Connected to aa:bb\nPower save: off\n"
        if argv[0] == "rfkill":
            return "0: phy0: Wireless LAN\n"
        if argv[0] == "ufw":
            return "Status: active\n22/tcp ALLOW\n"
        if argv[0] == "ss":
            return "LISTEN 0 4096 0.0.0.0:445 0.0.0.0:*\nLISTEN 0 4096 127.0.0.1:8096\n"
        if argv[0] == "df":
            return "Filesystem Size Used Avail Use% Mounted on\n/dev/mapper/ubuntu--vg-ubuntu--lv 900G 20G 880G 3% /\n"
        if argv[0] == "lsblk":
            return "NAME SIZE TYPE FSTYPE MOUNTPOINT\nsda 1T disk\n"
        if argv[0] in {"vgs", "lvs"}:
            return "VG ubuntu-vg\n"
        if argv[0] == "smartctl":
            return "SMART overall-health self-assessment test result: PASSED\n"
        if argv[0] == "iostat":
            return "Device r/s w/s\nsda 1.0 2.0\n"
        if argv[:3] == ["docker", "ps", "-a"]:
            rows = []
            for name in MD.EXPECTED_CONTAINERS:
                rows.append(json.dumps({"Names": name, "State": "running"}))
            return "\n".join(rows) + "\n"
        if argv[:2] == ["docker", "inspect"]:
            name = argv[2]
            overrides: dict[str, Any] = {}
            if name == "sonarr":
                overrides = {"health": "unhealthy"}
            if name == "qbittorrent":
                overrides = {"oom_killed": True, "status": "exited", "health": "unhealthy"}
            if name == "scumm-portal":
                overrides = {
                    "mounts": [
                        {"Source": "/opt/stacks/media/scumm-portal/site", "Destination": "/srv", "RW": False},
                        {"Source": "/run/murray-llm/api", "Destination": "/run/murray-llm/api", "RW": False},
                    ],
                    "ports": {"80/tcp": [{"HostPort": "80"}], "443/tcp": [{"HostPort": "443"}]},
                }
            if name == "murray-llm":
                overrides = {"status": "exited", "health": None}
            overrides.update(self.inspect_overrides.get(name, {}))
            return json.dumps([inspect_payload(name, **overrides)])
        if argv[:2] == ["docker", "logs"]:
            long_tail = "x" * 20000
            return (
                f"log start MEDIA_PASS={MEDIA_PASS}\n"
                f"https://user:{URL_PASS}@tracker.example/announce\n"
                f"-----BEGIN PRIVATE KEY-----\n{PEM_BODY}\n-----END PRIVATE KEY-----\n"
                f"{long_tail}\n"
            )
        if argv[:3] == ["docker", "stats", "--no-stream"]:
            return "CONTAINER CPU %\nsonarr 1.0%\n"
        return f"ok {' '.join(argv)}\n"

    def http_probe(
        self,
        url: str,
        headers: dict[str, str] | None = None,
        timeout: float = 3.0,
        insecure_tls: bool = False,
        max_bytes: int = 65536,
    ) -> dict[str, Any]:
        del insecure_tls, max_bytes
        self.http_calls.append(url)
        self.http_headers.append(dict(headers or {}))
        if "/api/ask" in url:
            raise AssertionError(f"zero-wake violated: {url}")
        if any(marker in url for marker in self.http_down):
            return {
                "ok": False,
                "url": url,
                "status": None,
                "latency_ms": 1,
                "body": "",
                "error": "URLError",
                "truncated": False,
            }
        body = "{}"
        status = 200
        if url.endswith("/api/v1/indexerstatus"):
            body = json.dumps(
                [
                    {"indexerId": 1, "disabledTill": "2026-12-31T12:00:00Z", "mostRecentFailure": "HTTP 429"},
                    {"indexerId": 2, "disabledTill": None},
                ]
            )
        elif url.endswith("/api/v1/indexer") or url.endswith("/indexerproxy") or url.endswith("/applications"):
            body = json.dumps([{"id": 1}, {"id": 2}, {"id": 3}])
        elif url.endswith("/health") and ":9696" in url:
            body = json.dumps([])
        elif "/queue" in url:
            body = json.dumps(
                {
                    "totalRecords": 2,
                    "records": [
                        {"status": "downloading", "trackedDownloadStatus": "ok"},
                        {"status": "delay", "trackedDownloadStatus": "warning"},
                    ],
                }
            )
        elif url.endswith("/downloadclient") or url.endswith("/rootfolder") or url.endswith("/notification"):
            body = json.dumps([{"id": 1}])
        elif url.endswith("/config/mediamanagement"):
            body = json.dumps({"copyUsingHardlinks": True})
        elif "/health" in url:
            body = json.dumps([])
        elif url.endswith("/System/Info/Public"):
            body = json.dumps({"StartupWizardCompleted": True, "Version": "10.10.0"})
        elif url.endswith("/api/users/admin/check"):
            status = 204
            body = ""
        elif url.endswith("/api/system/health") and ":6767" in url:
            body = json.dumps([])
        elif url.endswith("/docs"):
            body = "<html>byparr</html>"
        return {
            "ok": True,
            "url": url,
            "status": status,
            "latency_ms": 4,
            "body": body,
            "error": None,
            "truncated": False,
        }


class MurrayDiagTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory(prefix="murray-diag-test-")
        self.host = FakeHost(Path(self.tmp.name))
        self.ctx = self.host.ctx()

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def _dump(self, payload: dict[str, Any]) -> str:
        return json.dumps(payload, ensure_ascii=True, sort_keys=True)

    def test_all_domains_and_summary_issues(self) -> None:
        for domain in MD.DOMAINS:
            payload = MD.collect_diagnostics(domain=domain, ctx=self.ctx)
            self.assertTrue(payload["ok"], domain)
            self.assertEqual(payload["domain"], domain)
            self.assertIn("issues", payload)
            blob = self._dump(payload)
            MD.assert_no_secret_leaks(blob, self.ctx.secrets)
        summary = MD.collect_diagnostics(domain="summary", ctx=self.ctx)
        codes = {item["code"] for item in summary["issues"]}
        self.assertIn("prowlarr_429", codes)
        self.assertIn("sonarr_queue_stuck", codes)
        self.assertIn("container_oom", codes)
        self.assertIn("container_unhealthy", codes)
        all_payload = MD.collect_diagnostics(domain="all", ctx=self.ctx)
        self.assertIn("os", all_payload)
        self.assertIn("net", all_payload)
        self.assertIn("storage", all_payload)
        self.assertIn("docker", all_payload)
        self.assertIn("arr", all_payload)
        self.assertIn("media", all_payload)
        self.assertIn("portal", all_payload)
        self.assertEqual(all_payload["arr"]["prowlarr"]["indexerstatus"]["http_429"], 1)
        self.assertEqual(all_payload["arr"]["sonarr"]["queue"]["stuck"], 1)

    def test_service_validation_and_tail_clamp(self) -> None:
        with self.assertRaises(MD.DiagError):
            MD.validate_service("../bad;id")
        with self.assertRaises(MD.DiagError):
            MD.collect_diagnostics(service="../bad;id", ctx=self.ctx)
        self.assertEqual(MD.clamp_tail(-5), 0)
        self.assertEqual(MD.clamp_tail(999), 200)
        payload = MD.collect_diagnostics(domain="os", tail=999, ctx=self.ctx)
        self.assertEqual(payload["tail"], 200)
        journal_calls = [call for call in self.host.calls if call and call[0] == "journalctl"]
        self.assertTrue(journal_calls)
        self.assertIn("200", journal_calls[-1])

    def test_cli_rejects_invalid_service(self) -> None:
        buf = io.StringIO()
        with mock.patch("sys.stdout", buf):
            rc = MD.main(["--domain", "summary", "--service", "../bad;id", "--json"])
        self.assertNotEqual(rc, 0)
        payload = json.loads(buf.getvalue())
        self.assertFalse(payload["ok"])

    def test_docker_inspect_never_exposes_config_env(self) -> None:
        payload = MD.collect_diagnostics(domain="docker", ctx=self.ctx)
        blob = self._dump(payload)
        self.assertNotIn("Config.Env", blob)
        self.assertNotIn("should-never-appear", blob)
        self.assertNotIn(MEDIA_PASS, blob)
        sonarr = payload["docker"]["containers"]["sonarr"]
        self.assertNotIn("Env", sonarr)
        self.assertNotIn("Config", sonarr)
        self.assertEqual(sonarr["health"], "unhealthy")
        self.assertTrue(payload["docker"]["containers"]["qbittorrent"]["oom_killed"])

    def test_include_stats_opt_in(self) -> None:
        MD.collect_diagnostics(domain="docker", include_stats=False, ctx=self.ctx)
        stats_calls = [call for call in self.host.calls if call[:3] == ["docker", "stats", "--no-stream"]]
        self.assertEqual(stats_calls, [])
        payload = MD.collect_diagnostics(domain="docker", include_stats=True, ctx=self.ctx)
        stats_calls = [call for call in self.host.calls if call[:3] == ["docker", "stats", "--no-stream"]]
        self.assertTrue(stats_calls)
        self.assertIn("sonarr", payload["docker"]["stats"] or "")

    def test_zero_wake_never_hits_ask_api(self) -> None:
        for domain in ("portal", "summary", "all"):
            MD.collect_diagnostics(domain=domain, ctx=self.ctx)
        self.assertTrue(self.host.http_calls)
        self.assertFalse(any("/api/ask" in url for url in self.host.http_calls))
        with self.assertRaises(MD.DiagError):
            MD.default_http_probe("http://127.0.0.1/api/ask/health")

    def test_secret_redaction_negative_leaks(self) -> None:
        payload = MD.collect_diagnostics(domain="all", service="sonarr", tail=40, ctx=self.ctx)
        blob = self._dump(payload)
        for needle in (MEDIA_PASS, PLEX_CLAIM, BACKUP_KEY, PROWLARR_KEY, BAZARR_KEY, BEARER, URL_PASS, PEM_BODY):
            self.assertNotIn(needle, blob)
        MD.assert_no_secret_leaks(blob, self.ctx.secrets)
        logs = payload["docker"]["containers"]["sonarr"].get("logs") or ""
        self.assertIn("[REDACTED]", logs)
        self.assertNotIn(MEDIA_PASS, logs)

    def test_graceful_degradation_missing_tools_and_proc(self) -> None:
        self.host.missing_bins.update({"docker", "systemctl", "smartctl", "journalctl", "iostat"})
        empty = Path(self.tmp.name) / "empty-proc"
        empty.mkdir()
        ctx = self.host.ctx(proc_root=empty, sys_root=empty)
        payload = MD.collect_diagnostics(domain="all", ctx=ctx)
        self.assertTrue(payload["ok"])
        self.assertIsNone(payload["os"]["memory"]["ram_total_mib"])
        self.assertIn("docker missing", payload["warnings"])
        summary = MD.collect_diagnostics(domain="summary", ctx=ctx)
        self.assertTrue(summary["ok"])
        self.assertIn("docker missing", summary["warnings"])

    def test_cmd_timeout_and_log_truncation_bounds(self) -> None:
        MD.collect_diagnostics(domain="docker", service="sonarr", tail=40, ctx=self.ctx)
        self.assertTrue(self.host.timeouts)
        self.assertTrue(all(t <= 5.0 for t in self.host.timeouts))
        logs = MD.collect_diagnostics(domain="docker", service="sonarr", ctx=self.ctx)["docker"]["containers"]["sonarr"]["logs"]
        self.assertTrue(logs.endswith("[truncated]") or len(logs.encode("utf-8")) <= MD.LOG_CAPTURE_BYTES + 32)
        self.host.cmd_timeout_on.add(("uname", "-r"))
        payload = MD.collect_diagnostics(domain="os", ctx=self.ctx)
        self.assertTrue(payload["ok"])
        self.assertIsNone(payload["os"]["kernel"])

    def test_portal_forbidden_mounts_and_sqlite_listing(self) -> None:
        payload = MD.collect_diagnostics(domain="portal", ctx=self.ctx)
        self.assertEqual(payload["portal"]["forbidden_mounts"], [])
        self.assertIn("python-bundle.sqlite", payload["portal"]["sqlite_bundles"])
        self.assertTrue(payload["portal"]["zero_wake"])
        self.assertEqual(payload["portal"]["murray_llm"]["status"], "exited")

    def test_redact_helpers_cover_snapshot_patterns(self) -> None:
        raw = "\n".join(
            [
                f"MEDIA_PASS={MEDIA_PASS}",
                f"<ApiKey>{PROWLARR_KEY}</ApiKey>",
                f"Authorization: Bearer {BEARER}",
                f"https://murray:{URL_PASS}@host/api",
                "-----BEGIN PRIVATE KEY-----",
                PEM_BODY,
                "-----END PRIVATE KEY-----",
            ]
        )
        redacted = MD.redact_text(raw, self.ctx.secrets)
        MD.assert_no_secret_leaks(redacted, self.ctx.secrets)
        nested = MD.redact_obj({"log": raw, "items": [MEDIA_PASS]}, self.ctx.secrets)
        blob = json.dumps(nested)
        self.assertNotIn(MEDIA_PASS, blob)

    def test_redact_text_64kib_under_100ms(self) -> None:
        started = time.perf_counter()
        MD.redact_text("x" * 65536, [])
        elapsed = time.perf_counter() - started
        self.assertLess(elapsed, 0.1, f"redact_text(64KiB) took {elapsed:.4f}s")
        sample = "https://murray:UrlPasswordLeak44@host/api"
        self.assertNotIn("UrlPasswordLeak44", MD.redact_text(sample, []))

    def test_indexer_429_counts_once_and_ignores_indexer_id(self) -> None:
        one = MD._count_indexer_issues([{"indexerId": 1, "mostRecentFailure": "HTTP 429"}])
        self.assertEqual(one["http_429"], 1)
        self.assertEqual(one["total"], 1)
        ident = MD._count_indexer_issues([{"indexerId": 429, "mostRecentFailure": None}])
        self.assertEqual(ident["http_429"], 0)
        self.assertEqual(ident["total"], 1)

    def test_bazarr_health_uses_header_not_query_key(self) -> None:
        MD.collect_diagnostics(domain="arr", ctx=self.ctx)
        self.assertTrue(self.host.http_calls)
        self.assertFalse(any(BAZARR_KEY in url for url in self.host.http_calls))
        self.assertFalse(any("apikey=" in url.lower() for url in self.host.http_calls))
        health_idx = [
            idx
            for idx, url in enumerate(self.host.http_calls)
            if url.endswith("/api/system/health") and ":6767" in url
        ]
        self.assertTrue(health_idx)
        headers = self.host.http_headers[health_idx[0]]
        self.assertEqual(headers.get("X-API-KEY"), BAZARR_KEY)

    def _byparr_inspects(self) -> int:
        return self.host.calls.count(["docker", "inspect", "byparr"])

    def test_storage_hardlinks_use_library_layout(self) -> None:
        (self.host.media / "media").mkdir()
        payload = MD.collect_diagnostics(domain="storage", ctx=self.ctx)
        hardlinks = payload["storage"]["hardlinks"]
        self.assertIs(hardlinks["same_device"], True)
        self.assertTrue(hardlinks["paths"][str(self.host.media / "library")]["exists"])
        self.assertNotIn(str(self.host.media / "media"), hardlinks["paths"])
        summary = MD.collect_diagnostics(domain="summary", ctx=self.ctx)
        self.assertIs(summary["summary"]["storage"]["hardlinks"]["same_device"], True)

    def test_storage_hardlinks_fall_back_to_legacy_media(self) -> None:
        (self.host.media / "library").rmdir()
        missing = MD.collect_storage(self.ctx)["hardlinks"]
        self.assertIsNone(missing["same_device"])
        self.assertFalse(missing["paths"][str(self.host.media / "library")]["exists"])
        (self.host.media / "media").mkdir()
        legacy = MD.collect_storage(self.ctx)["hardlinks"]
        self.assertIs(legacy["same_device"], True)
        self.assertTrue(legacy["paths"][str(self.host.media / "media")]["exists"])

    def test_hardlink_mismatch_issue_names_library(self) -> None:
        issues = MD.derive_issues({"storage": {"hardlinks": {"same_device": False}}})
        self.assertEqual([item["code"] for item in issues], ["hardlink_device_mismatch"])
        self.assertEqual(issues[0]["detail"], "torrents vs library st_dev differ")

    def test_byparr_internal_healthy_is_reachable_without_duplicate_forks(self) -> None:
        self.host.http_down.add(":8191")
        for domain in ("arr", "summary", "all"):
            self.host.calls.clear()
            self.host.http_calls.clear()
            payload = MD.collect_diagnostics(domain=domain, ctx=self.ctx)
            byparr = (payload["summary"] if domain == "summary" else payload)["arr"]["byparr"]
            self.assertIs(byparr["reachable"], True, domain)
            self.assertIs(byparr["internal_only"], True, domain)
            self.assertEqual(byparr["docker_status"], "running", domain)
            self.assertEqual(byparr["docker_health"], "healthy", domain)
            self.assertTrue(any(url.endswith(":8191/docs") for url in self.host.http_calls), domain)
            self.assertEqual(self._byparr_inspects(), 1, domain)
            self.assertNotIn("should-never-appear", self._dump(payload))

    def test_byparr_internal_state_matrix(self) -> None:
        self.host.http_down.add(":8191")
        cases = (
            ({"health": None}, True),
            ({"health": "unhealthy"}, False),
            ({"health": "starting"}, False),
            ({"status": "exited", "health": "healthy"}, False),
            ({"status": "exited", "health": None}, False),
        )
        for overrides, expected in cases:
            self.host.inspect_overrides["byparr"] = overrides
            for domain in ("arr", "summary"):
                payload = MD.collect_diagnostics(domain=domain, ctx=self.ctx)
                byparr = (payload["summary"] if domain == "summary" else payload)["arr"]["byparr"]
                self.assertIs(byparr["reachable"], expected, (domain, overrides))
                self.assertIs(byparr["internal_only"], True, (domain, overrides))
                self.assertEqual(byparr["docker_health"], overrides["health"], (domain, overrides))

    def test_byparr_published_port_keeps_http_result(self) -> None:
        self.host.inspect_overrides["byparr"] = {"health": "unhealthy"}
        payload = MD.collect_diagnostics(domain="arr", ctx=self.ctx)
        self.assertEqual(payload["arr"]["byparr"], {"reachable": True, "status": 200, "latency_ms": 4})
        self.assertEqual(self._byparr_inspects(), 0)
        summary = MD.collect_diagnostics(domain="summary", ctx=self.ctx)
        self.assertNotIn("internal_only", summary["summary"]["arr"]["byparr"])

    def test_byparr_without_docker_is_unreachable(self) -> None:
        self.host.http_down.add(":8191")
        self.host.missing_bins.add("docker")
        for domain, forks in (("arr", 1), ("summary", 0)):
            self.host.calls.clear()
            payload = MD.collect_diagnostics(domain=domain, ctx=self.ctx)
            byparr = (payload["summary"] if domain == "summary" else payload)["arr"]["byparr"]
            self.assertIs(byparr["reachable"], False, domain)
            self.assertEqual(byparr["docker_status"], "missing", domain)
            self.assertEqual(self._byparr_inspects(), forks, domain)


if __name__ == "__main__":
    suite = unittest.defaultTestLoader.loadTestsFromTestCase(MurrayDiagTests)
    result = unittest.TextTestRunner(verbosity=2).run(suite)
    failed = len(result.failures) + len(result.errors)
    print(f"{result.testsRun - failed} PASS / {failed} FAIL")
    sys.exit(0 if result.wasSuccessful() else 1)
