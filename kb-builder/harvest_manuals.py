#!/usr/bin/env python3
"""Harvest official manuals into clean Markdown/text under the 20 GB hard cap."""
from __future__ import annotations

import argparse
import html
import os
import re
import shutil
import subprocess
import time
import urllib.request
from pathlib import Path

import yaml

from kb_common import HARD_CAP_BYTES, assert_cap, dir_bytes, repo_root, write_json

KEEP_SUFFIXES = {".md", ".mdx", ".txt", ".markdown", ".rst"}
SKIP_DIR_NAMES = {".git", "node_modules", "i18n", "images", "img", "assets", "static"}
LOCALE_SKIP = re.compile(r"(^|/)(zh|ja|ko|fr|de|pt|ru|it|nl|pl|tr)(/|$)", re.I)


def run(cmd: list[str], cwd: Path | None = None) -> None:
    subprocess.run(cmd, cwd=cwd, check=True)


def clone_repo(url: str, branch: str, dest: Path, subpath: str) -> str:
    if dest.exists():
        shutil.rmtree(dest)
    dest.parent.mkdir(parents=True, exist_ok=True)
    run(["git", "clone", "--quiet", "--depth", "1", "--branch", branch, "--filter=blob:none", "--sparse", url, str(dest)])
    if subpath and subpath != ".":
        run(["git", "sparse-checkout", "set", subpath], cwd=dest)
    else:
        run(["git", "sparse-checkout", "disable"], cwd=dest)
    sha = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=dest, text=True).strip()
    return sha


def should_keep(path: Path, root: Path) -> bool:
    rel = path.relative_to(root).as_posix()
    if any(part in SKIP_DIR_NAMES for part in path.parts):
        return False
    if LOCALE_SKIP.search(rel) and "/es/" not in f"/{rel}/" and not rel.endswith(".es.md"):
        # Keep English default docs; skip obvious non-en/es locale trees.
        if re.search(r"(^|/)(zh-cn|zh-tw|pt-br|ja-jp)(/|$)", rel, re.I):
            return False
    suffix = path.suffix.lower()
    if suffix in KEEP_SUFFIXES:
        return True
    if path.name.endswith(".8.xml") or path.name.endswith(".5.xml") or path.name.endswith(".1.xml"):
        return True
    if path.name.endswith(".in") and path.name.startswith(("smartctl", "smartd")):
        return True
    return False


def xml_or_html_to_text(raw: str) -> str:
    raw = re.sub(r"(?is)<script.*?>.*?</script>", " ", raw)
    raw = re.sub(r"(?is)<style.*?>.*?</style>", " ", raw)
    raw = re.sub(r"(?s)<[^>]+>", " ", raw)
    raw = html.unescape(raw)
    raw = re.sub(r"[ \t]+", " ", raw)
    raw = re.sub(r"\n{3,}", "\n\n", raw)
    return raw.strip() + "\n"


def copy_source_tree(src_root: Path, dest_root: Path, subpath: str) -> int:
    base = src_root if subpath in ("", ".") else src_root / subpath
    if not base.exists():
        return 0
    copied = 0
    for path in base.rglob("*"):
        if not path.is_file() or not should_keep(path, src_root):
            continue
        rel = path.relative_to(base)
        out = dest_root / rel
        out.parent.mkdir(parents=True, exist_ok=True)
        text = path.read_text(encoding="utf-8", errors="replace")
        if path.suffix.lower() in {".xml", ".html", ".htm"} or path.name.endswith(".in"):
            text = xml_or_html_to_text(text)
            out = out.with_suffix(out.suffix + ".txt")
        out.write_text(text, encoding="utf-8")
        copied += 1
    return copied


def extract_man_page(page: str, dest: Path) -> bool:
    dest.parent.mkdir(parents=True, exist_ok=True)
    try:
        raw = subprocess.check_output(["man", "-P", "cat", page], stderr=subprocess.DEVNULL)
    except (subprocess.CalledProcessError, FileNotFoundError):
        return False
    text = raw.decode("utf-8", errors="replace")
    text = re.sub(r".\x08", "", text)
    dest.write_text(text, encoding="utf-8")
    return True


def fetch_url(url: str) -> str:
    req = urllib.request.Request(url, headers={"User-Agent": "murray-kb-builder/1.0 (offline manuals; polite)"})
    with urllib.request.urlopen(req, timeout=45) as resp:
        return resp.read().decode("utf-8", errors="replace")


def robots_allows(robots_url: str, target_url: str) -> bool:
    try:
        body = fetch_url(robots_url)
    except Exception:
        return True
    path = "/" + target_url.split("/", 3)[-1] if "://" in target_url else target_url
    # Conservative: honor Disallow prefixes for User-agent: *
    ua_all = False
    disallows: list[str] = []
    for line in body.splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        if line.lower().startswith("user-agent:"):
            ua_all = line.split(":", 1)[1].strip() == "*"
            continue
        if ua_all and line.lower().startswith("disallow:"):
            rule = line.split(":", 1)[1].strip()
            if rule:
                disallows.append(rule)
    from urllib.parse import urlparse

    p = urlparse(target_url).path or "/"
    return not any(p.startswith(rule) for rule in disallows)


def harvest(manifest_path: Path, out_dir: Path, cache_dir: Path) -> dict:
    manifest = yaml.safe_load(manifest_path.read_text(encoding="utf-8"))
    if out_dir.exists():
        shutil.rmtree(out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    cache_dir.mkdir(parents=True, exist_ok=True)

    sources_meta: dict[str, dict] = {}
    for src in manifest.get("git_sources", []):
        name = src["name"]
        dest_cache = cache_dir / name.replace("/", "__")
        sha = clone_repo(src["url"], str(src["branch"]), dest_cache, src.get("subpath", "."))
        dest_out = out_dir / src["scope"] / name.replace("/", "__")
        copied = copy_source_tree(dest_cache, dest_out, src.get("subpath", "."))
        sources_meta[name] = {"sha": sha, "scope": src["scope"], "files": copied, "method": "git"}
        print(f"[harvest] {name} sha={sha} files={copied}")

    # Extra official source text (API keys / flags missing from Markdown).
    repo_dirs = {src["name"]: cache_dir / src["name"].replace("/", "__") for src in manifest.get("git_sources", [])}
    for extra in manifest.get("extra_text_files", []):
        repo_dir = repo_dirs.get(extra["repo"])
        if not repo_dir:
            continue
        src_file = repo_dir / extra["rel_path"]
        if not src_file.is_file():
            print(f"[harvest] missing extra {extra['rel_path']}")
            continue
        dest = out_dir / extra["scope"] / extra["name"].replace("/", "__") / extra["out_name"]
        dest.parent.mkdir(parents=True, exist_ok=True)
        dest.write_text(src_file.read_text(encoding="utf-8", errors="replace"), encoding="utf-8")

    man_count = 0
    for group in manifest.get("man_pages", []):
        for page in group.get("pages", []):
            dest = out_dir / group["scope"] / "man" / f"{page}.txt"
            if extract_man_page(page, dest):
                man_count += 1
    sources_meta["local-man"] = {"files": man_count, "method": "man"}

    for web in manifest.get("web_sources", []):
        if not robots_allows(web["robots"], web["url"]):
            print(f"[harvest] robots disallow {web['url']}")
            continue
        time.sleep(1.0)
        try:
            raw = fetch_url(web["url"])
        except Exception as exc:
            print(f"[harvest] web fetch failed {web['url']}: {exc}")
            continue
        dest = out_dir / web["scope"] / "web" / f"{web['name']}.txt"
        dest.parent.mkdir(parents=True, exist_ok=True)
        dest.write_text(xml_or_html_to_text(raw), encoding="utf-8")
        sources_meta[web["name"]] = {"url": web["url"], "scope": web["scope"], "method": "web"}

    raw_bytes = dir_bytes(out_dir)
    assert_cap(raw_bytes, 0)
    meta = {
        "raw_bytes": raw_bytes,
        "hard_cap_bytes": HARD_CAP_BYTES,
        "sources": sources_meta,
    }
    write_json(out_dir / "harvest-meta.json", meta)
    print(f"[harvest] raw_bytes={raw_bytes}")
    return meta


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--manifest", default=str(repo_root() / "kb-builder" / "manuals-manifest.yml"))
    parser.add_argument("--out", default=str(repo_root() / "kb-builder" / ".cache" / "harvest"))
    parser.add_argument("--cache", default=str(repo_root() / "kb-builder" / ".cache" / "src"))
    args = parser.parse_args()
    harvest(Path(args.manifest), Path(args.out), Path(args.cache))


if __name__ == "__main__":
    main()
