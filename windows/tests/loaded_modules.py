"""CI helper (Windows): load everything Scribe loads at runtime, then list the native files
(.dll/.pyd/.exe) mapped into this process, so CI can check their signatures.

    python tests/loaded_modules.py OUT.json --models DIR --speaker-models DIR --wav FILE

Loads: the speech engine (onnxruntime) with the Parakeet model and one transcription, the speaker
models with one diarization, sounddevice/PortAudio, soundcard, pynput, PySide6 widgets, and the app
modules. Writes {"modules": [paths...], "sherpa_loaded": bool, "transcript": str}.
"""
from __future__ import annotations

import ctypes
import json
import os
import sys
from ctypes import wintypes
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))


def loaded_modules() -> list[str]:
    psapi = ctypes.WinDLL("psapi", use_last_error=True)
    k32 = ctypes.WinDLL("kernel32", use_last_error=True)
    k32.GetCurrentProcess.restype = wintypes.HANDLE
    h = k32.GetCurrentProcess()
    arr = (wintypes.HMODULE * 4096)()
    needed = wintypes.DWORD()
    psapi.EnumProcessModules.argtypes = [wintypes.HANDLE, ctypes.c_void_p, wintypes.DWORD, ctypes.POINTER(wintypes.DWORD)]
    if not psapi.EnumProcessModules(h, arr, ctypes.sizeof(arr), ctypes.byref(needed)):
        raise OSError(ctypes.get_last_error())
    n = needed.value // ctypes.sizeof(wintypes.HMODULE)
    psapi.GetModuleFileNameExW.argtypes = [wintypes.HANDLE, wintypes.HMODULE, wintypes.LPWSTR, wintypes.DWORD]
    out = []
    for i in range(min(n, 4096)):
        buf = ctypes.create_unicode_buffer(1024)
        if psapi.GetModuleFileNameExW(h, arr[i], buf, 1024):
            out.append(buf.value)
    return sorted(set(out), key=str.lower)


def main() -> int:
    import argparse

    p = argparse.ArgumentParser()
    p.add_argument("out")
    p.add_argument("--models", required=True)
    p.add_argument("--speaker-models", required=True)
    p.add_argument("--wav", required=True)
    a = p.parse_args()
    os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")

    import numpy as np
    from PySide6.QtWidgets import QApplication

    _app = QApplication.instance() or QApplication(["loaded-modules"])
    import pynput.keyboard  # noqa: F401
    import sounddevice  # noqa: F401
    import soundcard  # noqa: F401
    import scribe.app  # noqa: F401
    import scribe.ui.main_window  # noqa: F401
    from scribe import meetings
    from scribe.model import Transcriber, model_path, read_wav

    tr = Transcriber(model_path(Path(a.models)), 2)
    audio, sr = read_wav(Path(a.wav))
    text = tr.transcribe(audio, sr)
    seg = meetings.Diarizer(Path(a.speaker_models), 2).run(np.asarray(audio[: sr * 20], dtype=np.float32))
    mods = loaded_modules()
    res = {"modules": mods, "sherpa_loaded": any("sherpa" in m.lower() for m in mods),
           "transcript": text, "segments": len(seg), "python": sys.version}
    Path(a.out).write_text(json.dumps(res, indent=1), encoding="utf-8")
    print(f"{len(mods)} modules loaded; sherpa loaded: {res['sherpa_loaded']}; transcript: {text[:80]!r}")
    return 0 if text and not res["sherpa_loaded"] else 1


if __name__ == "__main__":
    sys.exit(main())
