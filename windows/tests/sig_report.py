"""CI helper: turn the Get-AuthenticodeSignature JSON (every .exe/.dll/.pyd of a from-source install)
into a Markdown table: which native files are signed, by whom, and which are not.

    python tests/sig_report.py sig.json OUT.md --root VENV=C:\\...\\venv --root PYTHON=C:\\...\\Python312
"""
import argparse
import json
import re
import sys
from collections import Counter, defaultdict
from pathlib import Path


def cn(subject: str) -> str:
    m = re.search(r"(?:^|,\s*)CN=(\"[^\"]+\"|[^,]+)", subject or "")
    return m.group(1).strip('"') if m else (subject or "")


def main() -> int:
    p = argparse.ArgumentParser()
    p.add_argument("json")
    p.add_argument("out")
    p.add_argument("--root", action="append", default=[], help="LABEL=PATH")
    p.add_argument("--title", default="Authenticode signatures of a from-source Scribe install")
    p.add_argument("--note", default="")
    a = p.parse_args()
    rows = json.loads(Path(a.json).read_text(encoding="utf-8-sig"))
    if isinstance(rows, dict):
        rows = [rows]
    roots = [(lab, path.rstrip("\\/").lower()) for lab, path in (r.split("=", 1) for r in a.root)]

    def short(path: str) -> str:
        low = path.lower()
        for lab, rp in roots:
            if low.startswith(rp):
                return lab + path[len(rp):]
        return path

    def package(rel: str) -> str:
        parts = re.split(r"[\\/]", rel)
        low = [x.lower() for x in parts]
        if "site-packages" in low:
            i = low.index("site-packages")
            return parts[i + 1] if i + 1 < len(parts) else "site-packages"
        return "/".join(parts[:2]) if len(parts) > 2 else parts[0]

    for r in rows:
        r["rel"] = short(r["path"])
        r["pkg"] = package(r["rel"])
        r["signed"] = r.get("status") == "Valid"
        r["who"] = cn(r.get("signer", "")) if r["signed"] else ""
    total = len(rows)
    signed = sum(r["signed"] for r in rows)
    by_signer = Counter(r["who"] for r in rows if r["signed"])
    by_pkg = defaultdict(lambda: [0, 0])
    for r in rows:
        by_pkg[r["pkg"]][0 if r["signed"] else 1] += 1
    L = [f"# {a.title}", ""]
    if a.note:
        L += [a.note, ""]
    L += [f"**{signed} of {total}** native files (.exe/.dll/.pyd) have a valid Authenticode signature; "
          f"**{total - signed} do not**.", "",
          "Status is what `Get-AuthenticodeSignature` said on the runner (`Valid` = signed and trusted there; "
          "`NotSigned` = no signature). Smart App Control was NOT tested: the runner can't run it, so this only "
          "lists which files could be checked against signatures; whether SAC blocks an unsigned file also depends "
          "on Microsoft's cloud reputation for that exact file, which we can't see.", "",
          "## Signers", "", "| Signer | Files |", "|---|---|"]
    L += [f"| {w} | {n} |" for w, n in by_signer.most_common()]
    L += ["", "## By package", "", "| Package / folder | Signed | Unsigned |", "|---|---|---|"]
    L += [f"| {k} | {v[0]} | {v[1]} |" for k, v in sorted(by_pkg.items(), key=lambda kv: (-kv[1][1], kv[0]))]
    L += ["", "## Unsigned files (could be blocked by SAC)", "", "| File | Status | Bytes |", "|---|---|---|"]
    L += [f"| `{r['rel']}` | {r.get('status')} | {r.get('bytes', '')} |"
          for r in sorted(rows, key=lambda r: r["rel"].lower()) if not r["signed"]]
    L += ["", "## Signed files", "", "| File | Signer |", "|---|---|"]
    L += [f"| `{r['rel']}` | {r['who']} |" for r in sorted(rows, key=lambda r: r["rel"].lower()) if r["signed"]]
    Path(a.out).write_text("\n".join(L) + "\n", encoding="utf-8")
    print(f"{signed}/{total} signed")
    for w, n in by_signer.most_common():
        print(f"  {n:4d}  {w}")
    print("unsigned by package:", {k: v[1] for k, v in by_pkg.items() if v[1]})
    return 0


if __name__ == "__main__":
    sys.exit(main())
