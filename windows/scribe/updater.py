"""Auto-update without admin rights.

    1. check():    GitHub releases of the repo; only tags that start with "windows-" count
                   (e.g. "windows-v0.3.0"). The asset must be the portable zip
                   "Scribe-Windows-<version>.zip" (any name matching Scribe-Windows*.zip that is
                   not the Setup exe). Drafts are ignored; pre-releases only if allowed.
    2. download(): into %LOCALAPPDATA%\\Scribe\\updates (user-writable), SHA-256 checked against the
                   asset's "digest" field from the GitHub API, or a "<asset>.sha256" asset.
                   Unzipped to updates\\staged\\<version>.
    3. apply on restart: a small .cmd script (cmd.exe, no admin) waits for Scribe to exit,
                   copies the staged folder over the app folder with robocopy /E (never deletes), then starts the new
                   Scribe.exe. The app folder is the unzipped portable folder or
                   %LOCALAPPDATA%\\Programs\\Scribe for the per-user installer: both belong to the
                   user. If the folder isn't writable (someone put Scribe in Program Files), Scribe
                   says so and opens the staged folder instead of asking for admin.

Nothing is published by this code. See windows/README.md "Publishing a Windows update".
"""

from __future__ import annotations

import hashlib
import json
import logging
import os
import re
import shutil
import subprocess
import sys
import tempfile
import urllib.request
import zipfile
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Callable, Optional

log = logging.getLogger("scribe")

REPO = "BlackHawk12222/meeting-scribe"
RELEASES_URL = f"https://api.github.com/repos/{REPO}/releases?per_page=30"
TAG_PREFIX = "windows-"
ASSET_RX = re.compile(r"^Scribe-Windows.*\.zip$", re.I)


def parse_version(v: str) -> tuple:
    v = v.strip()
    if v.startswith(TAG_PREFIX):
        v = v[len(TAG_PREFIX):]
    v = v.lstrip("vV")
    m = re.match(r"^(\d+(?:\.\d+)*)(.*)$", v)
    if not m:
        return ()
    nums = tuple(int(x) for x in m.group(1).split("."))
    nums = nums + (0,) * (4 - len(nums))
    # a suffix (e.g. "-beta1") sorts before the plain version
    return nums + ((0, m.group(2)) if m.group(2) else (1, ""),)


@dataclass
class UpdateInfo:
    version: str
    tag: str
    asset_name: str
    url: str
    size: int
    sha256: str  # "" if the release gives none
    sha256_url: str
    notes: str
    prerelease: bool


def pick_update(releases: list[dict], current: str, allow_prerelease: bool = False) -> UpdateInfo | None:
    best: UpdateInfo | None = None
    cur = parse_version(current)
    for r in releases:
        tag = r.get("tag_name") or ""
        if not tag.startswith(TAG_PREFIX) or r.get("draft"):
            continue
        if r.get("prerelease") and not allow_prerelease:
            continue
        ver = parse_version(tag)
        if not ver or ver <= cur:
            continue
        assets = r.get("assets") or []
        zips = [a for a in assets if ASSET_RX.match(a.get("name", "")) and "setup" not in a.get("name", "").lower()]
        if not zips:
            continue
        a = zips[0]
        digest = a.get("digest") or ""
        sha = digest.split(":", 1)[1] if digest.startswith("sha256:") else ""
        side = next((x for x in assets if x.get("name") == a["name"] + ".sha256"), None)
        info = UpdateInfo(tag[len(TAG_PREFIX):].lstrip("vV"), tag, a["name"], a.get("browser_download_url", ""),
                          int(a.get("size") or 0), sha, side.get("browser_download_url", "") if side else "",
                          (r.get("body") or "")[:4000], bool(r.get("prerelease")))
        if best is None or parse_version(info.tag) > parse_version(best.tag):
            best = info
    return best


def _get(url: str, timeout: int = 20) -> bytes:
    req = urllib.request.Request(url, headers={"User-Agent": "Scribe-Windows-Updater",
                                               "Accept": "application/vnd.github+json"})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return r.read()


def check(current: str, allow_prerelease: bool = False, url: str = RELEASES_URL) -> UpdateInfo | None:
    data = json.loads(_get(url).decode("utf-8"))
    return pick_update(data if isinstance(data, list) else [], current, allow_prerelease)


def download(info: UpdateInfo, updates_root: Path,
             progress: Optional[Callable[[float], None]] = None) -> Path:
    """Download + verify + unzip. Returns the staged folder (the one that contains Scribe.exe)."""
    updates_root = Path(updates_root)
    updates_root.mkdir(parents=True, exist_ok=True)
    part = updates_root / (info.asset_name + ".part")
    sha = hashlib.sha256()
    req = urllib.request.Request(info.url, headers={"User-Agent": "Scribe-Windows-Updater"})
    with urllib.request.urlopen(req, timeout=60) as resp, open(part, "wb") as out:
        total = int(resp.headers.get("Content-Length") or info.size or 0)
        done = 0
        while True:
            chunk = resp.read(1 << 20)
            if not chunk:
                break
            out.write(chunk)
            sha.update(chunk)
            done += len(chunk)
            if progress and total:
                progress(done / total)
    expected = info.sha256
    if not expected and info.sha256_url:
        expected = _get(info.sha256_url).decode("utf-8", "replace").split()[0].strip().lower()
    if not expected:
        part.unlink(missing_ok=True)
        raise RuntimeError("The update has no SHA-256 checksum, so Scribe won't install it.")
    if sha.hexdigest().lower() != expected.lower():
        part.unlink(missing_ok=True)
        raise RuntimeError("The downloaded update is damaged (checksum mismatch).")
    staged = updates_root / "staged" / info.version
    shutil.rmtree(staged, ignore_errors=True)
    staged.mkdir(parents=True)
    with zipfile.ZipFile(part) as z:
        for n in z.namelist():
            p = Path(n)
            if p.is_absolute() or ".." in p.parts:
                raise RuntimeError("The update archive has unsafe paths.")
        z.extractall(staged)
    part.unlink(missing_ok=True)
    exe = next(staged.rglob("Scribe.exe"), None)
    if exe is None:
        raise RuntimeError("The update does not contain Scribe.exe.")
    folder = exe.parent
    (updates_root / "pending.json").write_text(json.dumps({"version": info.version, "folder": str(folder),
                                                          "info": asdict(info)}), encoding="utf-8")
    return folder


def pending(updates_root: Path) -> dict | None:
    p = Path(updates_root) / "pending.json"
    try:
        d = json.loads(p.read_text(encoding="utf-8"))
        return d if Path(d["folder"]).is_dir() else None
    except Exception:  # noqa: BLE001
        return None


def app_folder() -> Path | None:
    """The folder this Scribe.exe runs from (None when running from source)."""
    if getattr(sys, "frozen", False):
        return Path(sys.executable).resolve().parent
    return None


def folder_writable(folder: Path) -> bool:
    try:
        fd, name = tempfile.mkstemp(prefix=".scribe-write-test-", dir=str(folder))
        os.close(fd)
        os.unlink(name)
        return True
    except OSError:
        return False


def write_apply_script(staged: Path, target: Path, pid: int, updates_root: Path, relaunch: bool = True) -> Path:
    """The .cmd that swaps the files after Scribe exits. Runs as the user, no elevation."""
    script = Path(updates_root) / "apply-update.cmd"
    log_file = Path(updates_root) / "apply-update.log"
    exe = target / "Scribe.exe"
    lines = [
        "@echo off",
        "setlocal",
        f'set "SRC={staged}"',
        f'set "DST={target}"',
        f'echo Applying update from %SRC% to %DST% > "{log_file}"',
        ":wait",
        f'tasklist /FI "PID eq {pid}" 2>nul | find "{pid}" >nul',
        "if not errorlevel 1 (",
        "  timeout /t 1 /nobreak >nul",
        "  goto wait",
        ")",
        f'robocopy "%SRC%" "%DST%" /E /R:3 /W:1 /NFL /NDL /NJH /NJS >> "{log_file}"',
        "if %ERRORLEVEL% GEQ 8 (",
        f'  echo robocopy failed with %ERRORLEVEL% >> "{log_file}"',
        "  exit /b 1",
        ")",
        f'del "{Path(updates_root) / "pending.json"}" >nul 2>&1',
        f'rmdir /s /q "{Path(updates_root) / "staged"}" >nul 2>&1',
        f'echo done >> "{log_file}"',
    ]
    if relaunch:
        lines.append(f'start "" "{exe}"')
    lines.append("exit /b 0")
    script.write_text("\r\n".join(lines) + "\r\n", encoding="utf-8")
    return script


def launch_apply(script: Path) -> None:
    flags = 0
    if sys.platform == "win32":
        flags = subprocess.CREATE_NO_WINDOW | subprocess.DETACHED_PROCESS | subprocess.CREATE_NEW_PROCESS_GROUP
    subprocess.Popen(["cmd.exe", "/c", str(script)], creationflags=flags, close_fds=True)
