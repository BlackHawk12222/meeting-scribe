"""Over-the-air updates for the terminal install (pythonw -m scribe_win in %LOCALAPPDATA%\\Scribe\\venv).

No admin, per user, no Scribe.exe:
  1. check():  asks GitHub which commit the `windows` branch is on (api.github.com/.../commits/windows), reads
               scribe/__init__.py's __version__ AT THAT COMMIT (raw.githubusercontent.com/<sha>/...), and
               compares version numbers (0.10.0 > 0.9.3). The update is pinned to that commit's zip
               (github.com/.../archive/<sha>.zip), so what is installed is exactly the version that was read.
               SCRIBE_UPDATE_FEED (a file or URL with {"version": ..., "zip": ...}) replaces GitHub in tests.
  2. install(): writes a small helper script (it does not import Scribe) to %LOCALAPPDATA%\\Scribe\\updates,
               starts it with this venv's own pythonw.exe (python.org's signed exe), and Scribe quits.
               The helper waits for Scribe to exit, pip-reinstalls scribe-win from the pinned zip into this
               venv (--force-reinstall --no-deps, then a normal install so a changed pin is picked up),
               writes updates\\update-result.json and starts Scribe again.
The app checks at launch and every 4 hours, shows "Update ready", and installs by itself when
Settings > Updates > "Install updates automatically" is on (default), never during a dictation or a meeting.
"""

from __future__ import annotations

import json
import logging
import os
import re
import subprocess
import sys
import time
import urllib.request
from dataclasses import dataclass
from pathlib import Path

from .updater import parse_version

log = logging.getLogger("scribe")

REPO = "BlackHawk12222/meeting-scribe"
BRANCH = "windows"
COMMIT_URL = f"https://api.github.com/repos/{REPO}/commits/{BRANCH}"
RAW_INIT = "https://raw.githubusercontent.com/" + REPO + "/{sha}/windows/scribe/__init__.py"
ZIP_URL = "https://github.com/" + REPO + "/archive/{sha}.zip"
CHECK_EVERY = 4 * 3600
FEED_ENV = "SCRIBE_UPDATE_FEED"
_VERSION_RX = re.compile(r'^__version__\s*=\s*["\']([^"\']+)["\']', re.M)


@dataclass
class Update:
    version: str
    zip: str  # pip-installable: an https zip pinned to a commit (or a local file in tests)
    sha: str = ""


def newer(remote: str, current: str) -> bool:
    a, b = parse_version(remote), parse_version(current)
    return bool(a) and bool(b) and a > b


def is_terminal_install() -> bool:
    """Scribe was pip-installed into a venv (the terminal install), not frozen, not MSIX, not a git checkout."""
    if getattr(sys, "frozen", False):
        return False
    try:
        from . import packaged

        if packaged.is_packaged():
            return False
    except Exception:  # noqa: BLE001
        pass
    if sys.prefix == getattr(sys, "base_prefix", sys.prefix):
        return False
    here = Path(__file__).resolve()
    return "site-packages" in here.parts and Path(sys.prefix).resolve() in here.parents


def _get(url: str, timeout: int = 20) -> bytes:
    if os.path.exists(url):
        return Path(url).read_bytes()
    req = urllib.request.Request(url, headers={"User-Agent": "Scribe-Windows-updater",
                                               "Accept": "application/vnd.github+json"})
    with urllib.request.urlopen(req, timeout=timeout) as r:  # noqa: S310 (fixed https hosts)
        return r.read()


def check(current: str) -> Update | None:
    feed = os.environ.get(FEED_ENV)
    if feed:
        d = json.loads(_get(feed))
        u = Update(str(d["version"]), str(d["zip"]), str(d.get("sha", "")))
    else:
        sha = json.loads(_get(COMMIT_URL))["sha"]
        if not re.fullmatch(r"[0-9a-f]{40}", sha):
            raise ValueError("unexpected commit id")
        m = _VERSION_RX.search(_get(RAW_INIT.format(sha=sha)).decode("utf-8", "replace"))
        if not m:
            raise ValueError("no version at that commit")
        u = Update(m.group(1), ZIP_URL.format(sha=sha), sha)
    log.info("ota: latest %s (%s), running %s", u.version, u.sha[:7] or u.zip, current)
    return u if newer(u.version, current) else None


HELPER = r'''
"""Scribe update helper (written by Scribe, run with the venv's pythonw.exe). Doesn't import Scribe."""
import json, os, subprocess, sys, time
args = json.loads(sys.argv[1])
log = open(args["log"], "a", encoding="utf-8")
def say(*a):
    log.write(time.strftime("%Y-%m-%d %H:%M:%S ") + " ".join(str(x) for x in a) + "\n"); log.flush()
pid, py, spec = args["pid"], args["python"], args["spec"]
NOWIN = 0x08000000 if os.name == "nt" else 0
def alive(p):
    if os.name != "nt":
        try:
            os.kill(p, 0); return True
        except OSError:
            return False
    import ctypes
    h = ctypes.windll.kernel32.OpenProcess(0x00100000 | 0x1000, False, p)  # SYNCHRONIZE | QUERY_LIMITED
    if not h:
        return False
    r = ctypes.windll.kernel32.WaitForSingleObject(h, 0)
    ctypes.windll.kernel32.CloseHandle(h)
    return r == 0x102  # WAIT_TIMEOUT = still running
say("waiting for Scribe (pid", pid, ") to quit")
for _ in range(600):
    if not alive(pid):
        break
    time.sleep(0.2)
pip = [py, "-m", "pip", "install", "--disable-pip-version-check", "--no-warn-script-location", "--no-input"]
ok = True
for extra in (["--upgrade", "--force-reinstall", "--no-deps"], []):
    say("pip", *extra, spec)
    p = subprocess.run(pip + extra + [spec], capture_output=True, text=True, creationflags=NOWIN)
    log.write((p.stdout or "")[-4000:] + (p.stderr or "")[-4000:]); log.flush()
    if p.returncode != 0:
        ok = False
        say("pip failed", p.returncode)
        break
ver = ""
try:
    ver = subprocess.run([py, "-m", "scribe_win", "--version"], capture_output=True, text=True, timeout=60,
                         creationflags=NOWIN).stdout.strip()
except Exception as e:
    say("version check failed", e)
json.dump({"ok": ok, "version": ver, "wanted": args["version"], "time": time.time()},
          open(args["result"], "w", encoding="utf-8"))
say("done ok=%s version=%s" % (ok, ver))
if args.get("relaunch"):
    exe = args.get("pythonw") or py
    subprocess.Popen([exe, "-m", "scribe_win", "--background" if args.get("background") else "--updated"],
                     cwd=args.get("cwd") or None, creationflags=0x00000008 | 0x00000200 if os.name == "nt" else 0,
                     close_fds=True)
'''


def venv_pythons() -> tuple[str, str]:
    """(python.exe, pythonw.exe) of this venv (both python.org-signed copies)."""
    exe = Path(sys.executable)
    folder = exe.parent
    py = folder / ("python.exe" if os.name == "nt" else "python")
    pyw = folder / ("pythonw.exe" if os.name == "nt" else "python")
    return (str(py if py.exists() else exe), str(pyw if pyw.exists() else exe))


def install(u: Update, updates_root: Path, relaunch: bool = True, background: bool = False) -> Path:
    """Start the detached helper. The caller quits right after; the helper waits for that."""
    updates_root.mkdir(parents=True, exist_ok=True)
    helper = updates_root / "apply_update.py"
    helper.write_text(HELPER, encoding="utf-8")
    result = updates_root / "update-result.json"
    result.unlink(missing_ok=True)
    py, pyw = venv_pythons()
    spec = f"scribe-win @ {u.zip}#subdirectory=windows"
    args = {"pid": os.getpid(), "python": py, "pythonw": pyw, "spec": spec, "version": u.version,
            "log": str(updates_root / "update.log"), "result": str(result), "relaunch": relaunch,
            "background": background, "cwd": str(updates_root.parent)}
    flags = 0
    if os.name == "nt":
        flags = 0x00000008 | 0x00000200 | 0x08000000  # DETACHED_PROCESS | NEW_PROCESS_GROUP | NO_WINDOW
    subprocess.Popen([pyw, str(helper), json.dumps(args)], creationflags=flags, close_fds=True,
                     cwd=str(updates_root))
    log.info("ota: helper started for %s (%s)", u.version, spec)
    return result


def last_result(updates_root: Path) -> dict | None:
    try:
        return json.loads((updates_root / "update-result.json").read_text(encoding="utf-8"))
    except Exception:  # noqa: BLE001
        return None


def update_now(current: str, updates_root: Path, relaunch: bool, out: Path | None) -> int:
    """CLI (`--update-now`, used by CI): check; if newer, start the helper and exit at once."""
    r: dict = {"current": current, "time": time.time()}
    try:
        u = check(current)
        r["found"] = u.version if u else None
        if u:
            r["result_file"] = str(install(u, updates_root, relaunch=relaunch))
    except Exception as e:  # noqa: BLE001
        r["error"] = f"{e.__class__.__name__}: {e}"
    if out:
        out.write_text(json.dumps(r, indent=1), encoding="utf-8")
    if sys.stdout is not None:
        print(json.dumps(r))
    return 0 if "error" not in r else 1
