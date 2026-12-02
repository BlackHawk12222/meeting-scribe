"""Start menu shortcut for a from-source install (pythonw.exe -m scribe_win), written through the
Windows Shell's IShellLink COM object with ctypes (no pywin32).

The pasted install command makes the shortcut itself with PowerShell's WScript.Shell COM object.
When PowerShell runs in Constrained Language Mode (App Control policies can cause that), COM objects
like WScript.Shell are not allowed there, so the command falls back to
    python -m scribe_win --make-shortcut
which does the same from Python.
"""

from __future__ import annotations

import ctypes
import os
import sys
from ctypes import wintypes
from pathlib import Path


class GUID(ctypes.Structure):
    _fields_ = [("Data1", wintypes.DWORD), ("Data2", wintypes.WORD), ("Data3", wintypes.WORD),
                ("Data4", ctypes.c_ubyte * 8)]

    def __init__(self, s: str):
        super().__init__()
        ole32 = ctypes.OleDLL("ole32")
        ole32.CLSIDFromString(ctypes.c_wchar_p(s), ctypes.byref(self))


CLSID_ShellLink = "{00021401-0000-0000-C000-000000000046}"
IID_IShellLinkW = "{000214F9-0000-0000-C000-000000000046}"
IID_IPersistFile = "{0000010b-0000-0000-C000-000000000046}"
CLSCTX_INPROC_SERVER = 1
HRESULT = ctypes.c_long


def _method(ptr: ctypes.c_void_p, index: int, *argtypes):
    vtbl = ctypes.cast(ptr, ctypes.POINTER(ctypes.POINTER(ctypes.c_void_p))).contents
    return ctypes.WINFUNCTYPE(HRESULT, ctypes.c_void_p, *argtypes)(vtbl[index])


def _check(hr: int, what: str) -> None:
    if hr < 0:
        raise OSError(f"{what} failed (HRESULT 0x{hr & 0xFFFFFFFF:08X})")


def make_shortcut(lnk: Path, target: str, arguments: str = "", workdir: str = "", icon: str = "",
                  description: str = "") -> Path:
    if sys.platform != "win32":
        raise OSError("shortcuts are Windows only")
    ole32 = ctypes.OleDLL("ole32")
    ole32.CoInitialize(None)
    link = ctypes.c_void_p()
    ole32.CoCreateInstance(ctypes.byref(GUID(CLSID_ShellLink)), None, CLSCTX_INPROC_SERVER,
                           ctypes.byref(GUID(IID_IShellLinkW)), ctypes.byref(link))
    try:
        W = wintypes.LPCWSTR
        _check(_method(link, 20, W)(link, target), "SetPath")
        if arguments:
            _check(_method(link, 11, W)(link, arguments), "SetArguments")
        if workdir:
            _check(_method(link, 9, W)(link, workdir), "SetWorkingDirectory")
        if description:
            _check(_method(link, 7, W)(link, description), "SetDescription")
        if icon:
            _check(_method(link, 17, W, ctypes.c_int)(link, icon, 0), "SetIconLocation")
        pf = ctypes.c_void_p()
        _check(_method(link, 0, ctypes.POINTER(GUID), ctypes.POINTER(ctypes.c_void_p))(
            link, ctypes.byref(GUID(IID_IPersistFile)), ctypes.byref(pf)), "QueryInterface(IPersistFile)")
        try:
            lnk.parent.mkdir(parents=True, exist_ok=True)
            _check(_method(pf, 6, W, wintypes.BOOL)(pf, str(lnk), True), "IPersistFile.Save")
        finally:
            _method(pf, 2)(pf)
    finally:
        _method(link, 2)(link)
    return lnk


def start_menu_shortcut() -> Path:
    """Start menu > Scribe, launching this venv's pythonw.exe -m scribe_win."""
    exe = Path(sys.executable)
    pyw = exe.with_name("pythonw.exe") if exe.name.lower() == "python.exe" else exe
    programs = Path(os.environ["APPDATA"]) / "Microsoft" / "Windows" / "Start Menu" / "Programs"
    icon = Path(__file__).resolve().parent / "data" / "Scribe.ico"
    home = Path(os.environ.get("LOCALAPPDATA", str(Path.home()))) / "Scribe"
    return make_shortcut(programs / "Scribe.lnk", str(pyw), "-m scribe_win", str(home),
                         str(icon) if icon.exists() else "", "Scribe: hold a key, talk, and it types")
