"""CI helper: take one block (INSTALL / UPDATE / UNINSTALL) from install/terminal-install.txt, byte for
byte, and print a PowerShell -EncodedCommand that runs it the way a paste would (plus output capture).

    python tests/paste_block.py install/terminal-install.txt INSTALL --log C:\\x\\install.log [--clm]

--clm first switches the session to Constrained Language Mode (what App Control policies can impose),
to prove the block still works there. The block text itself is not changed.
"""
import argparse
import base64
import sys
from pathlib import Path


def block(text: str, name: str) -> str:
    start, end = f"==== {name} ====", f"==== END {name} ===="
    body = text.split(start, 1)[1].split(end, 1)[0].strip("\r\n")
    if not body.startswith("& {") or not body.rstrip().endswith("}"):
        raise SystemExit(f"{name} block is not a single & {{ ... }} block")
    return body


def main() -> int:
    p = argparse.ArgumentParser()
    p.add_argument("file")
    p.add_argument("name")
    p.add_argument("--log", required=True)
    p.add_argument("--clm", action="store_true")
    a = p.parse_args()
    body = block(Path(a.file).read_text(encoding="utf-8"), a.name)
    log = a.log.replace("'", "''")
    pre = "$ExecutionContext.SessionState.LanguageMode = 'ConstrainedLanguage'\n" if a.clm else ""
    # No $ErrorActionPreference here: a fresh PowerShell window has the default (Continue).
    cmd = (pre +
           "\"language mode: $($ExecutionContext.SessionState.LanguageMode)\" | Out-File -FilePath '" + log + "' -Encoding utf8\n"
           "try {\n" + body + " *>&1 | Out-File -FilePath '" + log + "' -Append -Encoding utf8\n"
           "exit 0\n} catch {\n\"FAILED: $_\" | Out-File -FilePath '" + log + "' -Append -Encoding utf8\nexit 1\n}\n")
    enc = base64.b64encode(cmd.encode("utf-16-le")).decode("ascii")
    if len(enc) > 30000:
        raise SystemExit("encoded command too long")
    sys.stdout.write(enc)
    return 0


if __name__ == "__main__":
    sys.exit(main())
