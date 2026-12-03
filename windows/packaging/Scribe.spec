# PyInstaller spec for Scribe for Windows (one-folder build, windowed, asInvoker manifest).
# Run from the windows\ folder:  pyinstaller --noconfirm --clean packaging\Scribe.spec
import os
from PyInstaller.utils.hooks import collect_all, collect_dynamic_libs, collect_submodules

here = os.path.abspath(os.path.join(SPECPATH, ".."))
datas, binaries, hidden = [], [], []
# ONNX Runtime (Microsoft's PyPI wheel): only its runtime DLLs and the capi package; its tools,
# transformers helpers and their protobuf/sympy imports are not needed.
binaries += collect_dynamic_libs("onnxruntime")
hidden += ["onnxruntime", "onnxruntime.capi", "onnxruntime.capi._pybind_state",
           "onnxruntime.capi.onnxruntime_pybind11_state", "onnxruntime.capi.onnxruntime_inference_collection"]
hidden += collect_submodules("pynput") + collect_submodules("soundcard")
hidden += ["pynput.keyboard._win32", "pynput.mouse._win32", "soundcard.mediafoundation"]
d, b, h = collect_all("soundcard")
datas += d
datas += [
    (os.path.join(here, "scribe", "data"), os.path.join("scribe", "data")),
    (os.path.join(here, "licenses"), "licenses"),
    (os.path.join(here, "brand"), "brand"),
    (os.path.join(here, "packaging", "Scribe.ico"), "."),
    (os.path.join(here, "NOTICE.txt"), "."),
]
spk = os.path.join(here, "speaker-models")
if os.path.isdir(spk):
    datas += [(spk, "speaker-models")]

excludes = ["tkinter", "PySide6.QtWebEngineCore", "PySide6.QtWebEngineWidgets", "PySide6.QtQml", "PySide6.QtQuick",
            "PySide6.Qt3DCore", "PySide6.QtMultimedia", "PySide6.QtNetwork", "PySide6.QtOpenGL", "PySide6.QtSql",
            "PySide6.QtCharts", "PySide6.QtDataVisualization", "PIL", "matplotlib", "scipy", "pytest",
            "sympy", "google.protobuf", "flatbuffers", "onnxruntime.tools", "onnxruntime.transformers",
            "onnxruntime.quantization", "sherpa_onnx"]

a = Analysis(
    [os.path.join(here, "run_scribe.py")],
    pathex=[here],
    binaries=binaries,
    datas=datas,
    hiddenimports=hidden,
    excludes=excludes,
    noarchive=False,
)
pyz = PYZ(a.pure)
exe = EXE(
    pyz,
    a.scripts,
    [],
    exclude_binaries=True,
    name="Scribe",
    console=False,
    icon=os.path.join(here, "packaging", "Scribe.ico"),
    version=os.path.join(here, "packaging", "version_info.txt"),
    manifest=os.path.join(here, "packaging", "Scribe.manifest"),
    uac_admin=False,
    uac_uiaccess=False,
    upx=False,
)
coll = COLLECT(exe, a.binaries, a.datas, strip=False, upx=False, name="Scribe")
