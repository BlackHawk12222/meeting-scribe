"""Positive control for the limited-user tests: try two things only an administrator can do.

    1. create a key under HKEY_LOCAL_MACHINE\\SOFTWARE
    2. create a folder in C:\\Program Files
Run normally on the (elevated) CI runner both succeed (and are cleaned up); run through
tests/run_limited.py both must be refused. That shows the limited token really lacks admin rights,
so everything else that works in that token (Scribe's privcheck, smoke run, install) needs none.
This file lives in tests/, not in the app: Scribe itself never touches either place.
"""
import json
import os
import sys
import winreg

res = {}
try:
    k = winreg.CreateKeyEx(winreg.HKEY_LOCAL_MACHINE, r"SOFTWARE\ScribeAdminProbe", 0, winreg.KEY_WRITE)
    winreg.CloseKey(k)
    winreg.DeleteKey(winreg.HKEY_LOCAL_MACHINE, r"SOFTWARE\ScribeAdminProbe")
    res["hklm_write"] = "allowed"
except OSError as e:
    res["hklm_write"] = f"denied ({e.winerror})"
pf = os.path.join(os.environ.get("ProgramFiles", r"C:\Program Files"), "ScribeAdminProbe")
try:
    os.mkdir(pf)
    os.rmdir(pf)
    res["program_files_write"] = "allowed"
except OSError as e:
    res["program_files_write"] = f"denied ({getattr(e, 'winerror', e.errno)})"
out = sys.argv[1] if len(sys.argv) > 1 else None
text = json.dumps(res)
print(text)
if out:
    open(out, "w", encoding="utf-8").write(text)
