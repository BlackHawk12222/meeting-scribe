"""CI helper: summarize a Windows App Certification Kit report (appcert.exe -reportoutputpath XML)."""
import sys
import xml.etree.ElementTree as ET
from pathlib import Path


def text(el, name):
    for c in el:
        if c.tag.upper() == name:
            return (c.text or "").strip()
    return el.attrib.get(name, el.attrib.get(name.lower(), ""))


def main() -> int:
    src, out = Path(sys.argv[1]), Path(sys.argv[2])
    root = ET.parse(src).getroot()
    overall = root.attrib.get("OVERALL_RESULT", "?")
    lines = [f"# WACK (Windows App Certification Kit) on the runner: overall {overall}", "",
             "| Test | Result | Details |", "|---|---|---|"]
    for t in root.iter():
        if t.tag.upper() != "TEST":
            continue
        name = t.attrib.get("NAME") or t.attrib.get("Name") or text(t, "NAME") or "?"
        res = text(t, "RESULT") or t.attrib.get("RESULT", "?")
        msgs = [(m.text or "").strip() for m in t.iter() if m.tag.upper() in ("MESSAGE", "MESSAGES") and (m.text or "").strip()]
        detail = " / ".join(msgs)[:600].replace("|", "\\|").replace("\n", " ")
        lines.append(f"| {name} | {res} | {detail} |")
    out.write_text("\n".join(lines) + "\n", encoding="utf-8")
    print("\n".join(lines))
    return 0


if __name__ == "__main__":
    sys.exit(main())
