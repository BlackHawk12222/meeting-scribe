"""Run a program as a NON-admin version of the current user (CI runners are elevated admins).

Uses the Windows Safer API (the same thing `runas /trustlevel:0x20000` does): a "normal user"
token in which the Administrators group is deny-only and admin privileges are removed, with the
integrity level set to Medium, like a standard user's process. A program whose manifest asks for
admin rights fails to start this way (ERROR_ELEVATION_REQUIRED, 740), so this also proves there is
no UAC prompt.

    python tests/run_limited.py [--timeout S] -- program.exe arg1 arg2 ...
Exits with the program's exit code (or 740 / 1 if it could not be started).
"""
from __future__ import annotations

import argparse
import ctypes
import math
import subprocess
import sys
import time
from ctypes import wintypes

SAFER_SCOPEID_USER = 2
SAFER_LEVELID_NORMALUSER = 0x20000
SAFER_LEVEL_OPEN = 1
TokenIntegrityLevel = 25
SE_GROUP_INTEGRITY = 0x20
CREATE_UNICODE_ENVIRONMENT = 0x400
WAIT_TIMEOUT = 0x102

advapi32 = ctypes.WinDLL("advapi32", use_last_error=True)
kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)


class SID_AND_ATTRIBUTES(ctypes.Structure):
    _fields_ = [("Sid", ctypes.c_void_p), ("Attributes", wintypes.DWORD)]


class TOKEN_MANDATORY_LABEL(ctypes.Structure):
    _fields_ = [("Label", SID_AND_ATTRIBUTES)]


class STARTUPINFO(ctypes.Structure):
    _fields_ = [("cb", wintypes.DWORD), ("lpReserved", wintypes.LPWSTR), ("lpDesktop", wintypes.LPWSTR),
                ("lpTitle", wintypes.LPWSTR), ("dwX", wintypes.DWORD), ("dwY", wintypes.DWORD),
                ("dwXSize", wintypes.DWORD), ("dwYSize", wintypes.DWORD), ("dwXCountChars", wintypes.DWORD),
                ("dwYCountChars", wintypes.DWORD), ("dwFillAttribute", wintypes.DWORD), ("dwFlags", wintypes.DWORD),
                ("wShowWindow", wintypes.WORD), ("cbReserved2", wintypes.WORD), ("lpReserved2", ctypes.c_void_p),
                ("hStdInput", wintypes.HANDLE), ("hStdOutput", wintypes.HANDLE), ("hStdError", wintypes.HANDLE)]


class PROCESS_INFORMATION(ctypes.Structure):
    _fields_ = [("hProcess", wintypes.HANDLE), ("hThread", wintypes.HANDLE), ("dwProcessId", wintypes.DWORD),
                ("dwThreadId", wintypes.DWORD)]


def limited_token():
    level = wintypes.HANDLE()
    if not advapi32.SaferCreateLevel(SAFER_SCOPEID_USER, SAFER_LEVELID_NORMALUSER, SAFER_LEVEL_OPEN,
                                     ctypes.byref(level), None):
        raise OSError(ctypes.get_last_error(), "SaferCreateLevel")
    tok = wintypes.HANDLE()
    if not advapi32.SaferComputeTokenFromLevel(level, None, ctypes.byref(tok), 0, None):
        raise OSError(ctypes.get_last_error(), "SaferComputeTokenFromLevel")
    advapi32.SaferCloseLevel(level)
    sid = ctypes.c_void_p()
    if not advapi32.ConvertStringSidToSidW("S-1-16-8192", ctypes.byref(sid)):  # Medium integrity
        raise OSError(ctypes.get_last_error(), "ConvertStringSidToSidW")
    tml = TOKEN_MANDATORY_LABEL(SID_AND_ATTRIBUTES(sid, SE_GROUP_INTEGRITY))
    size = ctypes.sizeof(tml) + advapi32.GetLengthSid(sid)
    if not advapi32.SetTokenInformation(tok, TokenIntegrityLevel, ctypes.byref(tml), size):
        raise OSError(ctypes.get_last_error(), "SetTokenInformation")
    return tok


def run(argv: list[str], timeout: float) -> int:
    advapi32.SaferCreateLevel.argtypes = [wintypes.DWORD, wintypes.DWORD, wintypes.DWORD,
                                          ctypes.POINTER(wintypes.HANDLE), ctypes.c_void_p]
    advapi32.SaferComputeTokenFromLevel.argtypes = [wintypes.HANDLE, wintypes.HANDLE, ctypes.POINTER(wintypes.HANDLE),
                                                    wintypes.DWORD, ctypes.c_void_p]
    advapi32.ConvertStringSidToSidW.argtypes = [wintypes.LPCWSTR, ctypes.POINTER(ctypes.c_void_p)]
    advapi32.GetLengthSid.argtypes = [ctypes.c_void_p]
    advapi32.SetTokenInformation.argtypes = [wintypes.HANDLE, ctypes.c_int, ctypes.c_void_p, wintypes.DWORD]
    advapi32.CreateProcessAsUserW.argtypes = [wintypes.HANDLE, wintypes.LPCWSTR, wintypes.LPWSTR, ctypes.c_void_p,
                                              ctypes.c_void_p, wintypes.BOOL, wintypes.DWORD, ctypes.c_void_p,
                                              wintypes.LPCWSTR, ctypes.POINTER(STARTUPINFO),
                                              ctypes.POINTER(PROCESS_INFORMATION)]
    advapi32.CreateProcessWithTokenW.argtypes = [wintypes.HANDLE, wintypes.DWORD, wintypes.LPCWSTR, wintypes.LPWSTR,
                                                 wintypes.DWORD, ctypes.c_void_p, wintypes.LPCWSTR,
                                                 ctypes.POINTER(STARTUPINFO), ctypes.POINTER(PROCESS_INFORMATION)]
    kernel32.WaitForSingleObject.argtypes = [wintypes.HANDLE, wintypes.DWORD]
    kernel32.WaitForSingleObject.restype = wintypes.DWORD
    kernel32.TerminateProcess.argtypes = [wintypes.HANDLE, wintypes.UINT]
    kernel32.TerminateProcess.restype = wintypes.BOOL
    kernel32.GetExitCodeProcess.argtypes = [wintypes.HANDLE, ctypes.POINTER(wintypes.DWORD)]
    kernel32.GetExitCodeProcess.restype = wintypes.BOOL
    kernel32.CloseHandle.argtypes = [wintypes.HANDLE]
    kernel32.CloseHandle.restype = wintypes.BOOL
    tok = limited_token()
    cmd = subprocess.list2cmdline(argv)
    si = STARTUPINFO()
    si.cb = ctypes.sizeof(si)
    si.lpDesktop = "winsta0\\default"
    pi = PROCESS_INFORMATION()
    buf = ctypes.create_unicode_buffer(cmd)
    ok = advapi32.CreateProcessAsUserW(tok, None, buf, None, None, False, CREATE_UNICODE_ENVIRONMENT, None, None,
                                       ctypes.byref(si), ctypes.byref(pi))
    how = "CreateProcessAsUserW"
    if not ok:
        err = ctypes.get_last_error()
        print(f"CreateProcessAsUserW failed ({err}); trying CreateProcessWithTokenW", flush=True)
        if err == 740:
            print("ERROR_ELEVATION_REQUIRED: the program asks for admin rights", flush=True)
            return 740
        buf = ctypes.create_unicode_buffer(cmd)
        ok = advapi32.CreateProcessWithTokenW(tok, 0, None, buf, CREATE_UNICODE_ENVIRONMENT, None, None,
                                              ctypes.byref(si), ctypes.byref(pi))
        how = "CreateProcessWithTokenW"
        if not ok:
            err = ctypes.get_last_error()
            print(f"could not start the program as a limited user (error {err})", flush=True)
            return 740 if err == 740 else 1
    print(f"started pid {pi.dwProcessId} as a limited (non-admin, medium integrity) user via {how}", flush=True)
    t0 = time.monotonic()
    try:
        r = kernel32.WaitForSingleObject(pi.hProcess, max(1, int(timeout * 1000)))
        if r == WAIT_TIMEOUT:
            print(f"timeout after {timeout}s; killing", flush=True)
            if not kernel32.TerminateProcess(pi.hProcess, 124):
                print(f"TerminateProcess failed: {ctypes.get_last_error()}", flush=True)
            else:
                kernel32.WaitForSingleObject(pi.hProcess, 5000)
            return 124
        if r != 0:
            print(f"WaitForSingleObject failed: {ctypes.get_last_error()}", flush=True)
            return 1
        code = wintypes.DWORD()
        if not kernel32.GetExitCodeProcess(pi.hProcess, ctypes.byref(code)):
            print(f"GetExitCodeProcess failed: {ctypes.get_last_error()}", flush=True)
            return 1
        print(f"exit code {code.value} after {time.monotonic() - t0:.1f}s", flush=True)
        return int(code.value)
    finally:
        kernel32.CloseHandle(pi.hProcess)
        kernel32.CloseHandle(pi.hThread)



def main() -> int:
    p = argparse.ArgumentParser()
    p.add_argument("--timeout", type=float, default=600)
    p.add_argument("--normal", action="store_true", help="run normally (as the CI admin) and wait; for comparison")
    p.add_argument("cmd", nargs=argparse.REMAINDER)
    a = p.parse_args()
    cmd = a.cmd[1:] if a.cmd and a.cmd[0] == "--" else a.cmd
    if not cmd:
        p.error("no program given")
    if not math.isfinite(a.timeout) or not 0 < a.timeout <= 86400:
        p.error("--timeout must be finite and between 0 and 86400 seconds")
    if a.normal:
        try:
            code = subprocess.call(cmd, timeout=a.timeout)
        except subprocess.TimeoutExpired:
            print(f"timeout after {a.timeout}s; killed", flush=True)
            return 124
        print(f"exit code {code}", flush=True)
        return code
    return run(cmd, a.timeout)


if __name__ == "__main__":
    sys.exit(main())
