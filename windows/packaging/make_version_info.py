"""Writes packaging/version_info.txt (the exe's Windows version resource) from scribe.__version__."""
import re
import sys
from pathlib import Path

here = Path(__file__).resolve().parent
sys.path.insert(0, str(here.parent))
init = (here.parent / "scribe" / "__init__.py").read_text(encoding="utf-8")
ver = re.search(r'__version__ = "([^"]+)"', init).group(1)
nums = [int(x) for x in re.findall(r"\d+", ver)[:3]] + [0, 0, 0]
t = tuple(nums[:3] + [0])
(here / "version_info.txt").write_text(f"""VSVersionInfo(
  ffi=FixedFileInfo(filevers={t}, prodvers={t}, mask=0x3f, flags=0x0, OS=0x40004, fileType=0x1,
                    subtype=0x0, date=(0, 0)),
  kids=[
    StringFileInfo([StringTable('040904B0', [
      StringStruct('CompanyName', 'Scribe'),
      StringStruct('FileDescription', 'Scribe for Windows (preview)'),
      StringStruct('FileVersion', '{ver}'),
      StringStruct('InternalName', 'Scribe'),
      StringStruct('OriginalFilename', 'Scribe.exe'),
      StringStruct('ProductName', 'Scribe'),
      StringStruct('ProductVersion', '{ver}')])]),
    VarFileInfo([VarStruct('Translation', [1033, 1200])])
  ]
)
""", encoding="utf-8")
print("version", ver)
