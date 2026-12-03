"""Keep listening with the laptop lid closed (Windows, no admin).

Two parts:
  * stay_awake(True/False): SetThreadExecutionState(ES_CONTINUOUS | ES_SYSTEM_REQUIRED | ES_AWAYMODE_REQUIRED)
    while Scribe is recording (a dictation or a meeting), so the PC doesn't go to sleep mid-recording.
  * LidAction: while Settings > "Keep listening with the lid closed" is on (the default) and Scribe runs, the
    current power plan's lid-close action (SUB_BUTTONS / LIDACTION) is "Do nothing" on battery and plugged in.
    The values it had before are saved to %LOCALAPPDATA%\\Scribe\\lid-original.json and put back when the
    setting is turned off and when Scribe quits. After a crash, the next launch puts them back only when the
    setting is off (when it is on, the saved originals are kept and used at the next quit).
    powercfg changes the user's active plan; it needs no admin on a normal PC. If it is refused (policy),
    Scribe shows a short message and carries on.
"""

from __future__ import annotations

import json
import logging
import re
import subprocess
import sys
import time
from pathlib import Path
from typing import Callable

log = logging.getLogger("scribe")

ES_CONTINUOUS = 0x80000000
ES_SYSTEM_REQUIRED = 0x00000001
ES_AWAYMODE_REQUIRED = 0x00000040

SUB_BUTTONS = "4f971e89-eebd-4455-a8de-9e59040e7347"
LIDACTION = "5ca83367-6e45-459f-a27b-476b1d01c936"
DO_NOTHING = 0

LID_NOTE = ("Some laptops turn off the built-in microphone when the lid is closed. If Scribe hears nothing with "
            "the lid shut, use a USB or Bluetooth microphone.")
DENIED = "Windows didn't let Scribe change what closing the lid does (your PC's policy). Scribe keeps working; close the lid only while plugged into a screen, or change it in Control Panel > Power Options."

_awake = False


def stay_awake(on: bool) -> bool:
    """While on, Windows won't sleep on its idle timer (away mode where supported)."""
    global _awake
    if sys.platform != "win32":
        _awake = on
        return True
    import ctypes

    flags = ES_CONTINUOUS | (ES_SYSTEM_REQUIRED | ES_AWAYMODE_REQUIRED if on else 0)
    prev = ctypes.windll.kernel32.SetThreadExecutionState(ctypes.c_uint(flags))
    if prev == 0 and on:  # away mode isn't allowed on some PCs: keep the system-required part
        prev = ctypes.windll.kernel32.SetThreadExecutionState(ctypes.c_uint(ES_CONTINUOUS | ES_SYSTEM_REQUIRED))
    _awake = on
    log.info("stay awake %s (%s)", "on" if on else "off", "ok" if prev else "refused")
    return bool(prev)


Runner = Callable[[list[str]], tuple[int, str]]


def _run(args: list[str]) -> tuple[int, str]:
    kw = {}
    if sys.platform == "win32":
        kw["creationflags"] = 0x08000000  # CREATE_NO_WINDOW
    try:
        p = subprocess.run(["powercfg", *args], capture_output=True, text=True, timeout=20, **kw)
        return p.returncode, (p.stdout or "") + (p.stderr or "")
    except Exception as e:  # noqa: BLE001
        return 1, str(e)


_GUID = re.compile(r"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}")
_HEX = re.compile(r":\s*0x([0-9a-fA-F]+)\s*$", re.M)


def parse_query(out: str) -> tuple[int, int] | None:
    """`powercfg /query <scheme> SUB_BUTTONS LIDACTION`: the last two ': 0x...' lines are AC then DC.
    (The labels are translated on non-English Windows; the hex values are not.)"""
    vals = _HEX.findall(out)
    if len(vals) < 2:
        return None
    return int(vals[-2], 16), int(vals[-1], 16)


class LidAction:
    def __init__(self, state_file: Path, run: Runner = _run):
        self.file = state_file
        self.run = run
        self.message = ""

    # ---- powercfg --------------------------------------------------------------------------------
    def scheme(self) -> str | None:
        code, out = self.run(["/getactivescheme"])
        m = _GUID.search(out) if code == 0 else None
        return m.group(0).lower() if m else None

    def query(self, scheme: str = "SCHEME_CURRENT") -> tuple[int, int] | None:
        # /query skips settings marked hidden (the lid action is hidden on PCs without a lid); /qh shows them
        for verb in ("/query", "/qh"):
            code, out = self.run([verb, scheme, SUB_BUTTONS, LIDACTION])
            v = parse_query(out) if code == 0 else None
            if v is not None:
                return v
        return None

    def _set(self, scheme: str, ac: int, dc: int) -> bool:
        ok = True
        for verb, v in (("/setacvalueindex", ac), ("/setdcvalueindex", dc)):
            code, out = self.run([verb, scheme, SUB_BUTTONS, LIDACTION, str(int(v))])
            if code != 0:
                log.warning("powercfg %s refused (%s): %s", verb, code, out.strip()[:200])
                ok = False
        code, out = self.run(["/setactive", scheme])
        if code != 0:
            log.warning("powercfg /setactive refused (%s): %s", code, out.strip()[:200])
            ok = False
        return ok

    # ---- saved originals ---------------------------------------------------------------------------
    def saved(self) -> dict | None:
        try:
            return json.loads(self.file.read_text(encoding="utf-8"))
        except Exception:  # noqa: BLE001
            return None

    # ---- public --------------------------------------------------------------------------------------
    def apply(self) -> bool:
        """Lid close = do nothing (AC + DC). Saves the originals first, unless a save is already there."""
        self.message = ""
        scheme = self.scheme()
        cur = self.query(scheme) if scheme else None
        if not scheme or cur is None:
            self.message = DENIED
            log.warning("lid: couldn't read the power plan")
            return False
        old = self.saved()
        if not old or old.get("scheme") != scheme:
            if old and old.get("scheme") != scheme:  # the user switched plans since: put the old plan back first
                self.restore()
            if cur == (DO_NOTHING, DO_NOTHING):
                log.info("lid: already 'do nothing' on this plan; nothing to save")
                return True
            self.file.write_text(json.dumps({"scheme": scheme, "ac": cur[0], "dc": cur[1], "saved": time.time()}),
                                 encoding="utf-8")
        ok = self._set(scheme, DO_NOTHING, DO_NOTHING) and self.query(scheme) == (DO_NOTHING, DO_NOTHING)
        if not ok:
            self.message = DENIED
            self.restore()
        log.info("lid: close = do nothing (%s), originals %s", "ok" if ok else "refused", self.saved() or old)
        return ok

    def restore(self) -> bool:
        """Put the saved values back and forget them. True when there was nothing to do or it worked."""
        old = self.saved()
        if not old:
            return True
        ok = self._set(old["scheme"], int(old["ac"]), int(old["dc"]))
        if ok or self.query(old["scheme"]) == (int(old["ac"]), int(old["dc"])):
            self.file.unlink(missing_ok=True)
            log.info("lid: restored ac=%s dc=%s", old["ac"], old["dc"])
            return True
        log.warning("lid: restore refused; keeping %s for next time", self.file)
        return False

    def at_launch(self, enabled: bool) -> bool:
        """After a crash the originals are still saved: restore them only if the setting is off."""
        if not enabled:
            return self.restore()
        return self.apply()


def selftest(state_file: Path, out: Path | None) -> int:
    """CI: save, set, check, restore, check (on the runner's real active plan)."""
    la = LidAction(state_file)
    r: dict = {"scheme": la.scheme()}
    r["before"] = la.query()
    r["apply"] = la.apply()
    r["saved_file"] = la.saved()
    r["during"] = la.query()
    r["apply_again_keeps_original"] = None
    if r["apply"]:
        la.apply()
        r["apply_again_keeps_original"] = la.saved() == r["saved_file"]
    r["restore"] = la.restore()
    r["after"] = la.query()
    r["file_left"] = state_file.exists()
    r["message"] = la.message
    before = tuple(r["before"]) if r["before"] else None
    r["pass"] = bool(r["apply"] and tuple(r["during"] or ()) == (0, 0) and r["restore"]
                     and tuple(r["after"] or ()) == before and not r["file_left"]
                     and (r["saved_file"] is None or (r["saved_file"]["ac"], r["saved_file"]["dc"]) == before))
    text = json.dumps(r, indent=1)
    if out:
        out.write_text(text, encoding="utf-8")
    if sys.stdout is not None:
        print(text)
    return 0 if r["pass"] else 1
