#!/usr/bin/env python3
# ==============================================================================
# scripts/murray-ask-api.py — Zero-idle HTTP/SSE API (systemd socket activation)
# Reuses murray-ask.py core. Never reads secret files. Never talks to the Docker engine socket.
# "El socket espera en 0 MB; el craneo solo despierta si el usuario lo pide."
# ==============================================================================
from __future__ import annotations

import argparse
import importlib.util
import inspect
import json
import os
import select
import socket
import socketserver
import sys
import threading
import time
import traceback
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any, Iterator
from urllib.parse import parse_qs, urlparse

MAX_BODY_BYTES = 16384
STATUS_FAST_TTL_SEC = 3.0
ENSURE_UP_TIMEOUT_SEC = 420.0
SSE_KEEPALIVE_SEC = 15.0
WAKE_EVENTS_TICK_SEC = 1.0
DEFAULT_IDLE_EXIT_SEC = 120
DEFAULT_SLEEP_EXIT_DELAY = 2.0
DEFAULT_WAKE_SOCK = "/run/murray-llm/wake/wake.sock"
DEFAULT_DIAG_SOCK = "/run/murray-llm/diag/diag.sock"
DEFAULT_DEMONIOEH_SOCK = "/run/murray-llm/demonioeh/exec.sock"
SD_LISTEN_FD = 3
METRICS_CACHE_SEC = 2.0
HWMON_CPU_NAMES = {"coretemp", "k10temp", "zenpower", "acpitz"}
HWMON_PREFERRED = {"coretemp", "k10temp", "zenpower"}


def load_murray_ask():
    here = Path(__file__).resolve().parent
    candidates = [here / "murray-ask.py", Path("/opt/stacks/media/murray-ask.py")]
    for path in candidates:
        if not path.is_file():
            continue
        spec = importlib.util.spec_from_file_location("murray_ask", path)
        if spec is None or spec.loader is None:
            continue
        mod = importlib.util.module_from_spec(spec)
        sys.modules["murray_ask"] = mod
        spec.loader.exec_module(mod)
        return mod
    raise RuntimeError("murray-ask.py sibling not found")


MA = load_murray_ask()


def _clamp_pct(value: float) -> float:
    if value < 0.0:
        return 0.0
    if value > 100.0:
        return 100.0
    return round(value, 1)


def _read_text(path: str) -> str | None:
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as fh:
            return fh.read()
    except OSError:
        return None


def _read_int(path: str) -> int | None:
    text = _read_text(path)
    if text is None:
        return None
    token = text.strip().split()
    if not token:
        return None
    try:
        return int(token[0])
    except ValueError:
        return None


def _sane_temp_c(raw: int | None) -> float | None:
    if raw is None:
        return None
    temp_c = round(raw / 1000.0, 1)
    if 0.0 < temp_c < 130.0:
        return temp_c
    return None


def _kib_to_mib(kib: int | None) -> int | None:
    if kib is None:
        return None
    return max(0, int(kib) // 1024)


class HostMetricsCollector:
    """Pure-stdlib /proc + /sys sampler. Missing paths degrade to null/[]."""

    def __init__(self, proc_root: str = "/proc", sys_root: str = "/sys") -> None:
        self.proc_root = proc_root.rstrip("/") or "/proc"
        self.sys_root = sys_root.rstrip("/") or "/sys"
        self._prev_cpu: tuple[int, int, int] | None = None
        self.capture_baseline()

    def _proc(self, *parts: str) -> str:
        return os.path.join(self.proc_root, *parts)

    def _sys(self, *parts: str) -> str:
        return os.path.join(self.sys_root, *parts)

    def _listdir(self, path: str) -> list[str]:
        try:
            return os.listdir(path)
        except OSError:
            return []

    def _parse_cpu_stat(self) -> tuple[tuple[int, int, int] | None, int]:
        text = _read_text(self._proc("stat"))
        sample: tuple[int, int, int] | None = None
        logical = 0
        if text:
            for line in text.splitlines():
                if len(line) > 3 and line.startswith("cpu") and line[3].isdigit():
                    logical += 1
                    continue
                if not (line.startswith("cpu ") or line.startswith("cpu\t")):
                    continue
                parts = line.split()
                try:
                    fields = [int(tok) for tok in parts[1:9]]
                except ValueError:
                    continue
                if len(fields) < 4:
                    continue
                while len(fields) < 8:
                    fields.append(0)
                idle = fields[3]
                iowait = fields[4]
                sample = (sum(fields[:8]), idle + iowait, iowait)
        if logical <= 0:
            logical = int(os.cpu_count() or 1)
        return sample, max(1, logical)

    def capture_baseline(self) -> None:
        sample, _logical = self._parse_cpu_stat()
        if sample is not None:
            self._prev_cpu = sample

    def _physical_cores(self, logical: int) -> int:
        cpu_root = self._sys("devices", "system", "cpu")
        pairs: set[tuple[int, int]] = set()
        for name in self._listdir(cpu_root):
            if not (name.startswith("cpu") and name[3:].isdigit()):
                continue
            pkg = _read_int(os.path.join(cpu_root, name, "topology", "physical_package_id"))
            core = _read_int(os.path.join(cpu_root, name, "topology", "core_id"))
            if pkg is None or core is None:
                continue
            pairs.add((pkg, core))
        return len(pairs) if pairs else logical

    def cpu_metrics(self) -> dict[str, Any]:
        sample, logical = self._parse_cpu_stat()
        physical = self._physical_cores(logical)
        cpu_pct: float | None = None
        iowait_pct: float | None = None
        cores_used: float | None = None
        if sample is not None and self._prev_cpu is not None:
            d_total = sample[0] - self._prev_cpu[0]
            d_idle = sample[1] - self._prev_cpu[1]
            d_iowait = sample[2] - self._prev_cpu[2]
            if d_total > 0:
                cpu_pct = _clamp_pct(100.0 * (d_total - d_idle) / float(d_total))
                iowait_pct = _clamp_pct(100.0 * d_iowait / float(d_total))
                cores_used = round((cpu_pct / 100.0) * logical, 2)
        if sample is not None:
            self._prev_cpu = sample
        return {
            "pct": cpu_pct,
            "iowait_pct": iowait_pct,
            "cores_used": cores_used,
            "physical_cores": physical,
            "logical_cpus": logical,
        }

    def _meminfo(self) -> dict[str, int]:
        text = _read_text(self._proc("meminfo"))
        parsed: dict[str, int] = {}
        if not text:
            return parsed
        for line in text.splitlines():
            if ":" not in line:
                continue
            key, rest = line.split(":", 1)
            bits = rest.split()
            if not bits:
                continue
            try:
                parsed[key] = int(bits[0])
            except ValueError:
                continue
        return parsed

    def _api_rss_mib(self) -> int | None:
        text = _read_text(self._proc("self", "status"))
        if not text:
            return None
        for line in text.splitlines():
            if not line.startswith("VmRSS:"):
                continue
            bits = line.split()
            if len(bits) < 2:
                return None
            try:
                return _kib_to_mib(int(bits[1]))
            except ValueError:
                return None
        return None

    def ram_metrics(self) -> dict[str, Any]:
        info = self._meminfo()
        total_kib = info.get("MemTotal")
        avail_kib = info.get("MemAvailable")
        if avail_kib is None and "MemFree" in info:
            avail_kib = (
                int(info.get("MemFree") or 0)
                + int(info.get("Buffers") or 0)
                + int(info.get("Cached") or 0)
            )
        swap_total_kib = info.get("SwapTotal")
        swap_free_kib = info.get("SwapFree")
        ram_total = _kib_to_mib(total_kib) if total_kib is not None else None
        ram_avail = _kib_to_mib(avail_kib) if avail_kib is not None else None
        ram_used = None
        ram_pct = None
        if ram_total is not None and ram_avail is not None:
            ram_used = max(0, ram_total - ram_avail)
            if ram_total > 0:
                ram_pct = _clamp_pct(100.0 * ram_used / float(ram_total))
        swap_total = _kib_to_mib(swap_total_kib) if swap_total_kib is not None else None
        swap_used = None
        if swap_total is not None and swap_free_kib is not None:
            swap_used = max(0, swap_total - (_kib_to_mib(swap_free_kib) or 0))
        return {
            "used_mib": ram_used,
            "total_mib": ram_total,
            "avail_mib": ram_avail,
            "pct": ram_pct,
            "swap_used_mib": swap_used,
            "swap_total_mib": swap_total,
            "api_rss_mib": self._api_rss_mib(),
        }

    def _hwmon_temps(self, base: str) -> list[dict[str, Any]]:
        files = self._listdir(base)
        inputs: dict[str, int] = {}
        labels: dict[str, str] = {}
        for name in files:
            if name.startswith("temp") and name.endswith("_input"):
                idx = name[4:-6]
                value = _read_int(os.path.join(base, name))
                if value is not None:
                    inputs[idx] = value
            elif name.startswith("temp") and name.endswith("_label"):
                idx = name[4:-6]
                labels[idx] = (_read_text(os.path.join(base, name)) or "").strip()
        sensors: list[dict[str, Any]] = []
        for idx in sorted(inputs, key=lambda item: int(item) if item.isdigit() else 0):
            temp_c = _sane_temp_c(inputs[idx])
            if temp_c is None:
                continue
            sensors.append({"label": labels.get(idx) or f"temp{idx}", "temp_c": temp_c})
        return sensors

    def _thermal_zones(self) -> list[dict[str, Any]]:
        root = self._sys("class", "thermal")
        sensors: list[dict[str, Any]] = []
        preferred: list[dict[str, Any]] = []
        for name in sorted(self._listdir(root)):
            if not name.startswith("thermal_zone"):
                continue
            base = os.path.join(root, name)
            label = (_read_text(os.path.join(base, "type")) or name).strip() or name
            temp_c = _sane_temp_c(_read_int(os.path.join(base, "temp")))
            if temp_c is None:
                continue
            row = {"label": label, "temp_c": temp_c}
            if label == "x86_pkg_temp":
                preferred.append(row)
            else:
                sensors.append(row)
        return preferred + sensors

    def thermal_metrics(self) -> dict[str, Any]:
        hwmon_root = self._sys("class", "hwmon")
        preferred: list[dict[str, Any]] = []
        acpitz: list[dict[str, Any]] = []
        for name in sorted(self._listdir(hwmon_root)):
            if not name.startswith("hwmon"):
                continue
            base = os.path.join(hwmon_root, name)
            chip = (_read_text(os.path.join(base, "name")) or "").strip()
            if chip not in HWMON_CPU_NAMES:
                continue
            rows = self._hwmon_temps(base)
            if chip in HWMON_PREFERRED:
                preferred.extend(rows)
            elif chip == "acpitz":
                acpitz.extend(rows)
        sensors = preferred or acpitz or self._thermal_zones()
        cpu_temp = None
        for row in sensors:
            label = str(row.get("label") or "")
            if label.startswith("Package") or label == "x86_pkg_temp":
                cpu_temp = row.get("temp_c")
                break
        if cpu_temp is None and sensors:
            cpu_temp = max(float(row["temp_c"]) for row in sensors)
        return {"cpu_temp_c": cpu_temp, "sensors": sensors[:4]}

    def load_metrics(self) -> dict[str, Any]:
        text = _read_text(self._proc("loadavg"))
        values: list[float] | None = None
        if text:
            bits = text.split()
            try:
                values = [float(bits[0]), float(bits[1]), float(bits[2])]
            except (IndexError, ValueError):
                values = None
        if values is None:
            try:
                loaded = os.getloadavg()
                values = [float(loaded[0]), float(loaded[1]), float(loaded[2])]
            except (OSError, AttributeError):
                values = None
        if values is None:
            return {"m1": None, "m5": None, "m15": None}
        return {
            "m1": round(values[0], 2),
            "m5": round(values[1], 2),
            "m15": round(values[2], 2),
        }

    def collect(self) -> dict[str, Any]:
        return {
            "cpu": self.cpu_metrics(),
            "ram": self.ram_metrics(),
            "thermal": self.thermal_metrics(),
            "load": self.load_metrics(),
        }


class WakeError(RuntimeError):
    """Clean wake.sock / ctl failure (including empty stdout, N-01)."""


def hostname_from_host_header(host: str) -> str:
    value = (host or "").strip()
    if not value:
        return ""
    if value.startswith("["):
        end = value.find("]")
        if end != -1:
            return value[1:end].lower()
    if value.count(":") == 1:
        return value.rsplit(":", 1)[0].lower()
    return value.lower()


def hostname_from_origin(origin: str) -> str:
    parsed = urlparse(origin or "")
    return (parsed.hostname or "").lower()


def origin_matches_host(origin: str, host: str) -> bool:
    origin_host = hostname_from_origin(origin)
    host_name = hostname_from_host_header(host)
    return bool(origin_host) and bool(host_name) and origin_host == host_name


def content_type_is_json(value: str | None) -> bool:
    raw = (value or "").split(";", 1)[0].strip().lower()
    return raw == "application/json"


class WakeSocketClient:
    """AF_UNIX client for the Phase 5a allowlisted wake socket."""

    def __init__(self, path: str, status_ttl: float = STATUS_FAST_TTL_SEC):
        self.path = path
        self.status_ttl = max(STATUS_FAST_TTL_SEC, float(status_ttl))
        self._cache_lock = threading.Lock()
        self._status_cache: dict[str, Any] | None = None
        self._status_cache_ts = 0.0

    def invalidate_status(self) -> None:
        with self._cache_lock:
            self._status_cache = None
            self._status_cache_ts = 0.0

    def _connect(self, timeout: float) -> socket.socket:
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.settimeout(timeout)
        sock.connect(self.path)
        return sock

    def _read_until_eof(self, sock: socket.socket) -> str:
        chunks: list[bytes] = []
        while True:
            data = sock.recv(65536)
            if not data:
                break
            chunks.append(data)
        return b"".join(chunks).decode("utf-8", errors="replace")

    def request(self, command: str, timeout: float = 30.0) -> str:
        sock = self._connect(timeout)
        try:
            sock.sendall((command + "\n").encode("utf-8"))
            return self._read_until_eof(sock)
        except OSError as exc:
            raise WakeError(f"wake socket {command} failed: {exc}") from exc
        finally:
            try:
                sock.close()
            except OSError:
                pass

    def _require_stdout(self, command: str, raw: str) -> str:
        if not (raw or "").strip():
            raise WakeError(f"empty {command} stdout")
        return raw

    def status_fast(self) -> dict[str, Any]:
        now = time.monotonic()
        with self._cache_lock:
            if (
                self._status_cache is not None
                and (now - self._status_cache_ts) < self.status_ttl
            ):
                return dict(self._status_cache)
        raw = self._require_stdout("STATUS_FAST", self.request("STATUS_FAST", timeout=15.0))
        try:
            parsed = MA.parse_ctl_json_stdout(raw)
        except json.JSONDecodeError as exc:
            raise WakeError(f"STATUS_FAST JSON invalid: {exc}") from exc
        with self._cache_lock:
            self._status_cache = dict(parsed)
            self._status_cache_ts = time.monotonic()
        return dict(parsed)

    def _ok_action(self, command: str) -> dict[str, Any]:
        raw = self._require_stdout(command, self.request(command, timeout=60.0))
        try:
            parsed = MA.parse_ctl_json_stdout(raw)
        except json.JSONDecodeError as exc:
            raise WakeError(f"{command} JSON invalid: {exc}") from exc
        if not parsed.get("ok", False):
            raise WakeError(str(parsed.get("error") or f"{command} failed"))
        return parsed

    def touch(self) -> dict[str, Any]:
        return self._ok_action("TOUCH")

    def stop(self) -> dict[str, Any]:
        parsed = self._ok_action("STOP")
        self.invalidate_status()
        return parsed

    def refresh_snapshot(self) -> dict[str, Any]:
        raw = self._require_stdout(
            "REFRESH_SNAPSHOT", self.request("REFRESH_SNAPSHOT", timeout=180.0)
        )
        try:
            parsed = MA.parse_ctl_json_stdout(raw)
        except json.JSONDecodeError as exc:
            raise WakeError(f"REFRESH_SNAPSHOT JSON invalid: {exc}") from exc
        return parsed

    def ensure_up_stream(self, profile: str) -> Iterator[dict[str, Any]]:
        command = "ENSURE_UP_SOLO" if profile == "solo" else "ENSURE_UP_NORMAL"
        sock = self._connect(ENSURE_UP_TIMEOUT_SEC)
        buf = b""
        saw_payload = False
        try:
            sock.sendall((command + "\n").encode("utf-8"))
            while True:
                data = sock.recv(65536)
                if not data:
                    break
                buf += data
                while b"\n" in buf:
                    line, buf = buf.split(b"\n", 1)
                    text = line.decode("utf-8", errors="replace").strip()
                    if not text:
                        continue
                    saw_payload = True
                    try:
                        obj = json.loads(text)
                    except json.JSONDecodeError as exc:
                        raise WakeError(f"{command} NDJSON invalid: {exc}") from exc
                    if not isinstance(obj, dict):
                        raise WakeError(f"{command} NDJSON is not an object")
                    yield obj
            tail = buf.decode("utf-8", errors="replace").strip()
            if tail:
                saw_payload = True
                try:
                    obj = json.loads(tail)
                except json.JSONDecodeError as exc:
                    raise WakeError(f"{command} NDJSON invalid: {exc}") from exc
                if isinstance(obj, dict):
                    yield obj
            if not saw_payload:
                raise WakeError(f"empty {command} stdout")
        except OSError as exc:
            raise WakeError(f"wake socket {command} failed: {exc}") from exc
        finally:
            try:
                sock.close()
            except OSError:
                pass
            self.invalidate_status()


class AppState:
    def __init__(
        self,
        *,
        wake_sock: str,
        idle_exit_sec: int,
        sleep_exit_delay: float,
        proc_root: str = "/proc",
        sys_root: str = "/sys",
        metrics_cache_sec: float = METRICS_CACHE_SEC,
        diag_sock: str = DEFAULT_DIAG_SOCK,
        demonioeh_sock: str = DEFAULT_DEMONIOEH_SOCK,
    ):
        self.cfg = MA.Config.from_env()
        self.retriever = MA.Retriever(self.cfg, json_mode=True, lazy_embedder=True)
        self.retriever.discover()
        self.handoffs = MA.HandoffStore(self.cfg.handoffs_dir)
        self.sessions = MA.SessionStore(self.cfg.sessions_dir)
        self.quips = MA.QuipRotator(
            self.cfg.quip_state,
            fallback_state_file=self.cfg.sessions_dir / ".quip-idx",
        )
        self.builder = MA.PromptBuilder(ctx_size=self.cfg.ctx_size)
        self.llm = MA.LLMClient(self.cfg)
        self.wake = WakeSocketClient(wake_sock)
        self.diag = MA.DiagClient(diag_sock, allow_local_fallback=False)
        self.demonioeh = MA.DemonioehClient(
            exec_sock=demonioeh_sock, allow_local_fallback=False
        )
        self.idle_exit_sec = int(idle_exit_sec)
        self.sleep_exit_delay = float(sleep_exit_delay)
        self.lock = threading.RLock()
        self.wake_in_progress = False
        self.chat_in_progress = False
        self.sleep_in_progress = False
        self.tracker: MA.StartupTracker | None = None
        self.wake_quip = ""
        self.active_profile = "stopped"
        self.active_requests = 0
        self.last_http_ts = time.monotonic()
        self.server: socketserver.BaseServer | None = None
        self.shutting_down = False
        self._idle_stop = threading.Event()
        self.metrics = HostMetricsCollector(proc_root=proc_root, sys_root=sys_root)
        self.metrics_cache_sec = float(metrics_cache_sec)
        self._metrics_lock = threading.Lock()
        self._metrics_cache: dict[str, Any] | None = None
        self._metrics_cache_ts = 0.0

    def begin_request(self) -> None:
        with self.lock:
            self.active_requests += 1
            self.last_http_ts = time.monotonic()

    def end_request(self) -> None:
        with self.lock:
            self.active_requests = max(0, self.active_requests - 1)
            self.last_http_ts = time.monotonic()

    def llm_health_ok(self) -> bool:
        return bool(self.llm.health_ok())

    def embedder_loaded(self) -> bool:
        return self.retriever.embedder is not None

    def safe_status_fast(self) -> dict[str, Any]:
        payload = dict(MA.DEFAULT_STATUS_FAST)
        payload["timing_estimates"] = dict(MA.DEFAULT_TIMING_ESTIMATES)
        try:
            parsed = self.wake.status_fast()
        except (WakeError, OSError, json.JSONDecodeError):
            return payload
        payload.update(parsed)
        estimates = parsed.get("timing_estimates")
        if isinstance(estimates, dict):
            merged = dict(MA.DEFAULT_TIMING_ESTIMATES)
            for key in ("normal", "solo"):
                if isinstance(estimates.get(key), dict):
                    merged[key] = {**MA.DEFAULT_TIMING_ESTIMATES[key], **estimates[key]}
            payload["timing_estimates"] = merged
        return payload

    def llm_state(self) -> str:
        with self.lock:
            loading = self.wake_in_progress or (
                self.tracker is not None and self.tracker.state in {"pending", "running"}
            )
        if loading:
            return "loading"
        if self.llm_health_ok():
            return "ready"
        return "asleep"

    def metrics_llm_state(self) -> str:
        with self.lock:
            if self.wake_in_progress:
                return "loading"
            if self.chat_in_progress:
                return "ready"
        return self.llm_state()

    def metrics_profile(self, llm_state: str) -> str:
        if llm_state == "ready" and self.active_profile in {"normal", "solo"}:
            return self.active_profile
        if llm_state == "asleep":
            return "stopped"
        return "normal"

    def host_metrics(self) -> dict[str, Any]:
        now = time.monotonic()
        with self._metrics_lock:
            if (
                self._metrics_cache is not None
                and self.metrics_cache_sec > 0
                and (now - self._metrics_cache_ts) < self.metrics_cache_sec
            ):
                cached = self._metrics_cache
                return {
                    "cpu": dict(cached["cpu"]),
                    "ram": dict(cached["ram"]),
                    "thermal": {
                        "cpu_temp_c": cached["thermal"].get("cpu_temp_c"),
                        "sensors": [dict(row) for row in cached["thermal"].get("sensors") or []],
                    },
                    "load": dict(cached["load"]),
                }
            payload = self.metrics.collect()
            self._metrics_cache = payload
            self._metrics_cache_ts = now
            return payload

    def current_profile(self, status: dict[str, Any] | None = None) -> str:
        if not self.llm_health_ok():
            return "stopped"
        status = status or self.safe_status_fast()
        profile = str(status.get("profile") or self.active_profile or "normal")
        if profile in {"normal", "solo"}:
            return profile
        return self.active_profile if self.active_profile in {"normal", "solo"} else "normal"

    def bundle_rows(self) -> list[dict[str, Any]]:
        if not self.retriever.bundles:
            self.retriever.discover()
        return [
            {
                "file": b.path.name,
                "bundle_id": b.bundle_id,
                "scopes": b.scopes,
                "vectors": b.has_vec,
            }
            for b in self.retriever.bundles
        ]

    def scope_rows(self) -> list[dict[str, Any]]:
        if not self.retriever.bundles:
            self.retriever.discover()
        counts = self.retriever.scope_counts()
        return [
            {"scope": scope, "chunks": counts.get(scope, 0)}
            for scope in self.retriever.available_scopes()
        ]

    def handoff_items(self) -> list[dict[str, Any]]:
        last_name = ""
        last_path = self.handoffs.last_used_path()
        try:
            if last_path.is_symlink() or last_path.is_file():
                last_name = last_path.resolve().name
        except OSError:
            last_name = ""
        items: list[dict[str, Any]] = []
        for path in reversed(self.handoffs.list_versions()):
            match = MA.HANDOFF_NAME_RE.fullmatch(path.name)
            if not match:
                continue
            try:
                text = path.read_text(encoding="utf-8", errors="replace")
            except OSError:
                text = ""
            short, _marked = self.handoffs.extract_short(text)
            items.append(
                {
                    "version": f"v{int(match.group(1)):04d}",
                    "filename": path.name,
                    "date": match.group(2),
                    "slug": match.group(3),
                    "is_last_used": path.name == last_name,
                    "short_context": short,
                }
            )
        return items

    def tracker_snapshot(self) -> dict[str, Any]:
        with self.lock:
            tracker = self.tracker
            quip = self.wake_quip
            wake_in_progress = self.wake_in_progress
        if tracker is None:
            ready = self.llm_health_ok()
            return {
                "ok": True,
                "state": "ready" if ready else "asleep",
                "profile": self.current_profile() if ready else "stopped",
                "model": "",
                "tasks": [],
                "current_task": None,
                "completed_tasks": 0,
                "total_tasks": 0,
                "remaining_tasks": 0,
                "elapsed_sec": 0,
                "est_total_sec": 0,
                "est_remaining_sec": 0,
                "overtime": False,
                "error": "",
                "quip": quip,
                "wake_in_progress": wake_in_progress,
            }
        snap = tracker.snapshot()
        snap["ok"] = snap.get("state") != "error"
        snap["quip"] = quip
        snap["wake_in_progress"] = wake_in_progress
        return snap

    def request_shutdown(self) -> None:
        server = self.server
        if server is None:
            return
        with self.lock:
            if self.shutting_down:
                return
            self.shutting_down = True
        self._idle_stop.set()

        def _shutdown() -> None:
            try:
                server.shutdown()
            except Exception:
                pass

        threading.Thread(target=_shutdown, name="murray-api-shutdown", daemon=True).start()

    def schedule_shutdown(self, delay: float) -> None:
        def _later() -> None:
            time.sleep(max(0.0, float(delay)))
            self.request_shutdown()

        threading.Thread(target=_later, name="murray-api-sleep-exit", daemon=True).start()

    def idle_watchdog_loop(self) -> None:
        interval = min(15.0, max(0.2, float(self.idle_exit_sec) / 2.0))
        while not self._idle_stop.wait(interval):
            if self.idle_exit_sec <= 0:
                continue
            with self.lock:
                idle_enough = (
                    self.active_requests == 0
                    and not self.wake_in_progress
                    and not self.chat_in_progress
                    and not self.sleep_in_progress
                    and (time.monotonic() - self.last_http_ts) >= float(self.idle_exit_sec)
                    and not self.shutting_down
                )
            if not idle_enough:
                continue
            if self.llm_health_ok():
                continue
            self.request_shutdown()
            return

    def reset_asleep(self) -> None:
        with self.lock:
            self.tracker = None
            self.wake_quip = ""
            self.active_profile = "stopped"
            self.wake_in_progress = False

    def run_wake(self, profile: str, fresh_snapshot: bool, preload: bool) -> None:
        tracker = self.tracker
        try:
            if tracker is None:
                raise WakeError("startup tracker missing")
            if fresh_snapshot:
                tracker.mark_task("refresh_snapshot", "running")
                try:
                    self.wake.refresh_snapshot()
                except WakeError:
                    pass
                self.retriever.reload_bundles()
                tracker.mark_task("refresh_snapshot", "done")
            saw_done = False
            for event in self.wake.ensure_up_stream(profile):
                tracker.apply_ctl_event(event)
                if event.get("event") == "error":
                    err = str(event.get("error") or tracker.error or "ensure-up failed")
                    raise WakeError(err)
                if event.get("event") == "done":
                    saw_done = True
            if tracker.state == "error":
                raise WakeError(tracker.error or "ensure-up failed")
            if not saw_done:
                raise WakeError("ensure-up ended without done")
            if preload:
                tracker.mark_task("prepare_kb", "running")
                self.retriever.discover()
                self.retriever.preload_embedder()
                tracker.mark_task("prepare_kb", "done")
            if tracker.remaining_tasks() == 0 and tracker.state != "error":
                tracker.state = "ready"
            with self.lock:
                self.active_profile = profile
        except Exception as exc:  # noqa: BLE001 — surface exact wake error
            if tracker is not None:
                tracker.state = "error"
                if not tracker.error:
                    tracker.error = str(exc)
        finally:
            with self.lock:
                self.wake_in_progress = False
            self.wake.invalidate_status()


def make_handler(state: AppState):
    class AskAPIHandler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def setup(self) -> None:
            super().setup()
            self._sse_lock = threading.Lock()

        def address_string(self) -> str:
            addr = self.client_address
            if not isinstance(addr, tuple):
                return "unix"
            return super().address_string()

        def log_message(self, fmt: str, *args: Any) -> None:
            sys.stderr.write("[murray-ask-api] " + (fmt % args) + "\n")

        def _send_json(self, code: int, payload: dict[str, Any]) -> None:
            body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-cache")
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(body)
            self.wfile.flush()

        def _sse_begin(self) -> None:
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream; charset=utf-8")
            self.send_header("Cache-Control", "no-cache")
            self.send_header("X-Accel-Buffering", "no")
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.flush()

        def _sse_event(self, event: str, payload: dict[str, Any]) -> None:
            data = json.dumps(payload, ensure_ascii=False)
            chunk = f"event: {event}\ndata: {data}\n\n".encode("utf-8")
            with self._sse_lock:
                self.wfile.write(chunk)
                self.wfile.flush()

        def _sse_keepalive(self) -> None:
            with self._sse_lock:
                self.wfile.write(b": keepalive\n\n")
                self.wfile.flush()

        def _read_chunked_body(self) -> bytes | None:
            decoded = bytearray()
            while True:
                line = self.rfile.readline()
                if not line or not line.endswith(b"\r\n"):
                    self._send_json(400, {"ok": False, "error": "invalid_chunked_body"})
                    return None
                size_token = line[:-2].split(b";", 1)[0].strip()
                try:
                    size = int(size_token, 16)
                except ValueError:
                    self._send_json(400, {"ok": False, "error": "invalid_chunked_body"})
                    return None
                if size < 0:
                    self._send_json(400, {"ok": False, "error": "invalid_chunked_body"})
                    return None
                if size == 0:
                    while True:
                        trailer = self.rfile.readline()
                        if not trailer:
                            self._send_json(
                                400, {"ok": False, "error": "invalid_chunked_body"}
                            )
                            return None
                        if trailer in {b"\r\n", b"\n"}:
                            break
                        if not trailer.endswith(b"\r\n"):
                            self._send_json(
                                400, {"ok": False, "error": "invalid_chunked_body"}
                            )
                            return None
                    return bytes(decoded)
                if len(decoded) + size > MAX_BODY_BYTES:
                    self._send_json(413, {"ok": False, "error": "payload_too_large"})
                    return None
                chunk = self.rfile.read(size)
                if len(chunk) != size:
                    self._send_json(400, {"ok": False, "error": "invalid_chunked_body"})
                    return None
                crlf = self.rfile.read(2)
                if crlf != b"\r\n":
                    self._send_json(400, {"ok": False, "error": "invalid_chunked_body"})
                    return None
                decoded.extend(chunk)

        def _read_post_json(self) -> dict[str, Any] | None:
            if not content_type_is_json(self.headers.get("Content-Type")):
                self._send_json(
                    415, {"ok": False, "error": "unsupported_media_type"}
                )
                return None
            origin = self.headers.get("Origin")
            if origin and not origin_matches_host(origin, self.headers.get("Host") or ""):
                self._send_json(403, {"ok": False, "error": "origin_mismatch"})
                return None
            if "chunked" in (self.headers.get("Transfer-Encoding") or "").lower():
                raw = self._read_chunked_body()
                if raw is None:
                    return None
                if not raw:
                    raw = b"{}"
            else:
                length_raw = self.headers.get("Content-Length") or "0"
                try:
                    length = int(length_raw)
                except ValueError:
                    self._send_json(400, {"ok": False, "error": "invalid_content_length"})
                    return None
                if length < 0:
                    self._send_json(400, {"ok": False, "error": "invalid_content_length"})
                    return None
                if length > MAX_BODY_BYTES:
                    remaining = min(length, MAX_BODY_BYTES + 65536)
                    while remaining > 0:
                        chunk = self.rfile.read(min(65536, remaining))
                        if not chunk:
                            break
                        remaining -= len(chunk)
                    self._send_json(413, {"ok": False, "error": "payload_too_large"})
                    return None
                raw = self.rfile.read(length) if length else b"{}"
            try:
                payload = json.loads(raw.decode("utf-8") or "{}")
            except (UnicodeDecodeError, json.JSONDecodeError):
                self._send_json(400, {"ok": False, "error": "invalid_json"})
                return None
            if not isinstance(payload, dict):
                self._send_json(400, {"ok": False, "error": "invalid_json"})
                return None
            return payload

        def do_GET(self) -> None:  # noqa: N802
            state.begin_request()
            try:
                path = urlparse(self.path).path
                if path == "/api/ask/preflight":
                    self._handle_preflight()
                elif path == "/api/ask/health":
                    self._handle_health()
                elif path == "/api/ask/metrics":
                    self._handle_metrics()
                elif path == "/api/ask/contexts":
                    self._handle_contexts()
                elif path == "/api/ask/handoffs":
                    self._handle_handoffs()
                elif path == "/api/ask/wake/status":
                    self._handle_wake_status()
                elif path == "/api/ask/wake/events":
                    self._handle_wake_events()
                elif path == "/api/ask/diag":
                    self._handle_diag()
                elif path == "/api/ask/demonioeh/status":
                    self._handle_demonioeh_status()
                else:
                    self._send_json(404, {"ok": False, "error": "not_found"})
            except (BrokenPipeError, ConnectionResetError):
                return
            except Exception as exc:  # noqa: BLE001
                try:
                    self._send_json(500, {"ok": False, "error": str(exc)})
                except (BrokenPipeError, ConnectionResetError):
                    return
            finally:
                state.end_request()

        def do_POST(self) -> None:  # noqa: N802
            state.begin_request()
            try:
                path = urlparse(self.path).path
                body = self._read_post_json()
                if body is None:
                    return
                if path == "/api/ask/wake":
                    self._handle_wake(body)
                elif path == "/api/ask/sleep":
                    self._handle_sleep()
                elif path == "/api/ask/chat":
                    self._handle_chat(body)
                elif path == "/api/ask/handoffs/save":
                    self._handle_handoff_save(body)
                elif path == "/api/ask/demonioeh/arm":
                    self._handle_demonioeh_arm(body)
                elif path == "/api/ask/demonioeh/disarm":
                    self._handle_demonioeh_disarm(body)
                elif path == "/api/ask/demonioeh/approve":
                    self._handle_demonioeh_approve(body)
                elif path == "/api/ask/demonioeh/reject":
                    self._handle_demonioeh_reject(body)
                elif path == "/api/ask/demonioeh/rollback":
                    self._handle_demonioeh_rollback(body)
                else:
                    self._send_json(404, {"ok": False, "error": "not_found"})
            except (BrokenPipeError, ConnectionResetError):
                return
            except Exception as exc:  # noqa: BLE001
                try:
                    self._send_json(500, {"ok": False, "error": str(exc)})
                except (BrokenPipeError, ConnectionResetError):
                    return
            finally:
                state.end_request()

        def _handle_preflight(self) -> None:
            status = state.safe_status_fast()
            llm_state = state.llm_state()
            profile = state.current_profile(status) if llm_state == "ready" else "stopped"
            model = str(status.get("model") or "")
            mem = int(status.get("mem_available_mib") or 0)
            estimates = status.get("timing_estimates") or MA.DEFAULT_TIMING_ESTIMATES
            keep_portal = status.get("llm_solo_keep_portal", True)
            solo_enabled = not (
                keep_portal is False or keep_portal == 0 or keep_portal == "0"
            )
            normal_est = 30
            solo_est = 170
            if isinstance(estimates, dict):
                if isinstance(estimates.get("normal"), dict):
                    normal_est = int(estimates["normal"].get("total_sec") or 30)
                if isinstance(estimates.get("solo"), dict):
                    solo_est = int(estimates["solo"].get("total_sec") or 170)
            items = state.handoff_items()
            payload = {
                "ok": True,
                "llm_state": llm_state,
                "active_profile": profile,
                "active_model": model if llm_state == "ready" else "",
                "mem_available_mib": mem,
                "evidence_max_default": int(
                    status.get("llm_evidence_max") or MA.evidence_max_from_env()
                ),
                "api_idle_exit_sec": state.idle_exit_sec,
                "profiles": [
                    {
                        "id": "normal",
                        "label": "Normal (4B)",
                        "model": str(
                            status.get("llm_model_normal")
                            or MA.DEFAULT_STATUS_FAST["llm_model_normal"]
                        ),
                        "mem_limit": str(status.get("llm_mem_normal") or "6g"),
                        "mem_min_mib": int(status.get("normal_mem_min_mib") or 6656),
                        "est_total_sec": normal_est,
                        "pauses_media": False,
                        "enabled": True,
                        "ram_ok": mem >= int(status.get("normal_mem_min_mib") or 6656),
                    },
                    {
                        "id": "solo",
                        "label": "Solo (30B-A3B)",
                        "model": str(
                            status.get("llm_model_solo")
                            or MA.DEFAULT_STATUS_FAST["llm_model_solo"]
                        ),
                        "mem_limit": str(status.get("llm_mem_solo") or "15872m"),
                        "mem_min_mib": int(status.get("solo_mem_min_mib") or 15104),
                        "est_total_sec": solo_est,
                        "pauses_media": True,
                        "enabled": solo_enabled,
                        "ram_ok": mem >= int(status.get("solo_mem_min_mib") or 15104),
                    },
                ],
                "scopes": state.scope_rows(),
                "handoffs": {"count": len(items), "items": items},
                "wake_status": state.tracker_snapshot(),
            }
            self._send_json(200, payload)

        def _handle_metrics(self) -> None:
            llm_state = state.metrics_llm_state()
            host = state.host_metrics()
            payload = {
                "ok": True,
                "ts": time.time(),
                "llm_state": llm_state,
                "profile": state.metrics_profile(llm_state),
                "chat_in_progress": bool(state.chat_in_progress),
                "wake_in_progress": bool(state.wake_in_progress),
                "embedder_loaded": state.embedder_loaded(),
                "cpu": host.get("cpu") or {},
                "ram": host.get("ram") or {},
                "thermal": host.get("thermal") or {"cpu_temp_c": None, "sensors": []},
                "load": host.get("load") or {},
            }
            self._send_json(200, payload)

        def _handle_diag(self) -> None:
            query = parse_qs(urlparse(self.path).query)
            domain_raw = (query.get("domain") or ["summary"])[0]
            service_raw = (query.get("service") or [""])[0]
            tail_raw = (query.get("tail") or ["40"])[0]
            try:
                domain = MA.validate_diag_domain(domain_raw)
                service = MA.validate_diag_service(service_raw or None)
                tail = MA.clamp_diag_tail(int(tail_raw))
            except (TypeError, ValueError):
                self._send_json(400, {"ok": False, "error": "invalid_diag_request"})
                return
            if not state.diag.diag_sock or not os.path.exists(state.diag.diag_sock):
                self._send_json(503, {"ok": False, "error": "diag_unavailable"})
                return
            try:
                payload = state.diag.query(domain=domain, service=service, tail=tail)
            except RuntimeError:
                self._send_json(503, {"ok": False, "error": "diag_unavailable"})
                return
            self._send_json(200, payload)

        def _demonioeh_http_code(self, payload: dict[str, Any]) -> int:
            if payload.get("ok") or payload.get("status") == "executed":
                return 200
            err = str(payload.get("error") or "")
            if err == "demonioeh_disabled":
                return 403
            if err == "demonioeh_unavailable":
                return 503
            if err in {"proposal_not_found", "backup_not_found", "script_missing"}:
                return 404
            if err in {"proposal_not_pending", "script_tampered", "demonioeh_disarmed"}:
                return 409
            return 400

        def _call_demonioeh(self, fn_name: str, *args: Any, **kwargs: Any) -> tuple[int, dict[str, Any]]:
            try:
                payload = getattr(state.demonioeh, fn_name)(*args, **kwargs)
            except RuntimeError:
                return 503, {"ok": False, "error": "demonioeh_unavailable"}
            if not isinstance(payload, dict):
                return 503, {"ok": False, "error": "demonioeh_unavailable"}
            return self._demonioeh_http_code(payload), payload

        def _handle_demonioeh_status(self) -> None:
            try:
                payload = state.demonioeh.status()
            except RuntimeError:
                self._send_json(
                    200,
                    {
                        "ok": True,
                        "available": False,
                        "enabled": False,
                        "armed": False,
                        "mode": "off",
                    },
                )
                return
            if not isinstance(payload, dict):
                self._send_json(
                    200,
                    {
                        "ok": True,
                        "available": False,
                        "enabled": False,
                        "armed": False,
                        "mode": "off",
                    },
                )
                return
            out = dict(payload)
            out["available"] = True
            out.setdefault("ok", True)
            self._send_json(200, out)

        def _handle_demonioeh_arm(self, body: dict[str, Any]) -> None:
            mode = str(body.get("mode") or "").strip()
            if mode not in {"supervised", "unchained"}:
                self._send_json(400, {"ok": False, "error": "invalid_mode"})
                return
            ttl_raw = body.get("ttl_sec", 1800)
            if isinstance(ttl_raw, bool) or not isinstance(ttl_raw, int):
                if ttl_raw is None:
                    ttl_raw = 1800
                else:
                    self._send_json(400, {"ok": False, "error": "invalid_ttl_sec"})
                    return
            armed_by = body.get("armed_by", "api")
            if armed_by is None:
                armed_by = "api"
            if not isinstance(armed_by, str):
                self._send_json(400, {"ok": False, "error": "invalid_armed_by"})
                return
            code, payload = self._call_demonioeh(
                "arm", mode, ttl_sec=int(ttl_raw), armed_by=armed_by
            )
            self._send_json(code, payload)

        def _handle_demonioeh_disarm(self, body: dict[str, Any]) -> None:
            reason = body.get("reason", "api")
            if reason is None:
                reason = "api"
            if not isinstance(reason, str):
                self._send_json(400, {"ok": False, "error": "invalid_reason"})
                return
            code, payload = self._call_demonioeh("disarm", reason=reason)
            self._send_json(code, payload)

        def _handle_demonioeh_approve(self, body: dict[str, Any]) -> None:
            proposal_id = body.get("proposal_id")
            if not isinstance(proposal_id, str) or not proposal_id:
                self._send_json(400, {"ok": False, "error": "invalid_proposal_id"})
                return
            approved_by = body.get("approved_by", "api")
            if approved_by is None:
                approved_by = "api"
            if not isinstance(approved_by, str):
                self._send_json(400, {"ok": False, "error": "invalid_approved_by"})
                return
            override = body.get("override_circuit_breaker", False)
            if override is None:
                override = False
            if not isinstance(override, bool):
                self._send_json(400, {"ok": False, "error": "invalid_override"})
                return
            code, payload = self._call_demonioeh(
                "approve",
                proposal_id,
                approved_by=approved_by,
                override_circuit_breaker=override,
            )
            self._send_json(code, payload)

        def _handle_demonioeh_reject(self, body: dict[str, Any]) -> None:
            proposal_id = body.get("proposal_id")
            if not isinstance(proposal_id, str) or not proposal_id:
                self._send_json(400, {"ok": False, "error": "invalid_proposal_id"})
                return
            rejected_by = body.get("rejected_by", "api")
            if rejected_by is None:
                rejected_by = "api"
            reason = body.get("reason", "")
            if reason is None:
                reason = ""
            if not isinstance(rejected_by, str) or not isinstance(reason, str):
                self._send_json(400, {"ok": False, "error": "invalid_reject"})
                return
            code, payload = self._call_demonioeh(
                "reject", proposal_id, rejected_by=rejected_by, reason=reason
            )
            self._send_json(code, payload)

        def _handle_demonioeh_rollback(self, body: dict[str, Any]) -> None:
            run_id = body.get("run_id")
            if not isinstance(run_id, str) or not run_id:
                self._send_json(400, {"ok": False, "error": "invalid_run_id"})
                return
            code, payload = self._call_demonioeh("rollback", run_id)
            self._send_json(code, payload)

        def _handle_health(self) -> None:
            status = state.safe_status_fast()
            llm_state = state.llm_state()
            payload = {
                "ok": True,
                "llm_state": llm_state,
                "profile": state.current_profile(status) if llm_state == "ready" else "stopped",
                "model": str(status.get("model") or "") if llm_state == "ready" else "",
                "wake_in_progress": bool(state.wake_in_progress),
                "chat_in_progress": bool(state.chat_in_progress),
                "embedder_loaded": state.embedder_loaded(),
                "bundles": state.bundle_rows(),
            }
            self._send_json(200, payload)

        def _handle_contexts(self) -> None:
            self._send_json(
                200,
                {
                    "ok": True,
                    "scopes": state.scope_rows(),
                    "bundles": [b.path.name for b in state.retriever.bundles]
                    or [row["file"] for row in state.bundle_rows()],
                },
            )

        def _handle_handoffs(self) -> None:
            items = state.handoff_items()
            self._send_json(200, {"ok": True, "count": len(items), "handoffs": items})

        def _handle_wake_status(self) -> None:
            self._send_json(200, state.tracker_snapshot())

        def _handle_wake_events(self) -> None:
            self._sse_begin()
            last_blob = ""
            try:
                while True:
                    snap = state.tracker_snapshot()
                    blob = json.dumps(snap, sort_keys=True, ensure_ascii=False)
                    event_name = "progress"
                    if snap.get("state") == "ready":
                        event_name = "ready"
                    elif snap.get("state") == "error":
                        event_name = "error"
                    if blob != last_blob or event_name != "progress":
                        self._sse_event(event_name, snap)
                        last_blob = blob
                    if event_name in {"ready", "error"}:
                        return
                    if not state.wake_in_progress and snap.get("state") in {
                        "asleep",
                        "ready",
                    }:
                        return
                    time.sleep(WAKE_EVENTS_TICK_SEC)
            except (BrokenPipeError, ConnectionResetError):
                return

        def _busy_payload(self) -> dict[str, Any]:
            return {
                "ok": False,
                "error": "busy",
                "wake_in_progress": bool(state.wake_in_progress),
                "chat_in_progress": bool(state.chat_in_progress),
                "sleep_in_progress": bool(state.sleep_in_progress),
            }

        def _handle_wake(self, body: dict[str, Any]) -> None:
            profile = str(body.get("profile") or "normal").strip().lower()
            if profile not in {"normal", "solo"}:
                self._send_json(400, {"ok": False, "error": "invalid_profile"})
                return
            fresh = bool(body.get("fresh_snapshot"))
            preload = body.get("preload_embedder", True)
            preload = True if preload is None else bool(preload)
            mute = bool(body.get("mute_quips"))
            persona = str(body.get("persona") or "murray").strip().lower()
            status = state.safe_status_fast()
            already_ready_refresh = False
            with state.lock:
                if (
                    state.wake_in_progress
                    or state.chat_in_progress
                    or state.sleep_in_progress
                ):
                    self._send_json(409, self._busy_payload())
                    return
                already_ready = state.llm_health_ok()
                current = state.current_profile(status) if already_ready else "stopped"
                if already_ready and current == profile:
                    need_fresh = fresh
                    need_preload = preload
                    already_ready_refresh = bool(need_fresh or need_preload)
                    if already_ready_refresh:
                        state.wake_in_progress = True
                else:
                    need_fresh = False
                    need_preload = False
                    if profile == "solo":
                        state.retriever.unload_embedder()
                    state.wake_in_progress = True
                    model = (
                        status.get("llm_model_solo")
                        if profile == "solo"
                        else status.get("llm_model_normal")
                    ) or ""
                    state.tracker = MA.StartupTracker(
                        profile,
                        fresh_snapshot=fresh,
                        preload_embedder=preload,
                        timing_estimates=status.get("timing_estimates"),
                        model=str(model),
                    )
                    state.tracker.state = "running"
                    if mute or persona == "concise":
                        state.wake_quip = ""
                    else:
                        scopes = body.get("contexts") or []
                        label = ",".join(str(s) for s in scopes) if scopes else "all"
                        state.wake_quip = state.quips.next_quip(label)
                    thread = threading.Thread(
                        target=state.run_wake,
                        args=(profile, fresh, preload),
                        name="murray-api-wake",
                        daemon=True,
                    )
                    thread.start()
                    snap = state.tracker_snapshot()
                    snap["ok"] = True
                    snap["quip"] = state.wake_quip
                    self._send_json(202, snap)
                    return
            try:
                if need_fresh:
                    try:
                        state.wake.refresh_snapshot()
                    except WakeError:
                        pass
                    state.retriever.reload_bundles()
                if need_preload:
                    state.retriever.preload_embedder()
                snap = state.tracker_snapshot()
                snap["ok"] = True
                snap["state"] = "ready"
                snap["llm_state"] = "ready"
                snap["profile"] = profile
                expected_model = (
                    status.get("llm_model_solo")
                    if profile == "solo"
                    else status.get("llm_model_normal")
                ) or ""
                snap["model"] = str(status.get("model") or expected_model)
                self._send_json(200, snap)
            finally:
                if already_ready_refresh:
                    with state.lock:
                        state.wake_in_progress = False

        def _handle_sleep(self) -> None:
            with state.lock:
                if (
                    state.wake_in_progress
                    or state.chat_in_progress
                    or state.sleep_in_progress
                ):
                    self._send_json(409, self._busy_payload())
                    return
                state.sleep_in_progress = True
            try:
                try:
                    state.demonioeh.disarm(reason="sleep")
                except Exception:
                    pass
                state.retriever.unload_embedder()
                try:
                    state.wake.stop()
                except WakeError as exc:
                    self._send_json(500, {"ok": False, "error": str(exc)})
                    return
                state.reset_asleep()
                self._send_json(
                    200, {"ok": True, "llm_state": "asleep", "api_exiting": True}
                )
                state.schedule_shutdown(state.sleep_exit_delay)
            finally:
                with state.lock:
                    state.sleep_in_progress = False

        def _handle_chat(self, body: dict[str, Any]) -> None:
            message = str(body.get("message") or "").strip()
            if not message:
                self._send_json(400, {"ok": False, "error": "missing_message"})
                return
            if not state.llm_health_ok():
                self._send_json(
                    409, {"ok": False, "error": "llm_asleep_requires_wake"}
                )
                return
            with state.lock:
                if (
                    state.wake_in_progress
                    or state.chat_in_progress
                    or state.sleep_in_progress
                ):
                    self._send_json(409, self._busy_payload())
                    return
                state.chat_in_progress = True
            try:
                self._stream_chat(body, message)
            finally:
                with state.lock:
                    state.chat_in_progress = False

        def _client_watch_sock(self) -> socket.socket | None:
            sock = getattr(self, "connection", None)
            if sock is None:
                return None
            try:
                fd = sock.fileno()
            except (OSError, AttributeError, ValueError):
                return None
            if not isinstance(fd, int) or fd < 0:
                return None
            return sock

        def _wants_no_rag(self, body: dict[str, Any]) -> bool:
            if bool(body.get("no_rag")):
                return True
            contexts = body.get("contexts")
            if isinstance(contexts, str) and contexts.strip().lower() == "none":
                return True
            if (
                isinstance(contexts, list)
                and len(contexts) == 1
                and str(contexts[0]).strip().lower() == "none"
            ):
                return True
            return False

        def _llm_stream_chat(
            self,
            messages: list[dict[str, str]],
            *,
            think: bool,
            profile: str,
            max_tokens: int,
            cancel_event: threading.Event,
        ) -> Iterator[str]:
            kwargs: dict[str, Any] = {
                "think": think,
                "profile": profile,
                "max_tokens": max_tokens,
            }
            try:
                params = inspect.signature(state.llm.stream_chat).parameters
            except (TypeError, ValueError):
                params = {}
            if "cancel_event" in params or any(
                p.kind == inspect.Parameter.VAR_KEYWORD for p in params.values()
            ):
                kwargs["cancel_event"] = cancel_event
            return state.llm.stream_chat(messages, **kwargs)

        def _stream_chat(self, body: dict[str, Any], message: str) -> None:
            persona = str(body.get("persona") or "murray").strip().lower()
            concise = persona == "concise"
            mute = bool(body.get("mute_quips")) or concise
            deep = bool(body.get("deep"))
            think = bool(body.get("think"))
            resume = str(body.get("resume") or "none").strip() or "none"
            session_id = str(body.get("session_id") or "").strip() or f"api-{int(time.time())}"
            no_rag = self._wants_no_rag(body)
            diag_domain = str(body.get("diag_domain") or "").strip()
            allow_diag_tools = bool(body.get("allow_diag_tools"))
            allow_demonioeh_tools = bool(body.get("allow_demonioeh_tools"))
            demonioeh_mode = "off"
            if allow_demonioeh_tools:
                try:
                    live = state.demonioeh.status()
                except RuntimeError:
                    live = {}
                if (
                    isinstance(live, dict)
                    and live.get("enabled")
                    and live.get("armed")
                    and str(live.get("mode") or "") in {"supervised", "unchained"}
                ):
                    demonioeh_mode = str(live.get("mode"))
                else:
                    allow_demonioeh_tools = False
            demonioeh_on = demonioeh_mode in {"supervised", "unchained"}
            tools_on = bool(allow_diag_tools or demonioeh_on)
            max_steps = (
                MA.MAX_DEMONIOEH_TOOL_STEPS if demonioeh_on else MA.MAX_DIAG_TOOL_STEPS
            )
            diag_context = ""
            tool_context = ""
            contexts = body.get("contexts")
            context = None
            if isinstance(contexts, list) and contexts:
                context = ",".join(str(item) for item in contexts if str(item).strip())
            elif isinstance(contexts, str) and contexts.strip():
                context = contexts.strip()
            status_date = body.get("status_date")
            try:
                if status_date:
                    status_date = MA.validate_status_date(str(status_date))
                else:
                    status_date = None
                handoff = ""
                resume_mode = "short"
                if resume not in {"", "none"}:
                    handoff = state.handoffs.load(resume)
                    resume_mode = "full" if resume.endswith("full") or resume == "full" else "short"
            except (ValueError, FileNotFoundError, OSError) as exc:
                self._send_json(400, {"ok": False, "error": str(exc)})
                return

            session = state.sessions.load(session_id)
            status = state.safe_status_fast()
            profile = state.current_profile(status)
            session.profile = profile
            if deep:
                evidence_max = MA.EVIDENCE_MAX_DEEP
            else:
                evidence_max = MA.clamp_evidence_max(
                    int(status.get("llm_evidence_max") or MA.evidence_max_from_env())
                )
            builder = MA.PromptBuilder(ctx_size=state.cfg.ctx_size, evidence_max=evidence_max)

            if not hasattr(self, "_sse_lock"):
                self._sse_lock = threading.Lock()
            self._sse_begin()
            heartbeat = MA.Heartbeat(
                state.cfg.ctl_bin, interval=60.0, touch_fn=state.wake.touch
            )
            cancel_event = threading.Event()
            first_token_seen = threading.Event()
            stream_done = threading.Event()
            keepalive_active = threading.Event()

            def _keepalive_and_watch() -> None:
                poll_select = True
                sock = self._client_watch_sock()
                last_keepalive_at: float | None = None
                # Poll at most every 0.25s, but never slower than the keepalive
                # cadence so Phase 5c tests with SSE_KEEPALIVE_SEC=0.05 still fire.
                wait_s = min(0.25, max(0.01, float(SSE_KEEPALIVE_SEC)))
                while not stream_done.is_set() and not cancel_event.is_set():
                    if poll_select and sock is not None:
                        try:
                            readable, _, _ = select.select([sock], [], [], wait_s)
                        except (OSError, ValueError):
                            cancel_event.set()
                            return
                        if readable:
                            try:
                                peek = sock.recv(1, socket.MSG_PEEK)
                            except OSError:
                                cancel_event.set()
                                return
                            if peek == b"":
                                cancel_event.set()
                                return
                            if len(peek) > 0:
                                poll_select = False
                    else:
                        stream_done.wait(wait_s)
                    if (
                        keepalive_active.is_set()
                        and not first_token_seen.is_set()
                        and not stream_done.is_set()
                        and not cancel_event.is_set()
                    ):
                        now = time.monotonic()
                        if last_keepalive_at is None:
                            last_keepalive_at = now
                        elif now - last_keepalive_at >= SSE_KEEPALIVE_SEC:
                            try:
                                with self._sse_lock:
                                    if (
                                        stream_done.is_set()
                                        or cancel_event.is_set()
                                        or first_token_seen.is_set()
                                    ):
                                        continue
                                    self.wfile.write(b": keepalive\n\n")
                                    self.wfile.flush()
                                last_keepalive_at = time.monotonic()
                            except (BrokenPipeError, ConnectionResetError, OSError):
                                cancel_event.set()
                                return

            watch_thread = threading.Thread(
                target=_keepalive_and_watch,
                name="murray-api-sse-keepalive",
                daemon=True,
            )
            t0 = time.monotonic()
            token_iter: Iterator[str] | None = None
            watch_thread.start()
            try:
                if cancel_event.is_set():
                    return
                if not mute:
                    quip_label = "charla libre" if no_rag else (context or "all")
                    quip = state.quips.next_quip(quip_label)
                    self._sse_event("quip", {"text": quip})
                if diag_domain:
                    try:
                        domain = MA.validate_diag_domain(diag_domain)
                    except ValueError as exc:
                        self._sse_event("error", {"error": str(exc)})
                        return
                    self._sse_event(
                        "tool",
                        {"kind": "diag", "phase": "call", "domain": domain},
                    )
                    if cancel_event.is_set():
                        return
                    try:
                        diag_payload = state.diag.query(domain=domain)
                        diag_context = MA.format_diag_for_prompt(diag_payload)
                    except (RuntimeError, ValueError) as exc:
                        diag_payload = {"ok": False, "error": str(exc)}
                        diag_context = MA.format_diag_for_prompt(diag_payload)
                    self._sse_event(
                        "tool",
                        {
                            "kind": "diag",
                            "phase": "result",
                            "domain": domain,
                            "payload": diag_payload,
                        },
                    )
                if no_rag:
                    hits, label = [], "none"
                    session.scopes_label = "none"
                    packed = builder.build(
                        question=message,
                        concise=concise,
                        hits=[],
                        handoff=handoff,
                        history=session.history,
                        resume_mode=resume_mode,
                        no_rag=True,
                        diag_tools_enabled=allow_diag_tools,
                        diag_context=diag_context,
                        demonioeh_mode=demonioeh_mode,
                        tool_context=tool_context,
                    )
                    citations: list[dict[str, Any]] = []
                    self._sse_event("sources", {"citations": citations})
                    self._sse_event(
                        "status",
                        {
                            "stage": "prefill",
                            "prompt_tokens": packed.get("prompt_tokens"),
                            "chunks": 0,
                            "no_rag": True,
                        },
                    )
                else:
                    self._sse_event("status", {"stage": "retrieving"})
                    hits, label = MA.retrieve_for_question(
                        state.cfg, state.retriever, message, context, status_date
                    )
                    session.scopes_label = label
                    packed = builder.build(
                        question=message,
                        concise=concise,
                        hits=hits,
                        handoff=handoff,
                        history=session.history,
                        resume_mode=resume_mode,
                        diag_tools_enabled=allow_diag_tools,
                        diag_context=diag_context,
                        demonioeh_mode=demonioeh_mode,
                        tool_context=tool_context,
                    )
                    citations = [
                        {
                            "citation": hit.citation,
                            "score": hit.score,
                            "scope": hit.scope,
                        }
                        for hit in packed.get("hits") or hits
                    ]
                    self._sse_event("sources", {"citations": citations})
                    self._sse_event(
                        "status",
                        {
                            "stage": "prefill",
                            "prompt_tokens": packed.get("prompt_tokens"),
                            "chunks": len(packed.get("hits") or []),
                        },
                    )
                if cancel_event.is_set():
                    return
                heartbeat.start()
                keepalive_active.set()
                pieces: list[str] = []
                steps = 0
                answer = ""
                while True:
                    pieces = []
                    token_iter = self._llm_stream_chat(
                        packed["messages"],
                        think=think,
                        profile=profile,
                        max_tokens=max(128, int(packed.get("generation_headroom") or 128)),
                        cancel_event=cancel_event,
                    )
                    for delta in token_iter:
                        if cancel_event.is_set():
                            return
                        first_token_seen.set()
                        pieces.append(delta)
                        if not tools_on:
                            try:
                                self._sse_event("token", {"delta": delta})
                            except (BrokenPipeError, ConnectionResetError, OSError):
                                cancel_event.set()
                                return
                    if cancel_event.is_set():
                        return
                    answer = "".join(pieces)
                    raw_calls = MA.extract_tool_calls(answer) if tools_on else []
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
                    steps += 1
                    if call.get("tool") == "python_exec":
                        slug = str(call.get("slug") or "script")
                        code = str(call.get("code") or "")
                        summary = str(call.get("summary") or "")
                        timeout_sec = call.get("timeout_sec", 60)
                        if isinstance(timeout_sec, bool) or not isinstance(timeout_sec, int):
                            timeout_sec = 60
                        targets_raw = call.get("backup_targets")
                        targets = (
                            [str(item) for item in targets_raw if isinstance(item, str)]
                            if isinstance(targets_raw, list)
                            else []
                        )
                        if demonioeh_mode == "supervised":
                            try:
                                proposal = state.demonioeh.propose(
                                    slug,
                                    code,
                                    summary=summary,
                                    backup_targets=targets,
                                    timeout_sec=int(timeout_sec),
                                )
                            except RuntimeError:
                                proposal = {"ok": False, "error": "demonioeh_unavailable"}
                            if not proposal.get("ok"):
                                self._sse_event(
                                    "tool",
                                    {
                                        "kind": "python_result",
                                        "phase": "result",
                                        "step": steps,
                                        "ok": False,
                                        "error": proposal.get("error"),
                                        "detail": proposal.get("detail"),
                                    },
                                )
                                tool_context = MA.format_demonioeh_for_prompt(proposal)
                            else:
                                self._sse_event(
                                    "tool",
                                    {
                                        "kind": "python_proposal",
                                        "phase": "proposal",
                                        "step": steps,
                                        "proposal_id": proposal.get("proposal_id"),
                                        "slug": proposal.get("slug") or slug,
                                        "summary": proposal.get("summary") or summary,
                                        "risk": proposal.get("risk"),
                                        "reasons": proposal.get("reasons") or [],
                                        "breaker_hits": proposal.get("breaker_hits") or [],
                                        "backup_targets": proposal.get("backup_targets") or targets,
                                        "code": code,
                                        "status": "pending_approval",
                                    },
                                )
                                answer = MA.strip_tool_tags(answer)
                                if answer:
                                    self._sse_event("token", {"delta": answer})
                                session.last_hits = list(packed.get("hits") or hits)
                                session.last_answer = answer
                                session.last_question = message
                                session.history.append({"role": "user", "content": message})
                                session.history.append({"role": "assistant", "content": answer})
                                state.sessions.save(session)
                                self._sse_event(
                                    "done",
                                    {
                                        "session_id": session_id,
                                        "elapsed_s": round(time.monotonic() - t0, 3),
                                        "prompt_tokens": packed.get("prompt_tokens"),
                                        "pending_proposal_id": proposal.get("proposal_id"),
                                    },
                                )
                                return
                        else:
                            self._sse_event(
                                "tool",
                                {
                                    "kind": "python_exec",
                                    "phase": "call",
                                    "step": steps,
                                    "slug": slug,
                                    "summary": summary,
                                },
                            )
                            if cancel_event.is_set():
                                return
                            try:
                                result = state.demonioeh.run(
                                    slug,
                                    code,
                                    summary=summary,
                                    backup_targets=targets,
                                    timeout_sec=int(timeout_sec),
                                )
                            except RuntimeError:
                                result = {"ok": False, "error": "demonioeh_unavailable"}
                            self._sse_event(
                                "tool",
                                {
                                    "kind": "python_result",
                                    "phase": "result",
                                    "step": steps,
                                    "payload": result,
                                },
                            )
                            tool_context = MA.format_demonioeh_for_prompt(result)
                    else:
                        domain = str(call.get("domain") or "summary")
                        service = call.get("service")
                        self._sse_event(
                            "tool",
                            {
                                "kind": "diag",
                                "phase": "call",
                                "domain": domain,
                                "service": service,
                                "step": steps,
                            },
                        )
                        if cancel_event.is_set():
                            return
                        try:
                            diag_payload = state.diag.query(
                                domain=domain,
                                service=None if service in (None, "") else str(service),
                                tail=int(call.get("tail") or 40),
                            )
                            diag_context = MA.format_diag_for_prompt(diag_payload)
                        except (RuntimeError, ValueError, TypeError) as exc:
                            diag_payload = {"ok": False, "error": str(exc)}
                            diag_context = MA.format_diag_for_prompt(diag_payload)
                        self._sse_event(
                            "tool",
                            {
                                "kind": "diag",
                                "phase": "result",
                                "domain": domain,
                                "step": steps,
                                "payload": diag_payload,
                            },
                        )
                    packed = builder.build(
                        question=message,
                        concise=concise,
                        hits=hits if not no_rag else [],
                        handoff=handoff,
                        history=session.history,
                        resume_mode=resume_mode,
                        no_rag=no_rag,
                        diag_tools_enabled=allow_diag_tools and steps < max_steps,
                        diag_context=diag_context,
                        demonioeh_mode=demonioeh_mode if demonioeh_on and steps < max_steps else "off",
                        tool_context=tool_context,
                    )
                if tools_on:
                    answer = MA.strip_tool_tags(answer)
                    if answer:
                        self._sse_event("token", {"delta": answer})
                session.last_hits = list(packed.get("hits") or hits)
                session.last_answer = answer
                session.last_question = message
                session.history.append({"role": "user", "content": message})
                session.history.append({"role": "assistant", "content": answer})
                state.sessions.save(session)
                self._sse_event(
                    "done",
                    {
                        "session_id": session_id,
                        "elapsed_s": round(time.monotonic() - t0, 3),
                        "prompt_tokens": packed.get("prompt_tokens"),
                    },
                )
            except (BrokenPipeError, ConnectionResetError, OSError):
                cancel_event.set()
                return
            except Exception as exc:  # noqa: BLE001
                if cancel_event.is_set():
                    return
                try:
                    self._sse_event("error", {"error": str(exc)})
                except (BrokenPipeError, ConnectionResetError, OSError):
                    cancel_event.set()
                    return
            finally:
                stream_done.set()
                cancel_event.set()
                if token_iter is not None:
                    closer = getattr(token_iter, "close", None)
                    if callable(closer):
                        try:
                            closer()
                        except Exception:
                            pass
                if watch_thread.is_alive():
                    watch_thread.join(timeout=1.0)
                heartbeat.stop()

        def _handle_handoff_save(self, body: dict[str, Any]) -> None:
            session_id = str(body.get("session_id") or "").strip()
            slug = str(body.get("slug") or "").strip()
            if not session_id or not slug:
                self._send_json(400, {"ok": False, "error": "missing_session_or_slug"})
                return
            session_path = state.sessions.path_json(session_id)
            if not session_path.is_file():
                self._send_json(404, {"ok": False, "error": "session_not_found"})
                return
            session = state.sessions.load(session_id)
            try:
                fields = MA.synthesize_handoff_fields(session)
                path = state.handoffs.save(
                    slug,
                    profile=session.profile,
                    scopes=session.scopes_label,
                    goal=fields["goal"],
                    facts=fields["facts"],
                    blocker=fields["blocker"],
                    next_step=fields["next_step"],
                    extended=fields["extended"],
                    session_id=session.session_id,
                    status_date="",
                )
            except ValueError as exc:
                self._send_json(400, {"ok": False, "error": str(exc)})
                return
            text = path.read_text(encoding="utf-8")
            short, _marked = state.handoffs.extract_short(text)
            version = path.name.split("-", 1)[0]
            self._send_json(
                200,
                {
                    "ok": True,
                    "version": version,
                    "filename": path.name,
                    "short_context": short,
                    "markdown": text,
                },
            )

    return AskAPIHandler


class ThreadingUnixHTTPServer(socketserver.ThreadingUnixStreamServer):
    daemon_threads = True
    allow_reuse_address = True


class ThreadingTCPHTTPServer(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True


def systemd_listen_fds() -> bool:
    listen_pid = os.environ.get("LISTEN_PID", "")
    listen_fds = os.environ.get("LISTEN_FDS", "")
    if listen_pid != str(os.getpid()):
        return False
    try:
        return int(listen_fds) >= 1
    except ValueError:
        return False


def attach_systemd_socket() -> socket.socket:
    sock = socket.fromfd(SD_LISTEN_FD, socket.AF_UNIX, socket.SOCK_STREAM)
    os.close(SD_LISTEN_FD)
    sock.setblocking(True)
    return sock


def parse_tcp(value: str) -> tuple[str, int]:
    if ":" not in value:
        raise argparse.ArgumentTypeError("expected host:port")
    host, port_s = value.rsplit(":", 1)
    return host, int(port_s)


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="murray-ask-api",
        description="Zero-idle socket-activated Murray Ask HTTP/SSE API",
    )
    parser.add_argument("--unix-socket", default=None)
    parser.add_argument("--listen-tcp", default=None)
    parser.add_argument(
        "--wake-sock",
        default=os.environ.get("MURRAY_WAKE_SOCK", DEFAULT_WAKE_SOCK),
    )
    parser.add_argument(
        "--diag-sock",
        default=os.environ.get("MURRAY_DIAG_SOCK", DEFAULT_DIAG_SOCK),
    )
    parser.add_argument(
        "--demonioeh-sock",
        default=os.environ.get("MURRAY_DEMONIOEH_SOCK", DEFAULT_DEMONIOEH_SOCK),
    )
    parser.add_argument(
        "--idle-exit-sec",
        type=int,
        default=int(os.environ.get("API_IDLE_EXIT_SEC", str(DEFAULT_IDLE_EXIT_SEC))),
    )
    parser.add_argument(
        "--sleep-exit-delay",
        type=float,
        default=float(
            os.environ.get("API_SLEEP_EXIT_DELAY", str(DEFAULT_SLEEP_EXIT_DELAY))
        ),
    )
    return parser


def create_server(
    handler,
    *,
    unix_socket: str | None,
    listen_tcp: str | None,
    systemd: bool,
) -> tuple[socketserver.BaseServer, str | None]:
    owned_unix: str | None = None
    if unix_socket:
        path = unix_socket
        if os.path.exists(path):
            os.unlink(path)
        server = ThreadingUnixHTTPServer(path, handler)
        owned_unix = path
        try:
            os.chmod(path, 0o660)
        except OSError:
            pass
        return server, owned_unix
    if listen_tcp:
        host, port = parse_tcp(listen_tcp)
        server = ThreadingTCPHTTPServer((host, port), handler)
        return server, None
    if systemd:
        sock = attach_systemd_socket()
        server = ThreadingUnixHTTPServer(
            "/run/murray-llm/api/http.sock", handler, bind_and_activate=False
        )
        server.socket = sock
        server.server_address = sock.getsockname()
        return server, None
    raise RuntimeError(
        "no listen socket: pass --unix-socket or --listen-tcp, or run under systemd socket activation"
    )


def serve_forever(state: AppState, server: socketserver.BaseServer) -> None:
    state.server = server
    watchdog = threading.Thread(
        target=state.idle_watchdog_loop, name="murray-api-idle", daemon=True
    )
    watchdog.start()
    try:
        server.serve_forever(poll_interval=0.2)
    finally:
        state._idle_stop.set()
        try:
            server.server_close()
        except Exception:
            pass
        try:
            state.retriever.close()
        except Exception:
            pass


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    systemd = systemd_listen_fds() and not args.unix_socket and not args.listen_tcp
    state = AppState(
        wake_sock=args.wake_sock,
        idle_exit_sec=args.idle_exit_sec,
        sleep_exit_delay=args.sleep_exit_delay,
        diag_sock=args.diag_sock,
        demonioeh_sock=args.demonioeh_sock,
    )
    handler = make_handler(state)
    owned_unix = None
    try:
        server, owned_unix = create_server(
            handler,
            unix_socket=args.unix_socket,
            listen_tcp=args.listen_tcp,
            systemd=systemd,
        )
        serve_forever(state, server)
        return 0
    except Exception as exc:  # noqa: BLE001
        sys.stderr.write(f"murray-ask-api: {exc}\n")
        traceback.print_exc(file=sys.stderr)
        return 1
    finally:
        if owned_unix:
            try:
                os.unlink(owned_unix)
            except OSError:
                pass
        os.environ.pop("LISTEN_PID", None)
        os.environ.pop("LISTEN_FDS", None)


if __name__ == "__main__":
    sys.exit(main())
