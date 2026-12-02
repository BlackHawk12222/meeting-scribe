"""CI gate: Scribe must never ask for administrator rights.

Fails (exit 1) if
  - any .exe in the build (or the installer) has a manifest asking for more than asInvoker
    (requireAdministrator / highestAvailable), uiAccess=true or autoElevate, or has no manifest;
  - the Inno Setup script asks for admin: PrivilegesRequired other than "lowest", an override that
    lets the user pick admin mode, a Program Files / common folder, HKLM keys, services or firewall
    changes;
  - the app's Python code uses HKEY_LOCAL_MACHINE, the "runas" verb, or similar.

    python tests/check_no_admin.py --dist dist/Scribe [--setup Scribe-Windows-Setup.exe] --iss packaging/Scribe.iss --src scribe
"""
from __future__ import annotations

import argparse
import re
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

ALLOWED_LEVEL = "asInvoker"


def manifest_of(path: Path) -> str | None:
    import pefile

    pe = pefile.PE(str(path), fast_load=True)
    pe.parse_data_directories(directories=[pefile.DIRECTORY_ENTRY["IMAGE_DIRECTORY_ENTRY_RESOURCE"]])
    if not hasattr(pe, "DIRECTORY_ENTRY_RESOURCE"):
        return None
    for t in pe.DIRECTORY_ENTRY_RESOURCE.entries:
        if t.id == pefile.RESOURCE_TYPE["RT_MANIFEST"]:
            for name in t.directory.entries:
                for lang in name.directory.entries:
                    d = lang.data.struct
                    return pe.get_memory_mapped_image()[d.OffsetToData:d.OffsetToData + d.Size].decode("utf-8", "replace")
    return None


def check_manifest(path: Path, problems: list[str], report: list[str]) -> None:
    m = manifest_of(path)
    if m is None:
        problems.append(f"{path.name}: no manifest (Windows may guess it needs admin)")
        return
    try:
        root = ET.fromstring(m.strip().lstrip("\ufeff"))
    except ET.ParseError as e:
        problems.append(f"{path.name}: manifest does not parse ({e})")
        return
    levels = [el.attrib for el in root.iter() if el.tag.endswith("requestedExecutionLevel")]
    if not levels:
        problems.append(f"{path.name}: manifest has no requestedExecutionLevel")
        return
    for at in levels:
        lvl, ui = at.get("level"), at.get("uiAccess", "false").lower()
        report.append(f"{path.name}: requestedExecutionLevel={lvl} uiAccess={ui}")
        if lvl != ALLOWED_LEVEL:
            problems.append(f"{path.name}: requestedExecutionLevel is {lvl}, must be {ALLOWED_LEVEL}")
        if ui != "false":
            problems.append(f"{path.name}: uiAccess={ui}")
    if re.search(r"autoElevate\s*>\s*true", m, re.I):
        problems.append(f"{path.name}: autoElevate=true")


ISS_FORBIDDEN = [
    (r"(?im)^\s*PrivilegesRequiredOverridesAllowed\s*=", "PrivilegesRequiredOverridesAllowed lets the installer switch to admin mode"),
    (r"(?i)\{(pf|pf32|pf64|commonpf|commonpf32|commonpf64|autopf|commonappdata|commonprograms|commonstartup|commondesktop|sys|syswow64|win)\}", "uses a machine-wide folder"),
    (r"(?im)^\s*Root\s*:\s*(HKLM|HKLM32|HKLM64|HKA|HKA32|HKA64|HKCR|HKU|HKCC)\b", "writes a machine-wide registry key"),
    (r"(?i)\bsc(\.exe)?\s+(create|config)\b|New-Service|InstallService", "installs a service"),
    (r"(?i)netsh\s+advfirewall|New-NetFirewallRule", "changes the firewall"),
    (r"(?i)\brunas\b|\bverb\s*:\s*runas", "asks to run elevated"),
    (r"(?i)Flags\s*:.*\b(runascurrentuser|regserver|sharedfile)\b", "uses an admin-only flag"),
]


def check_iss(path: Path, problems: list[str], report: list[str]) -> None:
    text = path.read_text(encoding="utf-8")
    code = "\n".join(l for l in text.splitlines() if not l.lstrip().startswith(";"))
    m = re.search(r"(?im)^\s*PrivilegesRequired\s*=\s*(\S+)", code)
    report.append(f"{path.name}: PrivilegesRequired={m.group(1) if m else '(missing)'}")
    if not m or m.group(1).lower() != "lowest":
        problems.append(f"{path.name}: PrivilegesRequired must be lowest")
    d = re.search(r"(?im)^\s*DefaultDirName\s*=\s*(.+)$", code)
    report.append(f"{path.name}: DefaultDirName={d.group(1).strip() if d else '(missing)'}")
    if not d or not re.match(r"(?i)\{(userpf|localappdata)\}", d.group(1).strip()):
        problems.append(f"{path.name}: DefaultDirName must be under {{userpf}} (%LOCALAPPDATA%\\Programs)")
    for rx, why in ISS_FORBIDDEN:
        mm = re.search(rx, code)
        if mm:
            problems.append(f"{path.name}: {why} ({mm.group(0).strip()})")


SRC_FORBIDDEN = [
    (r"HKEY_LOCAL_MACHINE|HKEY_CLASSES_ROOT|HKEY_USERS", "machine-wide registry"),
    (r"[\"']runas[\"']", "the runas verb (UAC prompt)"),
    (r"ShellExecute(Ex)?W?\s*\(", "ShellExecute (could elevate)"),
    (r"requireAdministrator|highestAvailable", "an elevation request"),
    (r"CreateService|OpenSCManager", "a Windows service"),
    (r"advfirewall|NetFirewall", "firewall changes"),
]


def check_src(folder: Path, problems: list[str], report: list[str]) -> None:
    n = 0
    for f in folder.rglob("*.py"):
        n += 1
        for i, line in enumerate(f.read_text(encoding="utf-8").splitlines(), 1):
            s = line.split("#", 1)[0]
            for rx, why in SRC_FORBIDDEN:
                if re.search(rx, s):
                    problems.append(f"{f.name}:{i}: {why}: {line.strip()}")
    report.append(f"source: scanned {n} Python files")


def main() -> int:
    p = argparse.ArgumentParser()
    p.add_argument("--dist", help="PyInstaller output folder (every .exe inside is checked)")
    p.add_argument("--setup", help="installer exe")
    p.add_argument("--iss", help="Inno Setup script")
    p.add_argument("--src", help="app source folder")
    a = p.parse_args()
    problems: list[str] = []
    report: list[str] = []
    if a.dist:
        exes = sorted(Path(a.dist).rglob("*.exe"))
        if not exes:
            problems.append(f"no .exe found in {a.dist}")
        for e in exes:
            check_manifest(e, problems, report)
    if a.setup:
        if Path(a.setup).exists():
            check_manifest(Path(a.setup), problems, report)
        else:
            report.append(f"{a.setup}: not built, skipped")
    if a.iss:
        check_iss(Path(a.iss), problems, report)
    if a.src:
        check_src(Path(a.src), problems, report)
    for r in report:
        print("  " + r)
    if problems:
        print("NO-ADMIN CHECK FAILED:")
        for pr in problems:
            print("  - " + pr)
        return 1
    print("NO-ADMIN CHECK PASSED")
    return 0


if __name__ == "__main__":
    sys.exit(main())
