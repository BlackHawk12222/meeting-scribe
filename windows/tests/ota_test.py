"""CI: the over-the-air updater moves a terminal install from an older version to this one.

    python tests/ota_test.py --work <folder> --out ci-out/ota-test.json [--limited]

1. Zips this checkout twice the way GitHub's archive looks (<top>/windows/...): "old" with __version__ set to
   0.0.9, "new" as it is.
2. Makes a venv like the terminal install and pip-installs the old zip into it.
3. Points SCRIBE_UPDATE_FEED at {"version": <this version>, "zip": <new zip>} and runs
   `python -m scribe_win --update-now --no-relaunch` (as the limited user with --limited): Scribe finds the
   newer version, starts its detached update helper and exits; the helper pip-reinstalls into the venv.
4. Waits for updates/update-result.json and checks `python -m scribe_win --version` is the new version.
Also checks an equal version is NOT an update.
"""
from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import time
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]  # windows/
SKIP = {"models", "speaker-models", "dist", "build", "ci-out", "__pycache__", ".venv", "venv"}


def make_zip(dest: Path, version: str | None) -> None:
    with zipfile.ZipFile(dest, "w", zipfile.ZIP_DEFLATED) as z:
        for f in ROOT.rglob("*"):
            rel = f.relative_to(ROOT)
            if any(p in SKIP for p in rel.parts) or f.is_dir() or f.suffix in (".zip", ".exe", ".msix"):
                continue
            data = f.read_bytes()
            if version and rel.as_posix() == "scribe/__init__.py":
                data = re.sub(rb'__version__ = "[^"]+"', b'__version__ = "' + version.encode() + b'"', data)
            z.writestr("meeting-scribe-test/windows/" + rel.as_posix(), data)


def run(cmd, env=None, timeout=1200):
    print("+", " ".join(str(c) for c in cmd), flush=True)
    p = subprocess.run([str(c) for c in cmd], env=env, capture_output=True, text=True, timeout=timeout)
    print((p.stdout or "")[-3000:], (p.stderr or "")[-3000:], flush=True)
    return p


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--work", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--limited", action="store_true")
    a = ap.parse_args()
    sys.path.insert(0, str(ROOT))
    from scribe import __version__ as new_version

    work = Path(a.work).resolve()
    work.mkdir(parents=True, exist_ok=True)
    out = Path(a.out).resolve()
    # Not from windows/: `python -m scribe_win` there would import the checkout instead of the venv's copy.
    os.chdir(work)
    r: dict = {"new_version": new_version, "old_version": "0.0.9"}
    old_zip, new_zip = work / "old.zip", work / "new.zip"
    make_zip(old_zip, "0.0.9")
    make_zip(new_zip, None)
    venv = work / "venv"
    if not venv.exists():
        run([sys.executable, "-m", "venv", venv])
    py = venv / ("Scripts/python.exe" if os.name == "nt" else "bin/python")
    p = run([py, "-m", "pip", "install", "--disable-pip-version-check", "--no-warn-script-location",
             f"scribe-win @ {old_zip.as_uri()}#subdirectory=windows"])
    r["old_install_exit"] = p.returncode
    r["before"] = run([py, "-m", "scribe_win", "--version"]).stdout.strip()
    env = dict(os.environ)
    appdata = work / "appdata"
    appdata.mkdir(exist_ok=True)
    env["LOCALAPPDATA"] = str(appdata)
    feed = work / "feed.json"
    # same version = no update
    feed.write_text(json.dumps({"version": "0.0.9", "zip": new_zip.as_uri()}), encoding="utf-8")
    env["SCRIBE_UPDATE_FEED"] = str(feed)
    p = run([py, "-m", "scribe_win", "--update-now", "--no-relaunch", "--out", work / "same.json"], env=env)
    same = json.loads((work / "same.json").read_text(encoding="utf-8")) if (work / "same.json").exists() else {}
    r["same_version_found"] = same.get("found", "missing")
    feed.write_text(json.dumps({"version": new_version, "zip": new_zip.as_uri()}), encoding="utf-8")
    cmd = [py, "-m", "scribe_win", "--update-now", "--no-relaunch", "--out", work / "now.json"]
    if a.limited:
        # A real terminal install is made by the same user who runs it; here the runner made the venv, so let
        # the limited test user (Users group) change it the way its owner could.
        if os.name == "nt":
            subprocess.run(["icacls", str(work), "/grant", "*S-1-5-32-545:(OI)(CI)M", "/T", "/Q"],
                           capture_output=True, text=True)
        cmd = [sys.executable, ROOT / "tests" / "run_limited.py", "--timeout", "120", "--"] + cmd
    t0 = time.time()
    p = run(cmd, env=env)
    r["update_now_exit"] = p.returncode
    r["update_now"] = json.loads((work / "now.json").read_text(encoding="utf-8")) if (work / "now.json").exists() else None
    res = appdata / "Scribe" / "updates" / "update-result.json"
    started = bool(r["update_now"] and r["update_now"].get("result_file"))
    while started and time.time() - t0 < 600 and not res.exists():
        time.sleep(3)
    r["helper_result"] = json.loads(res.read_text(encoding="utf-8")) if res.exists() else None
    r["helper_seconds"] = round(time.time() - t0, 1)
    logf = appdata / "Scribe" / "updates" / "update.log"
    if logf.exists():
        print(logf.read_text(encoding="utf-8", errors="replace")[-4000:])
    r["after"] = run([py, "-m", "scribe_win", "--version"]).stdout.strip()
    r["pass"] = (r["old_install_exit"] == 0 and r["before"] == "0.0.9" and r["same_version_found"] is None
                 and bool(r["helper_result"] and r["helper_result"].get("ok")) and r["after"] == new_version)
    out.write_text(json.dumps(r, indent=1), encoding="utf-8")
    print(json.dumps(r, indent=1))
    return 0 if r["pass"] else 1


if __name__ == "__main__":
    sys.exit(main())
