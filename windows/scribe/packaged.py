"""Running as an MSIX package (Microsoft Store build).

When Scribe runs from its MSIX package (it has a package identity), three things change:

* Data still goes to %LOCALAPPDATA%\\Scribe as far as Scribe can tell, but Windows redirects new
  files there to the package's private copy:
      %LOCALAPPDATA%\\Packages\\<PackageFamilyName>\\LocalCache\\Local\\Scribe
  Scribe reads and writes it through the normal path. Only programs outside the package (Explorer,
  when you press "Open the folder") see the private copy, so visible_dir() maps to it. Windows
  deletes it when the app is uninstalled.
* The self-updater is off: the Microsoft Store updates the package.
* Start at login uses the package's StartupTask (declared in AppxManifest.xml, off until the user
  turns it on) instead of HKCU\\...\\Run, because HKCU writes from a package are virtualized too.

Nothing here needs admin rights. The StartupTask calls use PyWinRT (winrt-* packages); if they are
missing, start-at-login falls back to telling the user where to switch it on.
"""

from __future__ import annotations

import asyncio
import ctypes
import logging
import subprocess
import tempfile
import os
import sys
from ctypes import wintypes
from pathlib import Path

log = logging.getLogger("scribe")

STARTUP_TASK_ID = "ScribeStartup"  # must match <desktop:StartupTask TaskId=...> in AppxManifest.xml
APPMODEL_ERROR_NO_PACKAGE = 15700
ERROR_INSUFFICIENT_BUFFER = 122

_cache: dict = {}


def _package_string(fn_name: str) -> str | None:
    if sys.platform != "win32":
        return None
    try:
        k32 = ctypes.WinDLL("kernel32", use_last_error=True)
        fn = getattr(k32, fn_name)
    except (OSError, AttributeError):
        return None
    fn.argtypes = [ctypes.POINTER(wintypes.UINT), wintypes.LPWSTR]
    fn.restype = ctypes.c_long
    n = wintypes.UINT(0)
    r = fn(ctypes.byref(n), None)
    if r == APPMODEL_ERROR_NO_PACKAGE or n.value == 0:
        return None
    if r not in (0, ERROR_INSUFFICIENT_BUFFER):
        return None
    buf = ctypes.create_unicode_buffer(n.value + 1)
    if fn(ctypes.byref(n), buf) != 0:
        return None
    return buf.value or None


def full_name() -> str | None:
    if "full" not in _cache:
        _cache["full"] = _package_string("GetCurrentPackageFullName")
    return _cache["full"]


def family_name() -> str | None:
    if "family" not in _cache:
        _cache["family"] = _package_string("GetCurrentPackageFamilyName")
    return _cache["family"]


def is_packaged() -> bool:
    return full_name() is not None


def real_localappdata() -> Path | None:
    base = os.environ.get("LOCALAPPDATA")
    return Path(base) if base else None


def redirected_root() -> Path | None:
    """Where Windows really keeps this package's new %LOCALAPPDATA% files."""
    fam, base = family_name(), real_localappdata()
    if not fam or not base:
        return None
    return base / "Packages" / fam / "LocalCache" / "Local"


def visible_dir(p: Path) -> Path:
    """The path a program outside the package (Explorer) needs to see the folder Scribe sees as p."""
    if not is_packaged():
        return p
    base, red = real_localappdata(), redirected_root()
    if not base or not red:
        return p
    try:
        rel = Path(p).resolve().relative_to(base.resolve())
    except (ValueError, OSError):
        return p
    alt = red / rel
    return alt if alt.exists() else p


# ---- start at login (package StartupTask) ------------------------------------------------------

STATE_NAMES = {0: "disabled", 1: "disabled_by_user", 2: "enabled", 3: "disabled_by_policy", 4: "enabled_by_policy"}


STARTUP_TIMEOUT = 5.0
STARTUP_WORKER_ARG = "--startup-task-worker"
STARTUP_SETTINGS_URL = "ms-settings:startupapps"


async def _startup_operation(action: str) -> str:
    from winrt.windows.applicationmodel import StartupTask  # type: ignore[import-not-found]

    task = await StartupTask.get_async(STARTUP_TASK_ID)
    if action == "enable":
        state = await task.request_enable_async()
    else:
        if action == "disable":
            task.disable()
        state = task.state
    return STATE_NAMES.get(int(state), "unavailable:unknown_state")


def startup_worker(action: str, out: str) -> int:
    """Private CLI helper; a native WinRT stall must not pin the UI/diagnostic process's GIL."""
    if action not in ("state", "enable", "disable"):
        return 2

    async def timed() -> str:
        async with asyncio.timeout(STARTUP_TIMEOUT):
            return await _startup_operation(action)

    try:
        if not is_packaged():
            state = "unavailable:no_package_identity"
        else:
            from winrt.runtime import ApartmentType, init_apartment, uninit_apartment

            init_apartment(ApartmentType.MULTI_THREADED)
            try:
                state = asyncio.run(timed())
            finally:
                uninit_apartment()
    except TimeoutError:
        state = "unavailable:timeout"
    except Exception as e:  # noqa: BLE001
        state = f"unavailable:{type(e).__name__}"
    Path(out).write_text(state, encoding="utf-8")
    return 0


def _startup_call(action: str, timeout: float = STARTUP_TIMEOUT) -> str:
    """Called off the Qt thread. The parent deadline also covers uncooperative WinRT cancellation."""
    if not is_packaged():
        return "unavailable:not_packaged"
    try:
        with tempfile.TemporaryDirectory(prefix="scribe-startup-") as tmp:
            out = Path(tmp) / "result.txt"
            cmd = [sys.executable]
            if not getattr(sys, "frozen", False):
                cmd += ["-m", "scribe_win"]
            cmd += [STARTUP_WORKER_ARG, action, str(out)]
            subprocess.run(cmd, check=True, timeout=timeout, stdin=subprocess.DEVNULL,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            state = out.read_text(encoding="utf-8").strip()
            if state in STATE_NAMES.values() or state.startswith("unavailable:"):
                return state
            return "unavailable:invalid_response"
    except subprocess.TimeoutExpired:
        log.warning("startup task helper timed out after %.0fs", timeout)
        return "unavailable:timeout"
    except (OSError, subprocess.CalledProcessError) as e:
        log.warning("startup task helper unavailable: %s", e)
        return f"unavailable:{type(e).__name__}"


def startup_cached_state() -> str | None:
    """Nonblocking access for the Settings pane; None means not checked yet."""
    return _cache.get("startup")


def startup_state(refresh: bool = False) -> str:
    if _cache.get("startup") == "unavailable:timeout":
        return _cache["startup"]
    if refresh or "startup" not in _cache:
        _cache["startup"] = _startup_call("state")
    return _cache["startup"]


def startup_set(on: bool) -> str:
    if _cache.get("startup") == "unavailable:timeout":
        return _cache["startup"]
    _cache["startup"] = state = _startup_call("enable" if on else "disable")
    return state


def launched_at_login() -> bool:
    """True when Windows started this packaged process through the StartupTask."""
    if not is_packaged():
        return False
    try:
        from winrt.windows.applicationmodel import AppInstance  # type: ignore[import-not-found]
        from winrt.windows.applicationmodel.activation import ActivationKind  # type: ignore[import-not-found]

        args = AppInstance.get_activated_event_args()
        return args is not None and int(args.kind) == int(ActivationKind.STARTUP_TASK)
    except Exception:  # noqa: BLE001
        log.info("could not read the activation kind", exc_info=True)
        return False


def info() -> dict:
    """For --privcheck and the log."""
    d: dict = {"packaged": is_packaged()}
    if d["packaged"]:
        d["package_full_name"] = full_name()
        d["package_family_name"] = family_name()
        r = redirected_root()
        d["redirected_localappdata"] = str(r) if r else None
    return d
