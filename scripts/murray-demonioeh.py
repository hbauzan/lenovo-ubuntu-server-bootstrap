#!/usr/bin/env python3
"""Opt-in Murray Super Demonioeh: validate, execute, audit, and rollback Python scripts."""
from __future__ import annotations

import argparse
import ast
import fcntl
import hashlib
import importlib.util
import json
import os
import py_compile
import re
import shutil
import signal
import stat
import subprocess
import sys
import threading
import time
import uuid
from dataclasses import dataclass
from datetime import datetime, timezone
from importlib.machinery import SourceFileLoader
from pathlib import Path
from typing import Any, Callable

MAX_SCRIPT_BYTES = 32 * 1024
MAX_BACKUP_FILES = 10
MAX_BACKUP_BYTES = 2 * 1024 * 1024
CAPTURE_BYTES = 64 * 1024
TIMEOUT_DEFAULT = 60
TIMEOUT_MIN = 1
TIMEOUT_MAX = 300
TTL_DEFAULT = 1800
TTL_MIN = 60
TTL_MAX = 7200
SLUG_RE = re.compile(r"^[a-z0-9-]{1,48}$")
RUN_ID_RE = re.compile(r"^[a-z0-9-]{6,40}$")
PROPOSAL_ID_RE = re.compile(r"^p-[a-z0-9-]{4,38}$")
ARM_MODES = {"supervised", "unchained"}

BREAKER_PATTERNS: tuple[tuple[str, re.Pattern[str]], ...] = (
    (
        "ssh_lockout",
        re.compile(
            r"(?i)(/etc/ssh/sshd_config|authorized_keys|"
            r"systemctl\s+(disable|stop|mask)\s+ssh(d)?(\.service)?|"
            r"ufw\s+(delete|deny).*\b22\b)"
        ),
    ),
    (
        "network_lockout",
        re.compile(
            r"(?i)(/etc/netplan/|ip\s+link\s+set\s+\S+\s+down|ufw\s+(disable|reset))"
        ),
    ),
    (
        "disk_format",
        re.compile(
            r"(?i)(\bmkfs(\.\w+)?\b|\bfdisk\b|\bparted\b|\bwipefs\b|\bgdisk\b|\bsgdisk\b|"
            r"\bdd\b[^\n]*\bof=/dev/)"
        ),
    ),
    (
        "destructive_delete",
        re.compile(
            r"(?i)(rm\s+-rf\s+/(?:\s|$|\*)|rm\s+-rf\s+/\*|shutil\.rmtree\(\s*['\"]/['\"]|"
            r"rm\s+-rf\s+/srv/media\b|rmtree\(\s*['\"]/srv/media)"
        ),
    ),
)

HIGH_RISK_RE = re.compile(
    r"(?i)(\bsubprocess\b|\bos\.system\b|\bos\.popen\b|\bpty\b|\bsocket\b|"
    r"\bctypes\b|\bmultiprocessing\b)"
)
MEDIUM_RISK_RE = re.compile(
    r"(?i)(\bopen\s*\(|\bPath\([^)]*\)\.write|\bos\.remove\b|\bos\.unlink\b|"
    r"\bshutil\.(copy|move|rmtree)\b|\bos\.chmod\b)"
)


def diag_module_candidates() -> list[Path]:
    here = Path(__file__).resolve().parent
    candidates: list[Path] = []
    env_bin = os.environ.get("MURRAY_DIAG_BIN")
    if env_bin:
        candidates.append(Path(env_bin))
    candidates.extend(
        [
            here / "murray-diag.py",
            here / "murray-diag",
            Path("/usr/local/bin/murray-diag"),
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


def load_diag_module():
    last_error: Exception | None = None
    for path in diag_module_candidates():
        if not path.is_file():
            continue
        try:
            loader = SourceFileLoader("murray_diag", str(path))
            spec = importlib.util.spec_from_loader("murray_diag", loader)
            if spec is None or spec.loader is None:
                continue
            mod = importlib.util.module_from_spec(spec)
            sys.modules["murray_diag"] = mod
            spec.loader.exec_module(mod)
            return mod
        except Exception as exc:  # noqa: BLE001
            last_error = exc
            sys.modules.pop("murray_diag", None)
    raise RuntimeError(f"cannot load murray-diag ({last_error})")


DIAG = load_diag_module()


def utc_now() -> datetime:
    return datetime.now(timezone.utc)


def utc_stamp(moment: datetime | None = None) -> str:
    return (moment or utc_now()).strftime("%Y-%m-%dT%H:%M:%SZ")


def parse_utc(value: str) -> datetime:
    return datetime.strptime(value, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def sha256_text(text: str) -> str:
    return hashlib.sha256(text.encode("utf-8")).hexdigest()


def atomic_write(path: Path, data: str | bytes, mode: int = 0o640) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(path.name + ".tmp")
    raw = data.encode("utf-8") if isinstance(data, str) else data
    with tmp.open("wb") as fh:
        fh.write(raw)
        fh.flush()
        os.fsync(fh.fileno())
    os.chmod(tmp, mode)
    os.replace(tmp, path)
    os.chmod(path, mode)


def read_json(path: Path) -> dict[str, Any] | None:
    try:
        payload = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return None
    return payload if isinstance(payload, dict) else None


def parse_env_flag(env_file: Path, key: str, default: str = "0") -> str:
    env_val = os.environ.get(key)
    if env_val is not None and env_val != "":
        return env_val
    try:
        raw = env_file.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return default
    found = default
    for line in raw.splitlines():
        stripped = line.strip()
        if not stripped or stripped.startswith("#") or "=" not in stripped:
            continue
        lhs, rhs = stripped.split("=", 1)
        if lhs.strip() == key:
            found = rhs.strip().strip("'").strip('"') or default
    return found


def sanitize_slug(raw: str) -> str:
    value = re.sub(r"[^a-z0-9-]+", "-", (raw or "").strip().lower())
    value = re.sub(r"-{2,}", "-", value).strip("-")
    if not value:
        return "script"
    return value[:48]


def clamp_ttl(ttl_sec: int) -> int:
    return max(TTL_MIN, min(TTL_MAX, int(ttl_sec)))


def clamp_timeout(timeout_sec: int) -> int:
    return max(TIMEOUT_MIN, min(TIMEOUT_MAX, int(timeout_sec)))


def new_id(prefix: str = "") -> str:
    token = uuid.uuid4().hex[:12]
    value = f"{prefix}{token}" if prefix else token
    return value[:40]


@dataclass
class DemonioehConfig:
    run_dir: Path
    state_dir: Path
    env_file: Path
    backup_env: Path
    config_root: Path
    python_bin: str
    enabled_override: bool | None = None
    now_fn: Callable[[], datetime] = utc_now

    @classmethod
    def from_env(cls) -> "DemonioehConfig":
        stack = Path(os.environ.get("STACK_DIR", "/opt/stacks/media"))
        return cls(
            run_dir=Path(os.environ.get("MURRAY_DEMONIOEH_RUN_DIR", "/run/murray-llm/demonioeh")),
            state_dir=Path(os.environ.get("MURRAY_DEMONIOEH_STATE_DIR", "/var/lib/murray-ai/demonioeh")),
            env_file=Path(os.environ.get("ENV_FILE", str(stack / ".env"))),
            backup_env=Path(os.environ.get("BACKUP_ENV", "/etc/media-backup.env")),
            config_root=Path(os.environ.get("CONFIG_ROOT", str(stack / "config"))),
            python_bin=os.environ.get("MURRAY_DEMONIOEH_PYTHON", sys.executable),
        )

    @property
    def arm_path(self) -> Path:
        return self.run_dir / "arm.json"

    @property
    def scripts_dir(self) -> Path:
        return self.state_dir / "scripts"

    @property
    def pending_dir(self) -> Path:
        return self.state_dir / "pending"

    @property
    def backups_dir(self) -> Path:
        return self.state_dir / "backups"

    @property
    def audit_path(self) -> Path:
        return self.state_dir / "audit.jsonl"


class DemonioehError(RuntimeError):
    def __init__(self, code: str, detail: str = "") -> None:
        super().__init__(detail or code)
        self.code = code
        self.detail = detail or code


def classify_script_risk(code: str) -> dict[str, Any]:
    reasons: list[str] = []
    breaker_hits: list[str] = []
    for name, pattern in BREAKER_PATTERNS:
        if pattern.search(code):
            breaker_hits.append(name)
            reasons.append(f"circuit_breaker:{name}")
    try:
        tree = ast.parse(code)
    except SyntaxError as exc:
        return {
            "risk": "blocked",
            "reasons": [f"syntax_error:{exc.msg}"],
            "breaker_hits": breaker_hits,
            "compiles": False,
        }
    for node in ast.walk(tree):
        if isinstance(node, ast.Call):
            func = node.func
            name = ""
            if isinstance(func, ast.Name):
                name = func.id
            elif isinstance(func, ast.Attribute):
                name = func.attr
            if name in {"system", "popen", "rmtree"}:
                reasons.append(f"call:{name}")
            if name == "rmtree" and node.args:
                arg0 = node.args[0]
                if isinstance(arg0, ast.Constant) and str(arg0.value) in {"/", "/srv/media"}:
                    if "destructive_delete" not in breaker_hits:
                        breaker_hits.append("destructive_delete")
                        reasons.append("circuit_breaker:destructive_delete")
    if breaker_hits:
        risk = "blocked"
    elif HIGH_RISK_RE.search(code):
        risk = "high"
        reasons.append("high_risk_api")
    elif MEDIUM_RISK_RE.search(code):
        risk = "medium"
        reasons.append("filesystem_mutation")
    else:
        risk = "low"
        reasons.append("no_mutation_detected")
    return {
        "risk": risk,
        "reasons": reasons,
        "breaker_hits": breaker_hits,
        "compiles": True,
    }


def validate_backup_targets(targets: list[str] | None) -> list[Path]:
    if not targets:
        return []
    if len(targets) > MAX_BACKUP_FILES:
        raise DemonioehError("invalid_backup_targets", "too many backup_targets")
    resolved: list[Path] = []
    for raw in targets:
        path = Path(raw)
        if not path.is_absolute() or ".." in path.parts:
            raise DemonioehError("invalid_backup_targets", f"unsafe path {raw}")
        if path.is_symlink() or not path.is_file():
            raise DemonioehError("invalid_backup_targets", f"not a regular file {raw}")
        size = path.stat().st_size
        if size > MAX_BACKUP_BYTES:
            raise DemonioehError("invalid_backup_targets", f"file too large {raw}")
        resolved.append(path)
    return resolved


def check_script_safety(code: str, backup_targets: list[str] | None = None) -> dict[str, Any]:
    raw = code.encode("utf-8")
    if len(raw) > MAX_SCRIPT_BYTES:
        return {
            "ok": False,
            "risk": "blocked",
            "reasons": ["script_too_large"],
            "breaker_hits": [],
            "compiles": False,
            "error": "script_too_large",
        }
    try:
        compile(code, "<demonioeh>", "exec")
    except SyntaxError as exc:
        return {
            "ok": False,
            "risk": "blocked",
            "reasons": [f"syntax_error:{exc.msg}"],
            "breaker_hits": [],
            "compiles": False,
            "error": "py_compile_failed",
        }
    classified = classify_script_risk(code)
    try:
        validate_backup_targets(backup_targets)
        backup_ok = True
        backup_error = None
    except DemonioehError as exc:
        backup_ok = False
        backup_error = exc.detail
    return {
        "ok": classified["compiles"] and backup_ok,
        "risk": classified["risk"],
        "reasons": classified["reasons"],
        "breaker_hits": classified["breaker_hits"],
        "compiles": classified["compiles"],
        "backup_ok": backup_ok,
        "error": backup_error,
    }


class DemonioehEngine:
    def __init__(self, cfg: DemonioehConfig | None = None) -> None:
        self.cfg = cfg or DemonioehConfig.from_env()

    def enabled(self) -> bool:
        if self.cfg.enabled_override is not None:
            return bool(self.cfg.enabled_override)
        flag = parse_env_flag(self.cfg.env_file, "LLM_DEMONIOEH_ENABLED", "0")
        return flag == "1"

    def secrets(self) -> list[str]:
        return DIAG.collect_live_secrets(self.cfg.env_file, self.cfg.backup_env, self.cfg.config_root)

    def _ensure_state_dirs(self) -> None:
        for path in (
            self.cfg.state_dir,
            self.cfg.scripts_dir,
            self.cfg.pending_dir,
            self.cfg.backups_dir,
        ):
            path.mkdir(parents=True, exist_ok=True)

    def _append_audit(self, record: dict[str, Any]) -> None:
        self._ensure_state_dirs()
        payload = dict(record)
        payload.setdefault("ts_utc", utc_stamp(self.cfg.now_fn()))
        redacted = DIAG.redact_obj(payload, self.secrets())
        line = json.dumps(redacted, ensure_ascii=True, sort_keys=True) + "\n"
        DIAG.assert_no_secret_leaks(line, self.secrets())
        with self.cfg.audit_path.open("a", encoding="utf-8") as fh:
            fcntl.flock(fh.fileno(), fcntl.LOCK_EX)
            try:
                fh.write(line)
                fh.flush()
                os.fsync(fh.fileno())
            finally:
                fcntl.flock(fh.fileno(), fcntl.LOCK_UN)

    def _read_arm(self) -> dict[str, Any] | None:
        if not self.cfg.arm_path.is_file():
            return None
        return read_json(self.cfg.arm_path)

    def _write_arm(self, payload: dict[str, Any]) -> None:
        self.cfg.run_dir.mkdir(parents=True, exist_ok=True)
        atomic_write(self.cfg.arm_path, json.dumps(payload, indent=2, sort_keys=True) + "\n", 0o640)

    def _clear_arm(self) -> None:
        try:
            self.cfg.arm_path.unlink()
        except OSError:
            pass

    def _armed_state(self) -> dict[str, Any]:
        arm = self._read_arm()
        now = self.cfg.now_fn()
        if not arm or arm.get("mode") not in ARM_MODES:
            return {"armed": False, "mode": "off", "arm": None, "ttl_remaining_sec": 0}
        expires_raw = str(arm.get("expires_at_utc") or "")
        try:
            expires = parse_utc(expires_raw)
        except ValueError:
            self._clear_arm()
            return {"armed": False, "mode": "off", "arm": None, "ttl_remaining_sec": 0}
        remaining = int((expires - now).total_seconds())
        if remaining <= 0:
            self._clear_arm()
            self._append_audit({"event": "auto_disarm", "reason": "ttl_expired", "arm_id": arm.get("arm_id")})
            return {"armed": False, "mode": "off", "arm": None, "ttl_remaining_sec": 0}
        return {
            "armed": True,
            "mode": str(arm.get("mode")),
            "arm": arm,
            "ttl_remaining_sec": remaining,
        }

    def _pending_count(self) -> int:
        if not self.cfg.pending_dir.is_dir():
            return 0
        count = 0
        for path in self.cfg.pending_dir.glob("*.json"):
            payload = read_json(path)
            if payload and payload.get("status") == "pending":
                count += 1
        return count

    def _recent_runs(self, limit: int = 20) -> list[dict[str, Any]]:
        if not self.cfg.audit_path.is_file():
            return []
        rows: list[dict[str, Any]] = []
        try:
            lines = self.cfg.audit_path.read_text(encoding="utf-8").splitlines()
        except OSError:
            return []
        for line in lines[-max(1, limit) :]:
            try:
                payload = json.loads(line)
            except json.JSONDecodeError:
                continue
            if isinstance(payload, dict):
                rows.append(payload)
        return rows

    def status(self) -> dict[str, Any]:
        state = self._armed_state()
        arm = state.get("arm") or {}
        return {
            "ok": True,
            "enabled": self.enabled(),
            "armed": bool(state["armed"]),
            "mode": state["mode"],
            "arm_id": arm.get("arm_id"),
            "armed_by": arm.get("armed_by"),
            "armed_at_utc": arm.get("armed_at_utc"),
            "expires_at_utc": arm.get("expires_at_utc"),
            "ttl_remaining_sec": state["ttl_remaining_sec"],
            "pending_count": self._pending_count(),
            "recent_runs": self._recent_runs(5),
        }

    def _require_enabled(self) -> None:
        if not self.enabled():
            raise DemonioehError("demonioeh_disabled")

    def _require_armed(self) -> dict[str, Any]:
        self._require_enabled()
        state = self._armed_state()
        if not state["armed"]:
            raise DemonioehError("demonioeh_disarmed")
        return state

    def arm(self, mode: str, ttl_sec: int = TTL_DEFAULT, armed_by: str = "operator") -> dict[str, Any]:
        self._require_enabled()
        if mode not in ARM_MODES:
            raise DemonioehError("invalid_mode", mode)
        ttl = clamp_ttl(ttl_sec)
        now = self.cfg.now_fn()
        expires = datetime.fromtimestamp(now.timestamp() + ttl, timezone.utc)
        payload = {
            "mode": mode,
            "arm_id": new_id("arm-"),
            "armed_by": armed_by or "operator",
            "armed_at_utc": utc_stamp(now),
            "expires_at_utc": utc_stamp(expires),
            "ttl_sec": ttl,
        }
        self._write_arm(payload)
        self._append_audit({"event": "arm", **payload})
        return {"ok": True, **payload, "armed": True, "enabled": True}

    def disarm(self, reason: str = "operator") -> dict[str, Any]:
        arm = self._read_arm() or {}
        self._clear_arm()
        self._append_audit({"event": "disarm", "reason": reason, "arm_id": arm.get("arm_id")})
        return {"ok": True, "armed": False, "mode": "off", "reason": reason}

    def _save_script(self, slug: str, code: str, run_id: str) -> tuple[Path, str]:
        self._ensure_state_dirs()
        stamp = self.cfg.now_fn().strftime("%Y%m%d-%H%M%S")
        path = self.cfg.scripts_dir / f"{stamp}-{run_id}-{slug}.py"
        atomic_write(path, code if code.endswith("\n") else code + "\n", 0o640)
        try:
            py_compile.compile(str(path), doraise=True)
        except py_compile.PyCompileError as exc:
            raise DemonioehError("py_compile_failed", str(exc)) from exc
        return path, sha256_file(path)

    def _guard_script(
        self,
        code: str,
        backup_targets: list[str] | None,
        override_circuit_breaker: bool,
    ) -> dict[str, Any]:
        safety = check_script_safety(code, backup_targets)
        if not safety.get("compiles"):
            raise DemonioehError(str(safety.get("error") or "py_compile_failed"), ",".join(safety.get("reasons") or []))
        if safety.get("error") and not safety.get("backup_ok", True):
            raise DemonioehError("invalid_backup_targets", str(safety.get("error")))
        if safety.get("breaker_hits") and not override_circuit_breaker:
            raise DemonioehError("blocked_by_circuit_breaker", ",".join(safety["breaker_hits"]))
        return safety

    def propose(
        self,
        slug: str,
        code: str,
        summary: str = "",
        backup_targets: list[str] | None = None,
        timeout_sec: int = TIMEOUT_DEFAULT,
        override_circuit_breaker: bool = False,
    ) -> dict[str, Any]:
        state = self._require_armed()
        slug = sanitize_slug(slug)
        try:
            safety = self._guard_script(code, backup_targets, override_circuit_breaker)
        except DemonioehError as exc:
            self._append_audit(
                {
                    "event": "blocked",
                    "action": "propose",
                    "error": exc.code,
                    "detail": exc.detail,
                    "slug": slug,
                }
            )
            raise
        run_id = new_id()
        script_path, digest = self._save_script(slug, code, run_id)
        proposal_id = new_id("p-")
        proposal = {
            "proposal_id": proposal_id,
            "status": "pending",
            "mode": state["mode"],
            "slug": slug,
            "summary": summary,
            "script_path": str(script_path),
            "sha256": digest,
            "risk": safety["risk"],
            "reasons": safety["reasons"],
            "breaker_hits": safety["breaker_hits"],
            "backup_targets": backup_targets or [],
            "timeout_sec": clamp_timeout(timeout_sec),
            "override_circuit_breaker": bool(override_circuit_breaker),
            "run_id": run_id,
            "created_at_utc": utc_stamp(self.cfg.now_fn()),
        }
        if state["mode"] == "supervised":
            atomic_write(
                self.cfg.pending_dir / f"{proposal_id}.json",
                json.dumps(proposal, indent=2, sort_keys=True) + "\n",
                0o640,
            )
            self._append_audit({"event": "propose", **proposal})
            return {**proposal, "ok": True, "status": "pending_approval"}
        result = self._execute_saved(proposal)
        return result

    def _load_proposal(self, proposal_id: str) -> tuple[Path, dict[str, Any]]:
        if not PROPOSAL_ID_RE.fullmatch(proposal_id):
            raise DemonioehError("invalid_proposal_id")
        pending_root = self.cfg.pending_dir.resolve()
        path = (self.cfg.pending_dir / f"{proposal_id}.json").resolve()
        if path.parent != pending_root:
            raise DemonioehError("invalid_proposal_id")
        payload = read_json(path)
        if payload is None:
            raise DemonioehError("proposal_not_found")
        return path, payload

    def approve(
        self,
        proposal_id: str,
        approved_by: str = "operator",
        override_circuit_breaker: bool = False,
    ) -> dict[str, Any]:
        self._require_armed()
        path, proposal = self._load_proposal(proposal_id)
        if proposal.get("status") != "pending":
            raise DemonioehError("proposal_not_pending")
        script_path = Path(str(proposal.get("script_path") or ""))
        if not script_path.is_file():
            raise DemonioehError("script_missing")
        current = sha256_file(script_path)
        if current != proposal.get("sha256"):
            self._append_audit(
                {
                    "event": "toctou_reject",
                    "proposal_id": proposal_id,
                    "expected": proposal.get("sha256"),
                    "actual": current,
                }
            )
            raise DemonioehError("script_tampered")
        code = script_path.read_text(encoding="utf-8")
        override = bool(override_circuit_breaker or proposal.get("override_circuit_breaker"))
        self._guard_script(code, list(proposal.get("backup_targets") or []), override)
        proposal["approved_by"] = approved_by
        result = self._execute_saved(proposal)
        proposal["status"] = "executed"
        proposal["executed_at_utc"] = utc_stamp(self.cfg.now_fn())
        atomic_write(path, json.dumps(proposal, indent=2, sort_keys=True) + "\n", 0o640)
        return result

    def reject(self, proposal_id: str, rejected_by: str = "operator", reason: str = "") -> dict[str, Any]:
        path, proposal = self._load_proposal(proposal_id)
        if proposal.get("status") != "pending":
            raise DemonioehError("proposal_not_pending")
        proposal["status"] = "rejected"
        proposal["rejected_by"] = rejected_by
        proposal["reject_reason"] = reason
        proposal["rejected_at_utc"] = utc_stamp(self.cfg.now_fn())
        atomic_write(path, json.dumps(proposal, indent=2, sort_keys=True) + "\n", 0o640)
        self._append_audit({"event": "reject", **proposal})
        return {"ok": True, "status": "rejected", "proposal_id": proposal_id}

    def run(
        self,
        slug: str,
        code: str,
        summary: str = "",
        backup_targets: list[str] | None = None,
        timeout_sec: int = TIMEOUT_DEFAULT,
        override_circuit_breaker: bool = False,
    ) -> dict[str, Any]:
        state = self._require_armed()
        if state["mode"] != "unchained":
            raise DemonioehError("requires_approval_use_propose")
        return self.propose(
            slug,
            code,
            summary=summary,
            backup_targets=backup_targets,
            timeout_sec=timeout_sec,
            override_circuit_breaker=override_circuit_breaker,
        )

    def _backup_targets(self, run_id: str, targets: list[str]) -> Path | None:
        paths = validate_backup_targets(targets)
        if not paths:
            return None
        dest_dir = self.cfg.backups_dir / run_id
        dest_dir.mkdir(parents=True, exist_ok=True)
        manifest = []
        for idx, path in enumerate(paths):
            backup_name = f"{idx:02d}-{path.name}"
            backup_path = dest_dir / backup_name
            shutil.copy2(path, backup_path)
            st = path.stat()
            manifest.append(
                {
                    "original": str(path),
                    "backup": backup_name,
                    "mode": stat.S_IMODE(st.st_mode),
                    "sha256": sha256_file(path),
                }
            )
        atomic_write(dest_dir / "manifest.json", json.dumps(manifest, indent=2, sort_keys=True) + "\n", 0o640)
        return dest_dir

    def _execute_saved(self, proposal: dict[str, Any]) -> dict[str, Any]:
        run_id = str(proposal.get("run_id") or new_id())
        script_path = Path(str(proposal["script_path"]))
        timeout_sec = clamp_timeout(int(proposal.get("timeout_sec") or TIMEOUT_DEFAULT))
        self._backup_targets(run_id, list(proposal.get("backup_targets") or []))
        timed_out = False
        try:
            proc = subprocess.Popen(
                [self.cfg.python_bin, "-B", str(script_path)],
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                shell=False,
                start_new_session=True,
            )
        except OSError as exc:
            raise DemonioehError("exec_failed", str(exc)) from exc
        captured: dict[str, bytes] = {"stdout": b"", "stderr": b""}

        def _drain(pipe: Any, key: str) -> None:
            kept = bytearray()
            try:
                while True:
                    chunk = pipe.read(65536)
                    if not chunk:
                        break
                    if len(kept) < CAPTURE_BYTES:
                        kept.extend(chunk[: CAPTURE_BYTES - len(kept)])
            except OSError:
                pass
            captured[key] = bytes(kept)

        readers = [
            threading.Thread(target=_drain, args=(proc.stdout, "stdout"), daemon=True),
            threading.Thread(target=_drain, args=(proc.stderr, "stderr"), daemon=True),
        ]
        for reader in readers:
            reader.start()
        try:
            proc.wait(timeout=timeout_sec)
            exit_code = int(proc.returncode)
        except subprocess.TimeoutExpired:
            timed_out = True
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except OSError:
                proc.kill()
            proc.wait()
            exit_code = -9
        for reader in readers:
            reader.join(timeout=2)
        stdout = captured["stdout"].decode("utf-8", errors="replace")
        stderr = captured["stderr"].decode("utf-8", errors="replace")
        secrets = self.secrets()
        stdout = DIAG.redact_text(stdout, secrets)
        stderr = DIAG.redact_text(stderr, secrets)
        DIAG.assert_no_secret_leaks(stdout, secrets)
        DIAG.assert_no_secret_leaks(stderr, secrets)
        result = {
            "ok": (not timed_out) and exit_code == 0,
            "status": "executed",
            "run_id": run_id,
            "proposal_id": proposal.get("proposal_id"),
            "script_path": str(script_path),
            "sha256": proposal.get("sha256"),
            "exit_code": exit_code,
            "timed_out": timed_out,
            "stdout": stdout,
            "stderr": stderr,
            "risk": proposal.get("risk"),
        }
        self._append_audit({"event": "execute", **result})
        return result

    def rollback(self, run_id: str) -> dict[str, Any]:
        if run_id.startswith("-") or not RUN_ID_RE.fullmatch(run_id):
            raise DemonioehError("invalid_run_id")
        manifest_path = self.cfg.backups_dir / run_id / "manifest.json"
        if not manifest_path.is_file():
            raise DemonioehError("backup_not_found")
        try:
            manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        except json.JSONDecodeError as exc:
            raise DemonioehError("backup_manifest_invalid") from exc
        restored = []
        for item in manifest:
            original = Path(str(item["original"]))
            backup = self.cfg.backups_dir / run_id / str(item["backup"])
            if not backup.is_file():
                raise DemonioehError("backup_file_missing", str(backup))
            data = backup.read_bytes()
            atomic_write(original, data, int(item.get("mode") or 0o640))
            restored.append(str(original))
        result = {"ok": True, "run_id": run_id, "restored": restored}
        self._append_audit({"event": "rollback", **result})
        return result

    def runs(self, limit: int = 20) -> dict[str, Any]:
        pending = []
        if self.cfg.pending_dir.is_dir():
            for path in sorted(self.cfg.pending_dir.glob("*.json")):
                payload = read_json(path)
                if payload and payload.get("status") == "pending":
                    pending.append(payload)
        return {
            "ok": True,
            "runs": self._recent_runs(limit),
            "pending": pending,
        }


def emit(payload: dict[str, Any], json_mode: bool) -> None:
    if json_mode:
        sys.stdout.write(json.dumps(payload, ensure_ascii=True, sort_keys=True) + "\n")
    else:
        sys.stdout.write(json.dumps(payload, ensure_ascii=True, indent=2, sort_keys=True) + "\n")


def read_code(path: str) -> str:
    if path == "-":
        return sys.stdin.read()
    return Path(path).read_text(encoding="utf-8")


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog="murray-demonioeh")
    parser.add_argument("--json", action="store_true")
    sub = parser.add_subparsers(dest="cmd", required=True)
    status = sub.add_parser("status")
    status.add_argument("--json", action="store_true", default=argparse.SUPPRESS)
    arm = sub.add_parser("arm")
    arm.add_argument("--mode", required=True, choices=sorted(ARM_MODES))
    arm.add_argument("--ttl", type=int, default=TTL_DEFAULT)
    arm.add_argument("--armed-by", default="operator")
    disarm = sub.add_parser("disarm")
    disarm.add_argument("--reason", default="operator")
    propose = sub.add_parser("propose")
    propose.add_argument("--slug", required=True)
    propose.add_argument("--code-file", required=True)
    propose.add_argument("--summary", default="")
    propose.add_argument("--backup-target", action="append", default=[])
    propose.add_argument("--timeout", type=int, default=TIMEOUT_DEFAULT)
    propose.add_argument("--override-circuit-breaker", action="store_true")
    approve = sub.add_parser("approve")
    approve.add_argument("proposal_id")
    approve.add_argument("--approved-by", default="operator")
    approve.add_argument("--override-circuit-breaker", action="store_true")
    reject = sub.add_parser("reject")
    reject.add_argument("proposal_id")
    reject.add_argument("--rejected-by", default="operator")
    reject.add_argument("--reason", default="")
    run = sub.add_parser("run")
    run.add_argument("--slug", required=True)
    run.add_argument("--code-file", required=True)
    run.add_argument("--summary", default="")
    run.add_argument("--backup-target", action="append", default=[])
    run.add_argument("--timeout", type=int, default=TIMEOUT_DEFAULT)
    run.add_argument("--override-circuit-breaker", action="store_true")
    runs = sub.add_parser("runs")
    runs.add_argument("--limit", type=int, default=20)
    rollback = sub.add_parser("rollback")
    rollback.add_argument("run_id")
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    engine = DemonioehEngine()
    try:
        if args.cmd == "status":
            payload = engine.status()
        elif args.cmd == "arm":
            payload = engine.arm(args.mode, ttl_sec=args.ttl, armed_by=args.armed_by)
        elif args.cmd == "disarm":
            payload = engine.disarm(reason=args.reason)
        elif args.cmd == "propose":
            payload = engine.propose(
                args.slug,
                read_code(args.code_file),
                summary=args.summary,
                backup_targets=args.backup_target,
                timeout_sec=args.timeout,
                override_circuit_breaker=bool(args.override_circuit_breaker),
            )
        elif args.cmd == "approve":
            payload = engine.approve(
                args.proposal_id,
                approved_by=args.approved_by,
                override_circuit_breaker=bool(args.override_circuit_breaker),
            )
        elif args.cmd == "reject":
            payload = engine.reject(
                args.proposal_id, rejected_by=args.rejected_by, reason=args.reason
            )
        elif args.cmd == "run":
            payload = engine.run(
                args.slug,
                read_code(args.code_file),
                summary=args.summary,
                backup_targets=args.backup_target,
                timeout_sec=args.timeout,
                override_circuit_breaker=bool(args.override_circuit_breaker),
            )
        elif args.cmd == "runs":
            payload = engine.runs(limit=args.limit)
        elif args.cmd == "rollback":
            payload = engine.rollback(args.run_id)
        else:
            raise DemonioehError("unknown_command")
    except DemonioehError as exc:
        emit({"ok": False, "error": exc.code, "detail": exc.detail}, bool(args.json))
        return 1
    emit(payload, bool(args.json))
    return 0 if payload.get("ok", False) else 1


if __name__ == "__main__":
    sys.exit(main())
