"""Small Win32 helpers through ctypes: clipboard, Ctrl+V / typing, no-activate windows, single instance,
foreground app, privilege checks (all per-user; nothing here needs or asks for admin rights)."""

from __future__ import annotations

import ctypes
import logging
import sys
import time
from ctypes import wintypes

log = logging.getLogger("scribe")

IS_WINDOWS = sys.platform == "win32"

if IS_WINDOWS:
    user32 = ctypes.WinDLL("user32", use_last_error=True)
    kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)

    HGLOBAL = wintypes.HANDLE
    user32.OpenClipboard.argtypes = [wintypes.HWND]
    user32.OpenClipboard.restype = wintypes.BOOL
    user32.CloseClipboard.restype = wintypes.BOOL
    user32.EmptyClipboard.restype = wintypes.BOOL
    user32.GetClipboardData.argtypes = [wintypes.UINT]
    user32.GetClipboardData.restype = wintypes.HANDLE
    user32.SetClipboardData.argtypes = [wintypes.UINT, wintypes.HANDLE]
    user32.SetClipboardData.restype = wintypes.HANDLE
    user32.EnumClipboardFormats.argtypes = [wintypes.UINT]
    user32.EnumClipboardFormats.restype = wintypes.UINT
    user32.RegisterClipboardFormatW.argtypes = [wintypes.LPCWSTR]
    user32.RegisterClipboardFormatW.restype = wintypes.UINT
    kernel32.GlobalAlloc.argtypes = [wintypes.UINT, ctypes.c_size_t]
    kernel32.GlobalAlloc.restype = HGLOBAL
    kernel32.GlobalLock.argtypes = [HGLOBAL]
    kernel32.GlobalLock.restype = ctypes.c_void_p
    kernel32.GlobalUnlock.argtypes = [HGLOBAL]
    kernel32.GlobalUnlock.restype = wintypes.BOOL
    kernel32.GlobalSize.argtypes = [HGLOBAL]
    kernel32.GlobalSize.restype = ctypes.c_size_t
    kernel32.GlobalFree.argtypes = [HGLOBAL]
    kernel32.GlobalFree.restype = HGLOBAL
    user32.GetWindowLongW.argtypes = [wintypes.HWND, ctypes.c_int]
    user32.GetWindowLongW.restype = ctypes.c_long
    user32.SetWindowLongW.argtypes = [wintypes.HWND, ctypes.c_int, ctypes.c_long]
    user32.SetWindowLongW.restype = ctypes.c_long
    user32.GetParent.argtypes = [wintypes.HWND]
    user32.GetParent.restype = wintypes.HWND
    kernel32.CreateMutexW.argtypes = [ctypes.c_void_p, wintypes.BOOL, wintypes.LPCWSTR]
    kernel32.CreateMutexW.restype = wintypes.HANDLE

CF_UNICODETEXT = 13
CF_DIB = 8
CF_HDROP = 15
CF_DIBV5 = 17
GMEM_MOVEABLE = 0x0002


def _open_clipboard() -> bool:
    for _ in range(25):
        if user32.OpenClipboard(None):
            return True
        time.sleep(0.02)
    return False


def _formats_to_keep() -> set[int]:
    keep = {CF_UNICODETEXT, CF_DIB, CF_DIBV5, CF_HDROP}
    for name in ("HTML Format", "Rich Text Format", "PNG"):
        fmt = user32.RegisterClipboardFormatW(name)
        if fmt:
            keep.add(fmt)
    return keep


def clipboard_snapshot(limit_bytes: int = 64 * 1024 * 1024) -> list[tuple[int, bytes]] | None:
    """Copy the clipboard's common formats (text, rich text, HTML, images, files) so we can put them back."""
    if not IS_WINDOWS or not _open_clipboard():
        return None
    saved: list[tuple[int, bytes]] = []
    try:
        keep = _formats_to_keep()
        total, fmt = 0, 0
        while True:
            fmt = user32.EnumClipboardFormats(fmt)
            if not fmt:
                break
            if fmt not in keep:
                continue
            h = user32.GetClipboardData(fmt)
            if not h:
                continue
            size = kernel32.GlobalSize(h)
            if not size or total + size > limit_bytes:
                continue
            p = kernel32.GlobalLock(h)
            if not p:
                continue
            try:
                saved.append((fmt, ctypes.string_at(p, size)))
                total += size
            finally:
                kernel32.GlobalUnlock(h)
    finally:
        user32.CloseClipboard()
    return saved


def _set_formats(items: list[tuple[int, bytes]]) -> bool:
    if not _open_clipboard():
        return False
    try:
        user32.EmptyClipboard()
        for fmt, data in items:
            h = kernel32.GlobalAlloc(GMEM_MOVEABLE, max(len(data), 1))
            if not h:
                continue
            p = kernel32.GlobalLock(h)
            ctypes.memmove(p, data, len(data))
            kernel32.GlobalUnlock(h)
            if not user32.SetClipboardData(fmt, h):
                kernel32.GlobalFree(h)
        return True
    finally:
        user32.CloseClipboard()


def clipboard_set_text(text: str) -> bool:
    if not IS_WINDOWS:
        return False
    return _set_formats([(CF_UNICODETEXT, (text + "\0").encode("utf-16-le"))])


def clipboard_restore(snapshot: list[tuple[int, bytes]] | None) -> None:
    if not IS_WINDOWS or snapshot is None:
        return
    if not snapshot:
        if _open_clipboard():
            user32.EmptyClipboard()
            user32.CloseClipboard()
        return
    _set_formats(snapshot)


def clipboard_sequence() -> int:
    """Changes whenever anyone writes the clipboard (not on a read)."""
    if not IS_WINDOWS:
        return 0
    try:
        return int(user32.GetClipboardSequenceNumber())
    except Exception:  # noqa: BLE001
        return 0


def clipboard_busy() -> bool:
    """Some app has the clipboard open right now (e.g. the target app reading our text)."""
    if not IS_WINDOWS:
        return False
    try:
        return bool(user32.GetOpenClipboardWindow())
    except Exception:  # noqa: BLE001
        return False


# ---- keyboard input -------------------------------------------------------------------------

INPUT_KEYBOARD = 1
KEYEVENTF_KEYUP = 0x0002
VK_CONTROL = 0x11
VK_V = 0x56


class KEYBDINPUT(ctypes.Structure):
    _fields_ = [
        ("wVk", wintypes.WORD),
        ("wScan", wintypes.WORD),
        ("dwFlags", wintypes.DWORD),
        ("time", wintypes.DWORD),
        ("dwExtraInfo", ctypes.c_size_t),
    ]


class MOUSEINPUT(ctypes.Structure):
    _fields_ = [
        ("dx", wintypes.LONG),
        ("dy", wintypes.LONG),
        ("mouseData", wintypes.DWORD),
        ("dwFlags", wintypes.DWORD),
        ("time", wintypes.DWORD),
        ("dwExtraInfo", ctypes.c_size_t),
    ]


class _INPUTUNION(ctypes.Union):
    _fields_ = [("ki", KEYBDINPUT), ("mi", MOUSEINPUT)]


class INPUT(ctypes.Structure):
    _fields_ = [("type", wintypes.DWORD), ("u", _INPUTUNION)]


def _key(vk: int, up: bool) -> INPUT:
    i = INPUT()
    i.type = INPUT_KEYBOARD
    i.u.ki = KEYBDINPUT(vk, 0, KEYEVENTF_KEYUP if up else 0, 0, 0)
    return i


def send_ctrl_v() -> None:
    if not IS_WINDOWS:
        return
    seq = (INPUT * 4)(_key(VK_CONTROL, False), _key(VK_V, False), _key(VK_V, True), _key(VK_CONTROL, True))
    sent = user32.SendInput(4, seq, ctypes.sizeof(INPUT))
    if sent != 4:
        log.warning("SendInput sent %s of 4 events (error %s)", sent, ctypes.get_last_error())


# ---- windows ---------------------------------------------------------------------------------

GWL_EXSTYLE = -20
WS_EX_TOOLWINDOW = 0x00000080
WS_EX_TOPMOST = 0x00000008
WS_EX_NOACTIVATE = 0x08000000


def make_no_activate(hwnd: int) -> None:
    """Keep a window from ever taking keyboard focus (so the paste goes to the user's app)."""
    if not IS_WINDOWS or not hwnd:
        return
    try:
        style = user32.GetWindowLongW(hwnd, GWL_EXSTYLE)
        user32.SetWindowLongW(hwnd, GWL_EXSTYLE, style | WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW | WS_EX_TOPMOST)
    except Exception:  # noqa: BLE001
        log.exception("could not set no-activate style")


def enable_dpi_awareness() -> None:
    if not IS_WINDOWS:
        return
    try:
        ctypes.windll.shcore.SetProcessDpiAwareness(1)
    except Exception:  # noqa: BLE001
        try:
            user32.SetProcessDPIAware()
        except Exception:  # noqa: BLE001
            pass


_mutex = None


def single_instance(name: str = "Local\\ScribeWindowsDictation") -> bool:
    """True if this is the only running copy."""
    global _mutex
    if not IS_WINDOWS:
        return True
    _mutex = kernel32.CreateMutexW(None, False, name)
    return ctypes.get_last_error() != 183  # ERROR_ALREADY_EXISTS


# ---- typing as Unicode keystrokes (fallback for apps that block paste) ------------------------

KEYEVENTF_UNICODE = 0x0004


def send_unicode_text(text: str) -> int:
    """Type text with SendInput KEYEVENTF_UNICODE. Returns the number of events sent."""
    if not IS_WINDOWS or not text:
        return 0
    data = text.replace("\r\n", "\n").replace("\n", "\r").encode("utf-16-le")
    units = [int.from_bytes(data[i:i + 2], "little") for i in range(0, len(data), 2)]
    events = []
    for u in units:
        for up in (False, True):
            i = INPUT()
            i.type = INPUT_KEYBOARD
            i.u.ki = KEYBDINPUT(0, u, KEYEVENTF_UNICODE | (KEYEVENTF_KEYUP if up else 0), 0, 0)
            events.append(i)
    sent = 0
    for k in range(0, len(events), 64):
        chunk = events[k:k + 64]
        arr = (INPUT * len(chunk))(*chunk)
        sent += user32.SendInput(len(chunk), arr, ctypes.sizeof(INPUT))
        time.sleep(0.002)
    return sent


# ---- foreground app (for "Pasted into <App>" and history) and privilege checks ---------------

PROCESS_QUERY_LIMITED_INFORMATION = 0x1000
TOKEN_QUERY = 0x0008
TokenElevation = 20
TokenIntegrityLevel = 25

FRIENDLY_APPS = {
    "chrome": "Chrome", "msedge": "Edge", "firefox": "Firefox", "brave": "Brave", "opera": "Opera",
    "winword": "Word", "excel": "Excel", "powerpnt": "PowerPoint", "outlook": "Outlook", "onenote": "OneNote",
    "notepad": "Notepad", "code": "VS Code", "slack": "Slack", "teams": "Teams", "ms-teams": "Teams",
    "discord": "Discord", "notion": "Notion", "explorer": "Explorer", "windowsterminal": "Terminal",
    "cmd": "Command Prompt", "powershell": "PowerShell", "pwsh": "PowerShell", "obsidian": "Obsidian",
    "thunderbird": "Thunderbird", "wordpad": "WordPad", "zoom": "Zoom", "whatsapp": "WhatsApp",
}


def _process_path(pid: int) -> str:
    h = kernel32.OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, False, pid)
    if not h:
        return ""
    try:
        buf = ctypes.create_unicode_buffer(1024)
        size = wintypes.DWORD(1024)
        if kernel32.QueryFullProcessImageNameW(h, 0, buf, ctypes.byref(size)):
            return buf.value
        return ""
    finally:
        kernel32.CloseHandle(h)


def foreground_app() -> tuple[str, int]:
    """(friendly app name, pid) of the window that has focus."""
    if not IS_WINDOWS:
        return "", 0
    try:
        hwnd = user32.GetForegroundWindow()
        pid = wintypes.DWORD(0)
        user32.GetWindowThreadProcessId(hwnd, ctypes.byref(pid))
        path = _process_path(pid.value)
        stem = path.replace("/", "\\").rsplit("\\", 1)[-1].rsplit(".", 1)[0] if path else ""
        if not stem:
            return "", pid.value
        return FRIENDLY_APPS.get(stem.lower(), stem[:1].upper() + stem[1:]), pid.value
    except Exception:  # noqa: BLE001
        return "", 0


def _token_info(token, cls: int, size: int = 64):
    buf = ctypes.create_string_buffer(size)
    ret = wintypes.DWORD(0)
    if not advapi32.GetTokenInformation(token, cls, buf, size, ctypes.byref(ret)):
        return None
    return buf


def _process_token(pid: int | None):
    if pid is None:
        h = kernel32.GetCurrentProcess()
        close = False
    else:
        h = kernel32.OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, False, pid)
        close = True
        if not h:
            return None, None
    tok = wintypes.HANDLE()
    ok = advapi32.OpenProcessToken(h, TOKEN_QUERY, ctypes.byref(tok))
    if close:
        kernel32.CloseHandle(h)
    return (tok if ok else None), True


def integrity_level(pid: int | None = None) -> int | None:
    """Mandatory integrity RID: 0x2000 medium, 0x3000 high (elevated), 0x4000 system. None = unknown."""
    if not IS_WINDOWS:
        return None
    tok, _ = _process_token(pid)
    if not tok:
        return None
    try:
        buf = _token_info(tok, TokenIntegrityLevel, 256)
        if buf is None:
            return None
        psid = ctypes.cast(buf, ctypes.POINTER(ctypes.c_void_p))[0]
        count = ctypes.cast(advapi32.GetSidSubAuthorityCount(psid), ctypes.POINTER(ctypes.c_ubyte))[0]
        rid = ctypes.cast(advapi32.GetSidSubAuthority(psid, count - 1), ctypes.POINTER(wintypes.DWORD))[0]
        return int(rid)
    finally:
        kernel32.CloseHandle(tok)


def is_elevated(pid: int | None = None) -> bool | None:
    if not IS_WINDOWS:
        return None
    tok, _ = _process_token(pid)
    if not tok:
        return None
    try:
        buf = _token_info(tok, TokenElevation, 4)
        return None if buf is None else bool(int.from_bytes(buf.raw[:4], "little"))
    finally:
        kernel32.CloseHandle(tok)


def is_user_admin() -> bool:
    """True only if this process has an enabled Administrators group (an elevated admin)."""
    if not IS_WINDOWS:
        return False
    try:
        return bool(ctypes.windll.shell32.IsUserAnAdmin())
    except Exception:  # noqa: BLE001
        return False


def paste_blocked_for(pid: int) -> bool:
    """Windows (UIPI) drops our keystrokes into a window of a higher integrity level, such as an
    app running as administrator. A non-admin Scribe can't change that; we leave the text on the
    clipboard instead and say so."""
    if not IS_WINDOWS or not pid:
        return False
    mine = integrity_level(None) or 0x2000
    theirs = integrity_level(pid)
    if theirs is None:
        # Can't even read it: usually an elevated or protected process.
        return True
    return theirs > mine


# ---- start at login (per user: HKCU\Software\Microsoft\Windows\CurrentVersion\Run) ---------

RUN_KEY = r"Software\Microsoft\Windows\CurrentVersion\Run"


def run_at_login_get(name: str = "Scribe") -> str | None:
    if not IS_WINDOWS:
        return None
    import winreg

    try:
        with winreg.OpenKey(winreg.HKEY_CURRENT_USER, RUN_KEY) as k:
            return winreg.QueryValueEx(k, name)[0]
    except FileNotFoundError:
        return None
    except OSError:
        return None


def run_at_login_set(enabled: bool, command: str, name: str = "Scribe") -> bool:
    if not IS_WINDOWS:
        return False
    import winreg

    try:
        with winreg.CreateKeyEx(winreg.HKEY_CURRENT_USER, RUN_KEY, 0, winreg.KEY_SET_VALUE | winreg.KEY_QUERY_VALUE) as k:
            if enabled:
                winreg.SetValueEx(k, name, 0, winreg.REG_SZ, command)
            else:
                try:
                    winreg.DeleteValue(k, name)
                except FileNotFoundError:
                    pass
        return True
    except OSError:
        log.exception("could not change the Run key")
        return False


def exe_command(extra: str = "--background") -> str:
    """Command line that starts this copy of Scribe (frozen exe or python from source)."""
    if getattr(sys, "frozen", False):
        return f'"{sys.executable}" {extra}'.strip()
    import os

    script = os.path.abspath(sys.argv[0])
    pyw = sys.executable.replace("python.exe", "pythonw.exe")
    if os.path.basename(os.path.dirname(script)) == "scribe_win" and script.endswith("__main__.py"):
        return f'"{pyw}" -m scribe_win {extra}'.strip()  # installed from source (pip): pythonw -m scribe_win
    return f'"{pyw}" "{script}" {extra}'.strip()


# ---- keyboard layout -----------------------------------------------------------------------


def layout_has_altgr() -> bool:
    """True if the current keyboard layout types characters with AltGr (Ctrl+Alt+key)."""
    if not IS_WINDOWS:
        return False
    try:
        hkl = user32.GetKeyboardLayout(0)
        for ch in "@€{[]}\\|~#$áéíóú":
            r = user32.VkKeyScanExW(ord(ch), hkl)
            if r != -1 and r != 0xFFFF and ((r >> 8) & 0x06) == 0x06:  # Ctrl+Alt
                return True
    except Exception:  # noqa: BLE001
        pass
    return False


if IS_WINDOWS:
    advapi32 = ctypes.WinDLL("advapi32", use_last_error=True)
    kernel32.OpenProcess.argtypes = [wintypes.DWORD, wintypes.BOOL, wintypes.DWORD]
    kernel32.OpenProcess.restype = wintypes.HANDLE
    kernel32.CloseHandle.argtypes = [wintypes.HANDLE]
    kernel32.GetCurrentProcess.restype = wintypes.HANDLE
    kernel32.QueryFullProcessImageNameW.argtypes = [wintypes.HANDLE, wintypes.DWORD, wintypes.LPWSTR,
                                                     ctypes.POINTER(wintypes.DWORD)]
    advapi32.OpenProcessToken.argtypes = [wintypes.HANDLE, wintypes.DWORD, ctypes.POINTER(wintypes.HANDLE)]
    advapi32.GetTokenInformation.argtypes = [wintypes.HANDLE, ctypes.c_int, ctypes.c_void_p, wintypes.DWORD,
                                             ctypes.POINTER(wintypes.DWORD)]
    advapi32.GetSidSubAuthorityCount.argtypes = [ctypes.c_void_p]
    advapi32.GetSidSubAuthorityCount.restype = ctypes.c_void_p
    advapi32.GetSidSubAuthority.argtypes = [ctypes.c_void_p, wintypes.DWORD]
    advapi32.GetSidSubAuthority.restype = ctypes.c_void_p
    user32.GetForegroundWindow.restype = wintypes.HWND
    user32.GetWindowThreadProcessId.argtypes = [wintypes.HWND, ctypes.POINTER(wintypes.DWORD)]
    user32.GetKeyboardLayout.argtypes = [wintypes.DWORD]
    user32.GetKeyboardLayout.restype = ctypes.c_void_p
    user32.VkKeyScanExW.argtypes = [wintypes.WCHAR, ctypes.c_void_p]
    user32.VkKeyScanExW.restype = ctypes.c_short
    user32.SendInput.argtypes = [wintypes.UINT, ctypes.c_void_p, ctypes.c_int]
    user32.SendInput.restype = wintypes.UINT


# ---- password fields (Mac 0.8.7: a password field detected for sure gets nothing typed) ----------


class _GUITHREADINFO(ctypes.Structure):
    _fields_ = [("cbSize", wintypes.DWORD), ("flags", wintypes.DWORD), ("hwndActive", wintypes.HWND),
                ("hwndFocus", wintypes.HWND), ("hwndCapture", wintypes.HWND), ("hwndMenuOwner", wintypes.HWND),
                ("hwndMoveSize", wintypes.HWND), ("hwndCaret", wintypes.HWND), ("rcCaret", wintypes.RECT)]


ES_PASSWORD = 0x0020
EM_GETPASSWORDCHAR = 0x00D2


def focused_is_password() -> bool:
    """True when the focused control is a classic Win32 password box (Edit/RichEdit with ES_PASSWORD, or one
    that answers EM_GETPASSWORDCHAR). Browser and UWP password fields are not visible this way (they would need
    UI Automation), so for those this returns False."""
    if not IS_WINDOWS:
        return False
    try:
        fg = user32.GetForegroundWindow()
        tid = user32.GetWindowThreadProcessId(fg, None)
        gti = _GUITHREADINFO()
        gti.cbSize = ctypes.sizeof(_GUITHREADINFO)
        if not user32.GetGUIThreadInfo(tid, ctypes.byref(gti)) or not gti.hwndFocus:
            return False
        h = gti.hwndFocus
        buf = ctypes.create_unicode_buffer(256)
        user32.GetClassNameW(h, buf, 256)
        cls = buf.value.lower()
        if "edit" not in cls:
            return False
        if user32.GetWindowLongW(h, -16) & ES_PASSWORD:
            return True
        res = ctypes.c_size_t(0)
        user32.SendMessageTimeoutW.argtypes = [wintypes.HWND, wintypes.UINT, wintypes.WPARAM, wintypes.LPARAM,
                                               wintypes.UINT, wintypes.UINT, ctypes.POINTER(ctypes.c_size_t)]
        ok = user32.SendMessageTimeoutW(h, EM_GETPASSWORDCHAR, 0, 0, 0x0002, 100, ctypes.byref(res))  # SMTO_ABORTIFHUNG
        return bool(ok and res.value)
    except Exception:  # noqa: BLE001
        return False
