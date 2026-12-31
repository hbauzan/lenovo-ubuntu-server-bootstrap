#!/usr/bin/env python3
"""Read-only deterministic diagnostics for fandango3. Stdlib only. Secrets redacted."""
from __future__ import annotations

import argparse
import json
import os
import re
import socket
import ssl
import stat
import subprocess
import sys
import time
import urllib.error
import urllib.request
from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Callable, Iterable
from urllib.parse import urlparse

SCHEMA_VERSION = 1
SERVICE_RE = re.compile(r"^[a-z0-9._-]{1,40}$")
DOMAINS = ("summary", "os", "net", "storage", "docker", "arr", "media", "portal", "all")
CMD_TIMEOUT_SEC = 5.0
HTTP_TIMEOUT_SEC = 3.0
MAX_CAPTURE_BYTES = 64 * 1024
LOG_CAPTURE_BYTES = 16 * 1024
TAIL_DEFAULT = 40
TAIL_MIN = 0
TAIL_MAX = 200

EXPECTED_CONTAINERS = (
    "portainer",
    "jellyfin",
    "qbittorrent",
    "byparr",
    "prowlarr",
    "sonarr",
    "radarr",
    "lidarr",
    "bazarr",
    "samba",
    "scumm-portal",
    "murray-llm",
)
CRITICAL_UNITS = (
    "docker.service",
    "avahi-daemon.service",
    "systemd-networkd.service",
    "ufw.service",
    "cockpit.socket",
    "media-config-backup.timer",
    "murray-llm-idle-watchdog.timer",
    "murray-llm-wake.socket",
    "murray-ask-api.socket",
    "murray-ask-api.service",
    "murray-daily-snapshot.timer",
)
ARR_SERVICES = {
    "prowlarr": {"port": 9696, "api": "v1"},
    "sonarr": {"port": 8989, "api": "v3"},
    "radarr": {"port": 7878, "api": "v3"},
    "lidarr": {"port": 8686, "api": "v1"},
}
HWMON_CPU_NAMES = {"coretemp", "k10temp", "zenpower", "acpitz"}

PEM_RE = re.compile(
    r"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----.*?-----END [A-Z0-9 ]*PRIVATE KEY-----",
    re.DOTALL,
)
AUTH_RE = re.compile(r"(?i)(Authorization:\s*)(Bearer|Basic)\s+\S+")
XML_API_RE = re.compile(r"(?i)<ApiKey>[^<]*</ApiKey>")
XML_PASS_RE = re.compile(r"(?i)<Password>[^<]*</Password>")
URL_CRED_RE = re.compile(
    r"([a-zA-Z][a-zA-Z0-9+.-]{0,32}://)([^/\s:@]{1,128}):([^/\s@]{1,256})@"
)
QUERY_RE = re.compile(
    r"(?i)([?&](?:apikey|api[_-]?key|token|key|secret|password|pass|claim)=)[^&\s]+"
)
ASSIGN_RE = re.compile(
    r"(?i)\b(?!Authorization\b)([A-Z0-9_.-]{0,48}(?:password|passwd|pass|secret|api[_-]?key|token|auth|claim|encryption[_-]?key)[A-Z0-9_.-]{0,24})\s*[:=]\s*\S+"
)
GENERIC_RE = re.compile(
    r"(?i)(password|passwd|pass|secret|api[_-]?key|token|auth|claim|encryption[_-]?key)\s*[:=]\s*\S+"
)
HTTP_429_RE = re.compile(r"\b429\b")
INDEXER_FAILURE_FIELDS = (
    "mostRecentFailure",
    "initialFailure",
    "message",
    "lastError",
    "error",
    "failure",
)
ASSERT_RES = (
    re.compile(r"BEGIN [A-Z0-9 ]*PRIVATE KEY"),
    re.compile(r"(?i)<ApiKey>(?!\[REDACTED\])[^<\s][^<]*</ApiKey>"),
    re.compile(r"(?i)<Password>(?!\[REDACTED\])[^<\s][^<]*</Password>"),
    re.compile(r"(?i)Authorization:\s*(?:Bearer|Basic)\s+(?!\[REDACTED\])\S+"),
    re.compile(r"[a-zA-Z][a-zA-Z0-9+.-]{0,32}://[^/\s:@]{1,128}:(?!\[REDACTED\]@)[^/\s@]{1,256}@"),
    re.compile(
        r"(?i)(?:MEDIA_PASS|PLEX_CLAIM|BACKUP_ENCRYPTION_KEY)\s*[:=]\s*(?!\[REDACTED\])\S+"
    ),
)

CmdRunner = Callable[..., dict[str, Any]]
HttpProbe = Callable[..., dict[str, Any]]


class DiagError(ValueError):
    """CLI/boundary validation error."""


def utc_now() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def clamp_tail(value: int) -> int:
    return max(TAIL_MIN, min(TAIL_MAX, int(value)))


def validate_service(service: str | None) -> str | None:
    if service is None or service == "":
        return None
    if not SERVICE_RE.fullmatch(service):
        raise DiagError(f"invalid --service {service!r}: must match {SERVICE_RE.pattern}")
    return service


def parse_env_file(path: Path) -> dict[str, str]:
    values: dict[str, str] = {}
    try:
        raw = path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return values
    for line in raw.splitlines():
        stripped = line.strip()
        if not stripped or stripped.startswith("#") or "=" not in stripped:
            continue
        key, value = stripped.split("=", 1)
        values[key.strip()] = value.strip().strip("'").strip('"')
    return values


def collect_live_secrets(
    env_file: Path | str,
    backup_env: Path | str,
    config_root: Path | str,
) -> list[str]:
    secrets: list[str] = []
    env_path = Path(env_file)
    backup_path = Path(backup_env)
    cfg_root = Path(config_root)

    env_vals = parse_env_file(env_path) if env_path.is_file() else {}
    for key in ("MEDIA_PASS", "PLEX_CLAIM"):
        value = env_vals.get(key, "")
        if len(value) >= 6:
            secrets.append(value)

    backup_vals = parse_env_file(backup_path) if backup_path.is_file() else {}
    backup_key = backup_vals.get("BACKUP_ENCRYPTION_KEY", "")
    if len(backup_key) >= 6:
        secrets.append(backup_key)

    xml_re = re.compile(r"<ApiKey>\s*([^<]+?)\s*</ApiKey>", re.IGNORECASE)
    if cfg_root.is_dir():
        for xml_path in sorted(cfg_root.glob("*/config.xml")):
            try:
                xml_text = xml_path.read_text(encoding="utf-8", errors="replace")
            except OSError:
                continue
            for match in xml_re.finditer(xml_text):
                value = match.group(1).strip()
                if len(value) >= 16:
                    secrets.append(value)

    def extract_bazarr_apikey(cfg_path: Path) -> str:
        try:
            raw = cfg_path.read_text(encoding="utf-8", errors="replace")
        except OSError:
            return ""
        suffix = cfg_path.suffix.lower()
        in_auth = False
        if suffix in {".yaml", ".yml"}:
            for line in raw.splitlines():
                if line.startswith("auth:"):
                    in_auth = True
                    continue
                if line and not line[:1].isspace():
                    in_auth = False
                if in_auth:
                    stripped = line.lstrip()
                    if stripped.startswith("apikey:"):
                        value = stripped.split(":", 1)[1]
                        return "".join(ch for ch in value if ch not in "\"' \t")
        else:
            for line in raw.splitlines():
                stripped = line.strip()
                if stripped.lower() == "[auth]":
                    in_auth = True
                    continue
                if stripped.startswith("["):
                    in_auth = False
                if in_auth and "=" in line:
                    key, value = line.split("=", 1)
                    if key.strip().lower() == "apikey":
                        return "".join(value.split())
        return ""

    for bazarr_cfg in (
        cfg_root / "bazarr" / "config" / "config.yaml",
        cfg_root / "bazarr" / "config.yaml",
        cfg_root / "bazarr" / "config" / "config.ini",
        cfg_root / "bazarr" / "config.ini",
    ):
        if not bazarr_cfg.is_file():
            continue
        bazarr_key = extract_bazarr_apikey(bazarr_cfg)
        if len(bazarr_key) >= 16:
            secrets.append(bazarr_key)

    unique: list[str] = []
    seen: set[str] = set()
    for item in sorted(set(secrets), key=len, reverse=True):
        if item and item not in seen and item != "[REDACTED]":
            seen.add(item)
            unique.append(item)
    return unique


def redact_text(text: str, secrets: Iterable[str] | None = None) -> str:
    if not text:
        return text
    text = PEM_RE.sub("[REDACTED PRIVATE KEY]", text)
    text = AUTH_RE.sub(r"\1\2 [REDACTED]", text)
    text = XML_API_RE.sub("<ApiKey>[REDACTED]</ApiKey>", text)
    text = XML_PASS_RE.sub("<Password>[REDACTED]</Password>", text)
    text = URL_CRED_RE.sub(r"\1\2:[REDACTED]@", text)
    text = QUERY_RE.sub(r"\1[REDACTED]", text)
    text = ASSIGN_RE.sub(r"\1=[REDACTED]", text)
    text = GENERIC_RE.sub(r"\1=[REDACTED]", text)
    for secret in secrets or ():
        if secret:
            text = text.replace(secret, "[REDACTED]")
    return text


def redact_obj(obj: Any, secrets: Iterable[str] | None = None) -> Any:
    if isinstance(obj, str):
        return redact_text(obj, secrets)
    if isinstance(obj, dict):
        return {str(k): redact_obj(v, secrets) for k, v in obj.items()}
    if isinstance(obj, list):
        return [redact_obj(item, secrets) for item in obj]
    if isinstance(obj, tuple):
        return [redact_obj(item, secrets) for item in obj]
    return obj


def assert_no_secret_leaks(text: str, secrets: Iterable[str] | None = None) -> None:
    problems: list[str] = []
    for pattern in ASSERT_RES:
        if pattern.search(text):
            problems.append(pattern.pattern)
    for secret in secrets or ():
        if secret and secret in text:
            problems.append("live-secret-literal")
            break
    if problems:
        raise AssertionError("secret leak after redaction: " + "; ".join(problems[:6]))


def _truncate(text: str, max_bytes: int) -> tuple[str, bool]:
    raw = text.encode("utf-8", errors="replace")
    if len(raw) <= max_bytes:
        return text, False
    clipped = raw[:max_bytes].decode("utf-8", errors="ignore")
    return clipped + "\n[truncated]", True


def default_cmd_runner(
    argv: list[str],
    timeout: float = CMD_TIMEOUT_SEC,
    max_bytes: int = MAX_CAPTURE_BYTES,
) -> dict[str, Any]:
    timeout = min(float(timeout), CMD_TIMEOUT_SEC)
    try:
        proc = subprocess.run(
            argv,
            capture_output=True,
            timeout=timeout,
            shell=False,
            check=False,
        )
    except FileNotFoundError:
        return {
            "ok": False,
            "argv": list(argv),
            "returncode": None,
            "stdout": "",
            "stderr": "",
            "error": "missing",
            "truncated": False,
        }
    except subprocess.TimeoutExpired as exc:
        stdout = (exc.stdout or b"").decode("utf-8", errors="replace") if isinstance(exc.stdout, (bytes, bytearray)) else str(exc.stdout or "")
        stderr = (exc.stderr or b"").decode("utf-8", errors="replace") if isinstance(exc.stderr, (bytes, bytearray)) else str(exc.stderr or "")
        stdout, trunc_out = _truncate(stdout, max_bytes)
        stderr, trunc_err = _truncate(stderr, max_bytes)
        return {
            "ok": False,
            "argv": list(argv),
            "returncode": None,
            "stdout": stdout,
            "stderr": stderr,
            "error": "timeout",
            "truncated": trunc_out or trunc_err,
        }
    except OSError as exc:
        return {
            "ok": False,
            "argv": list(argv),
            "returncode": None,
            "stdout": "",
            "stderr": str(exc),
            "error": "oserror",
            "truncated": False,
        }
    stdout, trunc_out = _truncate(proc.stdout.decode("utf-8", errors="replace"), max_bytes)
    stderr, trunc_err = _truncate(proc.stderr.decode("utf-8", errors="replace"), max_bytes)
    return {
        "ok": proc.returncode == 0,
        "argv": list(argv),
        "returncode": proc.returncode,
        "stdout": stdout,
        "stderr": stderr,
        "error": None if proc.returncode == 0 else "exit",
        "truncated": trunc_out or trunc_err,
    }


def _zero_wake_guard(url: str) -> None:
    parsed = urlparse(url)
    path = parsed.path or ""
    if "/api/ask" in path or path.startswith("/api/ask"):
        raise DiagError(f"zero-wake invariant: refusing HTTP {path}")


def default_http_probe(
    url: str,
    headers: dict[str, str] | None = None,
    timeout: float = HTTP_TIMEOUT_SEC,
    insecure_tls: bool = False,
    max_bytes: int = MAX_CAPTURE_BYTES,
) -> dict[str, Any]:
    _zero_wake_guard(url)
    timeout = min(float(timeout), HTTP_TIMEOUT_SEC)
    req = urllib.request.Request(url, headers=headers or {}, method="GET")
    context = None
    if urlparse(url).scheme == "https":
        context = ssl.create_default_context()
        if insecure_tls:
            context.check_hostname = False
            context.verify_mode = ssl.CERT_NONE
    started = time.monotonic()
    try:
        with urllib.request.urlopen(req, timeout=timeout, context=context) as resp:
            body = resp.read(max_bytes + 1)
            latency_ms = int((time.monotonic() - started) * 1000)
            truncated = len(body) > max_bytes
            text = body[:max_bytes].decode("utf-8", errors="replace")
            return {
                "ok": 200 <= int(resp.status) < 400,
                "url": url,
                "status": int(resp.status),
                "latency_ms": latency_ms,
                "body": text,
                "error": None,
                "truncated": truncated,
            }
    except urllib.error.HTTPError as exc:
        latency_ms = int((time.monotonic() - started) * 1000)
        try:
            body = exc.read(max_bytes).decode("utf-8", errors="replace")
        except Exception:
            body = ""
        return {
            "ok": False,
            "url": url,
            "status": int(exc.code),
            "latency_ms": latency_ms,
            "body": body,
            "error": "http",
            "truncated": False,
        }
    except (urllib.error.URLError, TimeoutError, socket.timeout, OSError) as exc:
        latency_ms = int((time.monotonic() - started) * 1000)
        return {
            "ok": False,
            "url": url,
            "status": None,
            "latency_ms": latency_ms,
            "body": "",
            "error": type(exc).__name__,
            "truncated": False,
        }


@dataclass
class DiagContext:
    proc_root: Path = Path("/proc")
    sys_root: Path = Path("/sys")
    env_file: Path = Path("/opt/stacks/media/.env")
    backup_env: Path = Path("/etc/media-backup.env")
    config_root: Path = Path("/opt/stacks/media/config")
    stack_dir: Path = Path("/opt/stacks/media")
    media_root: Path = Path("/srv/media")
    ai_root: Path = Path("/srv/ai-kb")
    os_release: Path = Path("/etc/os-release")
    netplan_dir: Path = Path("/etc/netplan")
    resolv_conf: Path = Path("/etc/resolv.conf")
    dri_path: Path = Path("/dev/dri/renderD128")
    cmd_runner: CmdRunner = default_cmd_runner
    http_probe: HttpProbe = default_http_probe
    secrets: list[str] = field(default_factory=list)

    def refresh_secrets(self) -> list[str]:
        self.secrets = collect_live_secrets(self.env_file, self.backup_env, self.config_root)
        return self.secrets


def default_context() -> DiagContext:
    stack = Path(os.environ.get("STACK_DIR", "/opt/stacks/media"))
    env_file = Path(os.environ.get("ENV_FILE", str(stack / ".env")))
    env_vals = parse_env_file(env_file) if env_file.is_file() else {}
    config_root = Path(
        os.environ.get("CONFIG_ROOT")
        or env_vals.get("CONFIG_ROOT")
        or str(stack / "config")
    )
    ctx = DiagContext(
        proc_root=Path(os.environ.get("PROC_ROOT", "/proc")),
        sys_root=Path(os.environ.get("SYS_ROOT", "/sys")),
        env_file=env_file,
        backup_env=Path(os.environ.get("BACKUP_ENV", "/etc/media-backup.env")),
        config_root=config_root,
        stack_dir=stack,
        media_root=Path(os.environ.get("MEDIA_ROOT") or env_vals.get("MEDIA_ROOT") or "/srv/media"),
        ai_root=Path(os.environ.get("AI_ROOT") or env_vals.get("AI_ROOT") or "/srv/ai-kb"),
    )
    ctx.refresh_secrets()
    return ctx


def api_host_from_env(ctx: DiagContext) -> str:
    vals = parse_env_file(ctx.env_file) if ctx.env_file.is_file() else {}
    bind_addr = vals.get("BIND_ADDR", "0.0.0.0")
    if not bind_addr or bind_addr == "0.0.0.0":
        return "127.0.0.1"
    return bind_addr


def read_text(path: Path) -> str | None:
    try:
        return path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return None


def read_int(path: Path) -> int | None:
    text = read_text(path)
    if text is None:
        return None
    token = text.strip().split()
    if not token:
        return None
    try:
        return int(token[0])
    except ValueError:
        return None


def parse_os_release(path: Path) -> dict[str, str]:
    data: dict[str, str] = {}
    text = read_text(path)
    if not text:
        return data
    for line in text.splitlines():
        if "=" not in line or line.startswith("#"):
            continue
        key, value = line.split("=", 1)
        data[key] = value.strip().strip('"')
    return data


def parse_meminfo(text: str | None) -> dict[str, int | None]:
    wanted = {
        "MemTotal": "ram_total_kib",
        "MemAvailable": "ram_avail_kib",
        "SwapTotal": "swap_total_kib",
        "SwapFree": "swap_free_kib",
    }
    out: dict[str, int | None] = {v: None for v in wanted.values()}
    if not text:
        return out
    for line in text.splitlines():
        parts = line.split()
        if len(parts) >= 2 and parts[0].rstrip(":") in wanted:
            try:
                out[wanted[parts[0].rstrip(":")]] = int(parts[1])
            except ValueError:
                continue
    return out


def kib_to_mib(kib: int | None) -> int | None:
    if kib is None:
        return None
    return max(0, kib // 1024)


def sane_temp_c(raw: int | None) -> float | None:
    if raw is None:
        return None
    temp_c = round(raw / 1000.0, 1)
    if 0.0 < temp_c < 130.0:
        return temp_c
    return None


def collect_thermals(sys_root: Path) -> dict[str, Any]:
    sensors: list[dict[str, Any]] = []
    hwmon_root = sys_root / "class" / "hwmon"
    try:
        chips = sorted(hwmon_root.iterdir()) if hwmon_root.is_dir() else []
    except OSError:
        chips = []
    for chip_dir in chips:
        name = (read_text(chip_dir / "name") or "").strip()
        if name not in HWMON_CPU_NAMES:
            continue
        try:
            files = list(chip_dir.iterdir())
        except OSError:
            continue
        inputs: dict[str, int] = {}
        labels: dict[str, str] = {}
        for path in files:
            if path.name.startswith("temp") and path.name.endswith("_input"):
                idx = path.name[4:-6]
                value = read_int(path)
                if value is not None:
                    inputs[idx] = value
            elif path.name.startswith("temp") and path.name.endswith("_label"):
                idx = path.name[4:-6]
                labels[idx] = (read_text(path) or "").strip()
        for idx in sorted(inputs, key=lambda item: int(item) if item.isdigit() else 0):
            temp_c = sane_temp_c(inputs[idx])
            if temp_c is None:
                continue
            sensors.append({"chip": name, "label": labels.get(idx) or f"temp{idx}", "temp_c": temp_c})
    if not sensors:
        thermal_root = sys_root / "class" / "thermal"
        try:
            zones = sorted(thermal_root.iterdir()) if thermal_root.is_dir() else []
        except OSError:
            zones = []
        for zone in zones:
            if not zone.name.startswith("thermal_zone"):
                continue
            label = (read_text(zone / "type") or zone.name).strip()
            temp_c = sane_temp_c(read_int(zone / "temp"))
            if temp_c is None:
                continue
            sensors.append({"chip": "thermal", "label": label, "temp_c": temp_c})
    cpu_temp = None
    for row in sensors:
        label = str(row.get("label") or "")
        if label.startswith("Package") or label == "x86_pkg_temp":
            cpu_temp = row.get("temp_c")
            break
    if cpu_temp is None and sensors:
        cpu_temp = max(float(row["temp_c"]) for row in sensors)
    return {"cpu_temp_c": cpu_temp, "sensors": sensors[:8]}


def parse_pressure(text: str | None) -> dict[str, Any] | None:
    if not text:
        return None
    out: dict[str, Any] = {}
    for line in text.splitlines():
        parts = line.split()
        if not parts:
            continue
        kind = parts[0]
        metrics: dict[str, float] = {}
        for item in parts[1:]:
            if "=" not in item:
                continue
            key, value = item.split("=", 1)
            try:
                metrics[key] = float(value)
            except ValueError:
                continue
        out[kind] = metrics
    return out or None


def run_cmd(
    ctx: DiagContext,
    argv: list[str],
    max_bytes: int = MAX_CAPTURE_BYTES,
    redact: bool = True,
) -> dict[str, Any]:
    result = ctx.cmd_runner(argv, timeout=CMD_TIMEOUT_SEC, max_bytes=max_bytes)
    result = dict(result)
    if redact:
        result["stdout"] = redact_text(str(result.get("stdout") or ""), ctx.secrets)
        result["stderr"] = redact_text(str(result.get("stderr") or ""), ctx.secrets)
    return result


def parse_inspect_stdout(stdout: str) -> dict[str, Any] | None:
    if not stdout:
        return None
    try:
        parsed = extract_inspect(json.loads(stdout))
    except json.JSONDecodeError:
        return None
    return parsed or None


def http_get(
    ctx: DiagContext,
    url: str,
    headers: dict[str, str] | None = None,
    insecure_tls: bool = False,
) -> dict[str, Any]:
    _zero_wake_guard(url)
    result = ctx.http_probe(
        url,
        headers=headers,
        timeout=HTTP_TIMEOUT_SEC,
        insecure_tls=insecure_tls,
        max_bytes=MAX_CAPTURE_BYTES,
    )
    result = dict(result)
    result["url"] = redact_text(str(result.get("url") or url), ctx.secrets)
    result["body"] = redact_text(str(result.get("body") or ""), ctx.secrets)
    return result


def parse_json_body(probe: dict[str, Any]) -> Any:
    body = probe.get("body") or ""
    if not body:
        return None
    try:
        return json.loads(body)
    except json.JSONDecodeError:
        return None


def xml_api_key(config_root: Path, service: str) -> str:
    path = config_root / service / "config.xml"
    text = read_text(path) or ""
    match = re.search(r"<ApiKey>\s*([^<]+?)\s*</ApiKey>", text, re.IGNORECASE)
    return match.group(1).strip() if match else ""


def bazarr_api_key(config_root: Path) -> str:
    for cfg in (
        config_root / "bazarr" / "config" / "config.yaml",
        config_root / "bazarr" / "config.yaml",
        config_root / "bazarr" / "config" / "config.ini",
        config_root / "bazarr" / "config.ini",
    ):
        if not cfg.is_file():
            continue
        raw = read_text(cfg) or ""
        if cfg.suffix.lower() in {".yaml", ".yml"}:
            in_auth = False
            for line in raw.splitlines():
                if line.startswith("auth:"):
                    in_auth = True
                    continue
                if line and not line[:1].isspace():
                    in_auth = False
                if in_auth and line.lstrip().startswith("apikey:"):
                    value = line.split(":", 1)[1]
                    return "".join(ch for ch in value if ch not in "\"' \t")
        else:
            in_auth = False
            for line in raw.splitlines():
                stripped = line.strip()
                if stripped.lower() == "[auth]":
                    in_auth = True
                    continue
                if stripped.startswith("["):
                    in_auth = False
                if in_auth and "=" in line:
                    key, value = line.split("=", 1)
                    if key.strip().lower() == "apikey":
                        return "".join(value.split())
    return ""


def extract_inspect(raw: Any) -> dict[str, Any]:
    if isinstance(raw, list):
        raw = raw[0] if raw else {}
    if not isinstance(raw, dict):
        return {}
    state = raw.get("State") if isinstance(raw.get("State"), dict) else {}
    health = state.get("Health") if isinstance(state.get("Health"), dict) else {}
    mounts = []
    for mount in raw.get("Mounts") or []:
        if not isinstance(mount, dict):
            continue
        mounts.append(
            {
                "source": mount.get("Source"),
                "destination": mount.get("Destination"),
                "rw": mount.get("RW"),
            }
        )
    networks = []
    net_settings = raw.get("NetworkSettings") if isinstance(raw.get("NetworkSettings"), dict) else {}
    net_map = net_settings.get("Networks") if isinstance(net_settings.get("Networks"), dict) else {}
    networks = sorted(str(name) for name in net_map)
    ports = net_settings.get("Ports") if isinstance(net_settings.get("Ports"), dict) else {}
    name = str(raw.get("Name") or "").lstrip("/")
    return {
        "name": name,
        "status": state.get("Status"),
        "health": health.get("Status") if health else None,
        "exit_code": state.get("ExitCode"),
        "oom_killed": state.get("OOMKilled"),
        "restart_count": raw.get("RestartCount"),
        "started_at": state.get("StartedAt"),
        "image": raw.get("Image"),
        "mounts": mounts,
        "networks": networks,
        "ports": ports,
    }


def mount_sources(inspect: dict[str, Any]) -> list[str]:
    sources = []
    for mount in inspect.get("mounts") or []:
        src = str(mount.get("source") or "")
        dst = str(mount.get("destination") or "")
        sources.append(src)
        sources.append(dst)
    return sources


def collect_os(ctx: DiagContext, service: str | None, tail: int) -> dict[str, Any]:
    warnings: list[str] = []
    os_release = parse_os_release(ctx.os_release)
    uname = run_cmd(ctx, ["uname", "-r"])
    uptime = read_text(ctx.proc_root / "uptime")
    loadavg = read_text(ctx.proc_root / "loadavg")
    mem = parse_meminfo(read_text(ctx.proc_root / "meminfo"))
    pressure = {
        "cpu": parse_pressure(read_text(ctx.proc_root / "pressure" / "cpu")),
        "memory": parse_pressure(read_text(ctx.proc_root / "pressure" / "memory")),
        "io": parse_pressure(read_text(ctx.proc_root / "pressure" / "io")),
    }
    failed = run_cmd(ctx, ["systemctl", "--failed", "--plain", "--no-legend"])
    units: dict[str, Any] = {}
    unit_names = list(CRITICAL_UNITS)
    if service:
        unit_guess = service if "." in service else f"{service}.service"
        if unit_guess not in unit_names:
            unit_names.append(unit_guess)
    for unit in unit_names:
        shown = run_cmd(
            ctx,
            ["systemctl", "show", "-p", "LoadState,ActiveState,SubState,UnitFileState", "--", unit],
        )
        parsed: dict[str, str] = {}
        for line in (shown.get("stdout") or "").splitlines():
            if "=" in line:
                key, value = line.split("=", 1)
                parsed[key] = value
        units[unit] = parsed or {"available": bool(shown.get("ok")), "error": shown.get("error")}
        if shown.get("error") == "missing":
            warnings.append("systemctl missing")
            break
    journal_argv = [
        "journalctl",
        "-p",
        "err..emerg",
        "-n",
        str(tail),
        "--no-pager",
        "-o",
        "short-iso",
    ]
    if service:
        journal_argv.extend(["-u", service])
    journal = run_cmd(ctx, journal_argv, max_bytes=LOG_CAPTURE_BYTES)
    if not os_release:
        warnings.append("os-release unavailable")
    if mem["ram_total_kib"] is None:
        warnings.append("meminfo unavailable")
    ram_total = kib_to_mib(mem["ram_total_kib"])
    ram_avail = kib_to_mib(mem["ram_avail_kib"])
    swap_total = kib_to_mib(mem["swap_total_kib"])
    swap_free = kib_to_mib(mem["swap_free_kib"])
    swap_used = None if swap_total is None or swap_free is None else max(0, swap_total - swap_free)
    ram_used = None if ram_total is None or ram_avail is None else max(0, ram_total - ram_avail)
    return {
        "os_release": {
            "id": os_release.get("ID"),
            "version_id": os_release.get("VERSION_ID"),
            "pretty_name": os_release.get("PRETTY_NAME"),
        },
        "kernel": (uname.get("stdout") or "").strip() or None,
        "uptime": (uptime or "").strip() or None,
        "loadavg": (loadavg or "").strip() or None,
        "memory": {
            "ram_total_mib": ram_total,
            "ram_avail_mib": ram_avail,
            "ram_used_mib": ram_used,
            "swap_total_mib": swap_total,
            "swap_used_mib": swap_used,
        },
        "pressure": pressure,
        "thermals": collect_thermals(ctx.sys_root),
        "failed_units": (failed.get("stdout") or "").strip(),
        "units": units,
        "journal_err": journal.get("stdout") or "",
        "warnings": sorted(set(warnings)),
    }


def collect_net(ctx: DiagContext) -> dict[str, Any]:
    warnings: list[str] = []
    commands = {
        "addr": ["ip", "-br", "addr"],
        "route": ["ip", "route"],
        "wifi_link": ["iw", "dev", "wlp3s0", "link"],
        "wifi_power": ["iw", "dev", "wlp3s0", "get", "power_save"],
        "rfkill": ["rfkill", "list"],
        "ufw": ["ufw", "status"],
        "sockets": ["ss", "-tlnup"],
        "avahi": ["systemctl", "is-active", "avahi-daemon.service"],
    }
    out: dict[str, Any] = {}
    for key, argv in commands.items():
        result = run_cmd(ctx, argv)
        out[key] = {
            "ok": result.get("ok"),
            "stdout": (result.get("stdout") or "").strip(),
            "error": result.get("error"),
        }
        if result.get("error") == "missing":
            warnings.append(f"{argv[0]} missing")
    resolv = read_text(ctx.resolv_conf)
    out["resolv_conf"] = resolv.strip() if resolv else None
    netplan: list[dict[str, Any]] = []
    try:
        files = sorted(ctx.netplan_dir.glob("*.yaml")) if ctx.netplan_dir.is_dir() else []
    except OSError:
        files = []
    for path in files:
        try:
            mode = stat.S_IMODE(path.stat().st_mode)
        except OSError:
            mode = None
        netplan.append(
            {
                "path": str(path),
                "mode": oct(mode) if mode is not None else None,
                "mode_ok": mode == 0o600,
            }
        )
    out["netplan"] = netplan
    out["warnings"] = sorted(set(warnings))
    return out


def collect_storage(ctx: DiagContext) -> dict[str, Any]:
    warnings: list[str] = []
    df = run_cmd(ctx, ["df", "-hP", "/", "/srv/media", "/srv/ai-kb", "/dev/shm"])
    lsblk = run_cmd(ctx, ["lsblk", "-o", "NAME,SIZE,TYPE,FSTYPE,MOUNTPOINT"])
    vgs = run_cmd(ctx, ["vgs"])
    lvs = run_cmd(ctx, ["lvs"])
    smart = run_cmd(ctx, ["smartctl", "-H", "-A", "/dev/sda"])
    iostat = run_cmd(ctx, ["iostat", "-xz", "1", "1"])
    for label, result in (("df", df), ("lsblk", lsblk), ("vgs", vgs), ("lvs", lvs), ("smartctl", smart), ("iostat", iostat)):
        if result.get("error") == "missing":
            warnings.append(f"{label} missing")
        elif not result.get("ok"):
            warnings.append(f"{label} unavailable")
    hardlinks: dict[str, Any] = {"same_device": None, "paths": {}}
    torrents = ctx.media_root / "torrents"
    library = ctx.media_root / "library"
    legacy = ctx.media_root / "media"
    if not os.path.exists(library) and os.path.exists(legacy):
        library = legacy
    for path in (torrents, library, ctx.media_root):
        try:
            st = path.stat()
            hardlinks["paths"][str(path)] = {"st_dev": st.st_dev, "exists": True}
        except OSError:
            hardlinks["paths"][str(path)] = {"st_dev": None, "exists": False}
    t_dev = hardlinks["paths"].get(str(torrents), {}).get("st_dev")
    l_dev = hardlinks["paths"].get(str(library), {}).get("st_dev")
    if t_dev is not None and l_dev is not None:
        hardlinks["same_device"] = t_dev == l_dev
    return {
        "df": (df.get("stdout") or "").strip(),
        "lsblk": (lsblk.get("stdout") or "").strip(),
        "vgs": (vgs.get("stdout") or "").strip() or None,
        "lvs": (lvs.get("stdout") or "").strip() or None,
        "smartctl": (smart.get("stdout") or "").strip() or None,
        "iostat": (iostat.get("stdout") or "").strip() or None,
        "hardlinks": hardlinks,
        "warnings": sorted(set(warnings)),
    }


def _container_names(service: str | None) -> list[str]:
    if service:
        return [service]
    return list(EXPECTED_CONTAINERS)


def collect_docker(
    ctx: DiagContext,
    service: str | None,
    tail: int,
    include_stats: bool,
    logs_for_unhealthy: bool,
) -> dict[str, Any]:
    warnings: list[str] = []
    ps = run_cmd(ctx, ["docker", "ps", "-a", "--format", "{{json .}}"], redact=False)
    if ps.get("error") == "missing":
        warnings.append("docker missing")
        return {
            "ps": [],
            "containers": {},
            "stats": None,
            "warnings": warnings,
        }
    rows = []
    for line in (ps.get("stdout") or "").splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            row = json.loads(line)
        except json.JSONDecodeError:
            warnings.append("docker ps parse error")
            continue
        if isinstance(row, dict):
            row.pop("Env", None)
            rows.append(redact_obj(row, ctx.secrets))
    containers: dict[str, Any] = {}
    for name in _container_names(service):
        inspected = run_cmd(ctx, ["docker", "inspect", name], redact=False)
        parsed: dict[str, Any] | None = None
        if inspected.get("ok") and inspected.get("stdout"):
            parsed = parse_inspect_stdout(str(inspected["stdout"]))
            if parsed is None:
                warnings.append(f"inspect parse error:{name}")
        if parsed is None:
            containers[name] = {"name": name, "status": "missing"}
            continue
        parsed = redact_obj(parsed, ctx.secrets)
        want_logs = bool(service) or (
            logs_for_unhealthy
            and (
                parsed.get("status") not in {"running", None}
                or parsed.get("health") in {"unhealthy"}
                or parsed.get("oom_killed") is True
            )
        )
        if want_logs:
            logs = run_cmd(
                ctx,
                ["docker", "logs", "--tail", str(tail), name],
                max_bytes=LOG_CAPTURE_BYTES,
            )
            parsed["logs"] = logs.get("stdout") or logs.get("stderr") or ""
            parsed["logs_truncated"] = bool(logs.get("truncated"))
        containers[name] = parsed
    stats = None
    if include_stats:
        stats_res = run_cmd(ctx, ["docker", "stats", "--no-stream"])
        stats = (stats_res.get("stdout") or "").strip() or None
        if not stats_res.get("ok"):
            warnings.append("docker stats unavailable")
    return {
        "ps": rows,
        "containers": containers,
        "stats": stats,
        "warnings": sorted(set(warnings)),
    }


def _row_has_http_429(row: dict[str, Any]) -> bool:
    for field in INDEXER_FAILURE_FIELDS:
        value = row.get(field)
        if value is None or value == "":
            continue
        if HTTP_429_RE.search(str(value)):
            return True
    return False


def _count_indexer_issues(payload: Any) -> dict[str, int]:
    disabled = 0
    http_429 = 0
    backoff = 0
    rows = payload if isinstance(payload, list) else []
    for row in rows:
        if not isinstance(row, dict):
            continue
        disabled_till = row.get("disabledTill") or row.get("disabled_till")
        if disabled_till:
            disabled += 1
            backoff += 1
        if _row_has_http_429(row):
            http_429 += 1
    return {"disabled": disabled, "http_429": http_429, "backoff": backoff, "total": len(rows)}


def _queue_stats(payload: Any) -> dict[str, int]:
    records: list[Any]
    total = 0
    if isinstance(payload, dict):
        records = list(payload.get("records") or [])
        total = int(payload.get("totalRecords") or len(records))
    elif isinstance(payload, list):
        records = payload
        total = len(records)
    else:
        records = []
    stuck = 0
    for row in records:
        if not isinstance(row, dict):
            continue
        status = str(row.get("status") or "").lower()
        tracked = str(row.get("trackedDownloadStatus") or "").lower()
        if status in {"delay", "failed", "warning"} or tracked in {"warning", "error"}:
            stuck += 1
    return {"total": total, "stuck": stuck}


def _internal_container_state(
    ctx: DiagContext, name: str, containers: dict[str, Any] | None
) -> dict[str, Any]:
    """Reachability from Docker health for services not published on the host."""
    if containers is None:
        inspected = run_cmd(ctx, ["docker", "inspect", name], redact=False)
        info = parse_inspect_stdout(str(inspected.get("stdout") or "")) if inspected.get("ok") else None
    else:
        info = containers.get(name)
    info = info or {}
    status = info.get("status") or "missing"
    health = info.get("health")
    return {
        "reachable": status == "running" and health in {"healthy", None},
        "internal_only": True,
        "docker_status": status,
        "docker_health": health,
    }


def collect_arr(
    ctx: DiagContext, service: str | None, containers: dict[str, Any] | None = None
) -> dict[str, Any]:
    host = api_host_from_env(ctx)
    wanted = [service] if service in ARR_SERVICES or service in {"bazarr", "byparr", "qbittorrent"} else None
    out: dict[str, Any] = {}

    def want(name: str) -> bool:
        return wanted is None or name in wanted or service is None

    if want("prowlarr") and (service is None or service == "prowlarr"):
        key = xml_api_key(ctx.config_root, "prowlarr")
        headers = {"X-Api-Key": key} if key else {}
        base = f"http://{host}:9696/api/v1"
        probes = {}
        for endpoint in ("health", "indexer", "indexerstatus", "indexerproxy", "applications"):
            probes[endpoint] = http_get(ctx, f"{base}/{endpoint}", headers=headers)
        status_payload = parse_json_body(probes["indexerstatus"])
        out["prowlarr"] = {
            "reachable": any(p.get("status") for p in probes.values()),
            "health": parse_json_body(probes["health"]),
            "indexer_count": len(parse_json_body(probes["indexer"]) or [])
            if isinstance(parse_json_body(probes["indexer"]), list)
            else None,
            "indexerstatus": _count_indexer_issues(status_payload),
            "indexerproxy_count": len(parse_json_body(probes["indexerproxy"]) or [])
            if isinstance(parse_json_body(probes["indexerproxy"]), list)
            else None,
            "applications_count": len(parse_json_body(probes["applications"]) or [])
            if isinstance(parse_json_body(probes["applications"]), list)
            else None,
            "http": {k: {"status": v.get("status"), "ok": v.get("ok"), "error": v.get("error")} for k, v in probes.items()},
        }

    for name, meta in (("sonarr", ARR_SERVICES["sonarr"]), ("radarr", ARR_SERVICES["radarr"]), ("lidarr", ARR_SERVICES["lidarr"])):
        if service is not None and service != name:
            continue
        key = xml_api_key(ctx.config_root, name)
        headers = {"X-Api-Key": key} if key else {}
        base = f"http://{host}:{meta['port']}/api/{meta['api']}"
        probes = {}
        for endpoint in ("health", "queue", "downloadclient", "rootfolder", "config/mediamanagement", "notification"):
            probes[endpoint] = http_get(ctx, f"{base}/{endpoint}", headers=headers)
        media_mgmt = parse_json_body(probes["config/mediamanagement"])
        out[name] = {
            "reachable": any(p.get("status") for p in probes.values()),
            "health": parse_json_body(probes["health"]),
            "queue": _queue_stats(parse_json_body(probes["queue"])),
            "downloadclient_count": len(parse_json_body(probes["downloadclient"]) or [])
            if isinstance(parse_json_body(probes["downloadclient"]), list)
            else None,
            "rootfolder_count": len(parse_json_body(probes["rootfolder"]) or [])
            if isinstance(parse_json_body(probes["rootfolder"]), list)
            else None,
            "copyUsingHardlinks": media_mgmt.get("copyUsingHardlinks") if isinstance(media_mgmt, dict) else None,
            "notification_count": len(parse_json_body(probes["notification"]) or [])
            if isinstance(parse_json_body(probes["notification"]), list)
            else None,
            "http": {k: {"status": v.get("status"), "ok": v.get("ok"), "error": v.get("error")} for k, v in probes.items()},
        }

    if service is None or service == "bazarr":
        root = http_get(ctx, f"http://{host}:6767/")
        key = bazarr_api_key(ctx.config_root)
        health = None
        if key:
            health = http_get(
                ctx,
                f"http://{host}:6767/api/system/health",
                headers={"X-API-KEY": key},
            )
        out["bazarr"] = {
            "reachable": bool(root.get("status")),
            "root_status": root.get("status"),
            "health_status": None if health is None else health.get("status"),
            "health": None if health is None else parse_json_body(health),
        }

    if service is None or service == "byparr":
        docs = http_get(ctx, f"http://{host}:8191/docs")
        out["byparr"] = {
            "reachable": bool(docs.get("status")),
            "status": docs.get("status"),
            "latency_ms": docs.get("latency_ms"),
        }
        if docs.get("status") is None:
            out["byparr"].update(_internal_container_state(ctx, "byparr", containers))

    if service is None or service == "qbittorrent":
        root = http_get(ctx, f"http://{host}:8080/")
        out["qbittorrent"] = {
            "reachable": bool(root.get("status")),
            "status": root.get("status"),
        }
    return out


def collect_media(ctx: DiagContext, service: str | None) -> dict[str, Any]:
    host = api_host_from_env(ctx)
    out: dict[str, Any] = {}
    if service is None or service == "jellyfin":
        public = http_get(ctx, f"http://{host}:8096/System/Info/Public")
        payload = parse_json_body(public)
        dri_exists = ctx.dri_path.exists()
        dri_mode = None
        if dri_exists:
            try:
                dri_mode = oct(stat.S_IMODE(ctx.dri_path.stat().st_mode))
            except OSError:
                dri_mode = None
        out["jellyfin"] = {
            "reachable": bool(public.get("status")),
            "status": public.get("status"),
            "startup_wizard_completed": payload.get("StartupWizardCompleted") if isinstance(payload, dict) else None,
            "version": payload.get("Version") if isinstance(payload, dict) else None,
            "dri_render": {"path": str(ctx.dri_path), "exists": dri_exists, "mode": dri_mode},
        }
    if service is None or service == "samba":
        inspect = run_cmd(ctx, ["docker", "inspect", "samba"], redact=False)
        parsed = parse_inspect_stdout(str(inspect.get("stdout") or "")) if inspect.get("ok") else None
        if parsed is not None:
            parsed = redact_obj(parsed, ctx.secrets)
        sockets = run_cmd(ctx, ["ss", "-tln"])
        stdout = sockets.get("stdout") or ""
        out["samba"] = {
            "container": parsed or {"name": "samba", "status": "missing"},
            "port_445": ":445" in stdout,
        }
    if service is None or service == "portainer":
        probe = http_get(
            ctx,
            f"https://{host}:9443/api/users/admin/check",
            insecure_tls=True,
        )
        out["portainer"] = {
            "reachable": probe.get("status") is not None,
            "status": probe.get("status"),
            "admin_initialized": probe.get("status") == 204,
        }
    return out


def collect_portal(ctx: DiagContext) -> dict[str, Any]:
    inspect = run_cmd(ctx, ["docker", "inspect", "scumm-portal"], redact=False)
    parsed = parse_inspect_stdout(str(inspect.get("stdout") or "")) if inspect.get("ok") else None
    sources = mount_sources(parsed or {})
    forbidden = [
        item
        for item in sources
        if "docker.sock" in item or item.rstrip("/").endswith("/run/murray-llm/wake") or item.rstrip("/") == "/run/murray-llm"
    ]
    ports = (parsed or {}).get("ports") or {}
    port_keys = " ".join(str(k) for k in ports)
    llm = run_cmd(ctx, ["docker", "inspect", "murray-llm"], redact=False)
    llm_parsed = parse_inspect_stdout(str(llm.get("stdout") or "")) if llm.get("ok") else None
    units = {}
    for unit in (
        "murray-ask-api.socket",
        "murray-ask-api.service",
        "murray-llm-wake.socket",
    ):
        shown = run_cmd(ctx, ["systemctl", "show", "-p", "LoadState,ActiveState,SubState", "--", unit])
        parsed_unit: dict[str, str] = {}
        for line in (shown.get("stdout") or "").splitlines():
            if "=" in line:
                key, value = line.split("=", 1)
                parsed_unit[key] = value
        units[unit] = parsed_unit or {"error": shown.get("error")}
    latest = ctx.ai_root / "status" / "latest.md"
    latest_info: dict[str, Any] = {"exists": latest.exists() or latest.is_symlink()}
    try:
        st = latest.stat()
        latest_info["mtime_utc"] = datetime.fromtimestamp(st.st_mtime, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        latest_info["age_sec"] = max(0, int(time.time() - st.st_mtime))
    except OSError:
        latest_info["mtime_utc"] = None
        latest_info["age_sec"] = None
    sqlite_files = []
    db_dir = ctx.ai_root / "db"
    try:
        sqlite_files = sorted(p.name for p in db_dir.glob("*.sqlite")) if db_dir.is_dir() else []
    except OSError:
        sqlite_files = []
    return {
        "scumm_portal": redact_obj(parsed, ctx.secrets) if parsed else {"name": "scumm-portal", "status": "missing"},
        "ports_80_443": {"80": "80/tcp" in port_keys or ":80" in json.dumps(ports), "443": "443/tcp" in port_keys or ":443" in json.dumps(ports)},
        "forbidden_mounts": forbidden,
        "murray_llm": redact_obj(llm_parsed, ctx.secrets) if llm_parsed else {"name": "murray-llm", "status": "missing"},
        "units": units,
        "status_latest": latest_info,
        "sqlite_bundles": sqlite_files,
        "zero_wake": True,
    }


def _issue(severity: str, code: str, detail: str) -> dict[str, str]:
    return {"severity": severity, "code": code, "detail": detail}


def derive_issues(domains: dict[str, Any]) -> list[dict[str, str]]:
    issues: list[dict[str, str]] = []
    os_data = domains.get("os") or {}
    failed = str(os_data.get("failed_units") or "").strip()
    if failed:
        issues.append(_issue("high", "systemd_failed", failed.splitlines()[0][:200]))
    docker = domains.get("docker") or {}
    for name, info in (docker.get("containers") or {}).items():
        if name == "murray-llm":
            continue
        status = info.get("status")
        if status not in {"running", None} and status != "missing":
            issues.append(_issue("high", "container_not_running", f"{name} status={status}"))
        if status == "missing" and name in EXPECTED_CONTAINERS and name != "murray-llm":
            issues.append(_issue("medium", "container_missing", name))
        if info.get("oom_killed") is True:
            issues.append(_issue("high", "container_oom", name))
        if info.get("health") == "unhealthy":
            issues.append(_issue("high", "container_unhealthy", name))
    arr = domains.get("arr") or {}
    prowlarr = arr.get("prowlarr") or {}
    idx = prowlarr.get("indexerstatus") or {}
    if int(idx.get("http_429") or 0) > 0:
        issues.append(_issue("medium", "prowlarr_429", f"indexerstatus 429 count={idx.get('http_429')}"))
    if int(idx.get("disabled") or 0) > 0:
        issues.append(_issue("medium", "prowlarr_disabled", f"disabled indexers={idx.get('disabled')}"))
    for name in ("sonarr", "radarr", "lidarr"):
        queue = (arr.get(name) or {}).get("queue") or {}
        if int(queue.get("stuck") or 0) > 0:
            issues.append(_issue("medium", f"{name}_queue_stuck", f"stuck={queue.get('stuck')} total={queue.get('total')}"))
    media = domains.get("media") or {}
    jelly = media.get("jellyfin") or {}
    dri = jelly.get("dri_render") or {}
    if dri and dri.get("exists") is False and Path("/dev/dri").exists():
        issues.append(_issue("medium", "dri_missing", str(dri.get("path"))))
    portal = domains.get("portal") or {}
    portal_status = (portal.get("scumm_portal") or {}).get("status")
    if portal_status not in {"running", None} and portal_status != "missing":
        issues.append(_issue("high", "portal_down", f"scumm-portal status={portal_status}"))
    if portal.get("forbidden_mounts"):
        issues.append(_issue("high", "portal_forbidden_mount", ",".join(portal.get("forbidden_mounts") or [])))
    storage = domains.get("storage") or {}
    hardlinks = storage.get("hardlinks") or {}
    if hardlinks.get("same_device") is False:
        issues.append(_issue("medium", "hardlink_device_mismatch", "torrents vs library st_dev differ"))
    severity_rank = {"high": 0, "medium": 1, "low": 2}
    issues.sort(key=lambda item: (severity_rank.get(item["severity"], 9), item["code"]))
    return issues


def collect_summary(ctx: DiagContext, service: str | None, tail: int, include_stats: bool) -> dict[str, Any]:
    os_data = collect_os(ctx, service, tail)
    storage = collect_storage(ctx)
    docker = collect_docker(ctx, service, tail, include_stats=include_stats, logs_for_unhealthy=False)
    arr = collect_arr(ctx, service, docker["containers"])
    media = collect_media(ctx, service)
    portal = collect_portal(ctx)
    domains = {
        "os": os_data,
        "storage": storage,
        "docker": docker,
        "arr": arr,
        "media": media,
        "portal": portal,
    }
    issues = derive_issues(domains)
    warnings: list[str] = []
    for block in (os_data, storage, docker):
        warnings.extend(block.get("warnings") or [])
    container_states = {
        name: {"status": info.get("status"), "health": info.get("health"), "oom_killed": info.get("oom_killed")}
        for name, info in (docker.get("containers") or {}).items()
    }
    return {
        "warnings": sorted(set(warnings)),
        "os": {
            "pretty_name": (os_data.get("os_release") or {}).get("pretty_name"),
            "kernel": os_data.get("kernel"),
            "loadavg": os_data.get("loadavg"),
            "memory": os_data.get("memory"),
            "cpu_temp_c": (os_data.get("thermals") or {}).get("cpu_temp_c"),
            "failed_units": os_data.get("failed_units"),
        },
        "storage": {
            "df": storage.get("df"),
            "hardlinks": storage.get("hardlinks"),
        },
        "docker": container_states,
        "arr": {
            name: {
                "reachable": (arr.get(name) or {}).get("reachable"),
                "queue": (arr.get(name) or {}).get("queue"),
                "indexerstatus": (arr.get(name) or {}).get("indexerstatus"),
                **{k: arr[name][k] for k in ("internal_only", "docker_status", "docker_health") if k in arr[name]},
            }
            for name in ("prowlarr", "sonarr", "radarr", "lidarr", "bazarr", "byparr", "qbittorrent")
            if name in arr
        },
        "media": {
            "jellyfin": {
                "reachable": (media.get("jellyfin") or {}).get("reachable"),
                "version": (media.get("jellyfin") or {}).get("version"),
                "dri_exists": ((media.get("jellyfin") or {}).get("dri_render") or {}).get("exists"),
            },
            "samba": {
                "status": ((media.get("samba") or {}).get("container") or {}).get("status"),
                "port_445": (media.get("samba") or {}).get("port_445"),
            },
            "portainer": media.get("portainer"),
        },
        "portal": {
            "status": (portal.get("scumm_portal") or {}).get("status"),
            "murray_llm": (portal.get("murray_llm") or {}).get("status"),
            "sqlite_bundles": portal.get("sqlite_bundles"),
            "zero_wake": True,
        },
        "issues": issues,
        "include_stats": bool(include_stats),
    }


def collect_diagnostics(
    domain: str = "summary",
    service: str | None = None,
    tail: int = TAIL_DEFAULT,
    include_stats: bool = False,
    ctx: DiagContext | None = None,
) -> dict[str, Any]:
    if domain not in DOMAINS:
        raise DiagError(f"invalid domain {domain!r}")
    service = validate_service(service)
    tail = clamp_tail(tail)
    ctx = ctx or default_context()
    if not ctx.secrets:
        ctx.refresh_secrets()

    payload: dict[str, Any] = {
        "ok": True,
        "schema_version": SCHEMA_VERSION,
        "generated_at_utc": utc_now(),
        "domain": domain,
        "service": service,
        "tail": tail,
        "include_stats": bool(include_stats),
        "issues": [],
        "warnings": [],
    }

    collected: dict[str, Any] = {}
    if domain in {"os", "all"}:
        collected["os"] = collect_os(ctx, service, tail)
    if domain in {"net", "all"}:
        collected["net"] = collect_net(ctx)
    if domain in {"storage", "all"}:
        collected["storage"] = collect_storage(ctx)
    if domain in {"docker", "all"}:
        collected["docker"] = collect_docker(ctx, service, tail, include_stats, logs_for_unhealthy=True)
    if domain in {"arr", "all"}:
        collected["arr"] = collect_arr(ctx, service, (collected.get("docker") or {}).get("containers"))
    if domain in {"media", "all"}:
        collected["media"] = collect_media(ctx, service)
    if domain in {"portal", "all"}:
        collected["portal"] = collect_portal(ctx)
    if domain == "summary":
        summary = collect_summary(ctx, service, tail, include_stats)
        payload["summary"] = {k: v for k, v in summary.items() if k not in {"issues", "warnings"}}
        payload["issues"] = summary["issues"]
        collected = {
            "os": {
                "failed_units": summary["os"].get("failed_units"),
                "warnings": summary.get("warnings") or [],
            },
            "storage": summary["storage"],
            "docker": {"containers": {n: v for n, v in summary["docker"].items()}},
            "arr": summary["arr"],
            "media": summary["media"],
            "portal": summary["portal"],
        }
    elif domain == "all":
        payload.update(collected)
        payload["issues"] = derive_issues(collected)
    else:
        payload[domain] = collected[domain]
        payload["issues"] = derive_issues(collected)

    warnings: list[str] = []
    for block in collected.values():
        if isinstance(block, dict):
            warnings.extend(block.get("warnings") or [])
    payload["warnings"] = sorted(set(warnings))
    redacted = redact_obj(payload, ctx.secrets)
    serialized = json.dumps(redacted, ensure_ascii=True, sort_keys=True)
    assert_no_secret_leaks(serialized, ctx.secrets)
    return redacted


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Read-only deterministic diagnostics for fandango3")
    parser.add_argument("--domain", choices=DOMAINS, default="summary")
    parser.add_argument("--service", default=None)
    parser.add_argument("--tail", type=int, default=TAIL_DEFAULT)
    parser.add_argument("--include-stats", action="store_true")
    parser.add_argument("--json", action="store_true", default=True)
    parser.add_argument("--pretty", action="store_true")
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    try:
        service = validate_service(args.service)
        payload = collect_diagnostics(
            domain=args.domain,
            service=service,
            tail=args.tail,
            include_stats=bool(args.include_stats),
        )
    except DiagError as exc:
        err = {"ok": False, "error": str(exc)}
        sys.stdout.write(json.dumps(err, ensure_ascii=True) + "\n")
        return 2
    indent = 2 if args.pretty else None
    sys.stdout.write(json.dumps(payload, ensure_ascii=True, indent=indent, sort_keys=True) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
