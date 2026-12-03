"""Microphone capture with sounddevice (PortAudio, shared mode, no admin), plus the mic picker."""

from __future__ import annotations

import logging
import threading
import time

import numpy as np

log = logging.getLogger("scribe")


def _preferred_hostapi() -> int | None:
    import sounddevice as sd

    try:
        apis = sd.query_hostapis()
    except Exception:  # noqa: BLE001
        return None
    for want in ("Windows WASAPI", "MME"):
        for i, a in enumerate(apis):
            if a.get("name") == want:
                return i
    return None


def list_microphones() -> list[str]:
    """Input device names (one host API, so each mic shows once)."""
    try:
        import sounddevice as sd

        api = _preferred_hostapi()
        names = []
        for d in sd.query_devices():
            if d.get("max_input_channels", 0) > 0 and (api is None or d.get("hostapi") == api):
                if d["name"] not in names:
                    names.append(d["name"])
        return names
    except Exception:  # noqa: BLE001
        log.exception("could not list microphones")
        return []


def _device_index(name: str) -> int | None:
    if not name:
        return None
    import sounddevice as sd

    api = _preferred_hostapi()
    for i, d in enumerate(sd.query_devices()):
        if d.get("max_input_channels", 0) > 0 and d["name"] == name and (api is None or d.get("hostapi") == api):
            return i
    return None


class Recorder:
    def __init__(self, device_name: str = ""):
        self.device_name = device_name
        self._chunks: list[np.ndarray] = []
        self._lock = threading.Lock()
        self._stream = None
        self.sample_rate = 16000
        self.level = 0.0  # last chunk loudness 0..1, for the capsule
        self.started_at = 0.0
        self.used_device = ""

    def start(self) -> None:
        import sounddevice as sd

        with self._lock:
            self._chunks = []
        idx = None
        try:
            idx = _device_index(self.device_name)
        except Exception:  # noqa: BLE001
            idx = None
        if self.device_name and idx is None:
            log.warning("microphone %r not found; using the default one", self.device_name)
        # The device's own rate; the transcriber resamples to 16 kHz (scribe.engine.resample).
        self._stream = sd.InputStream(device=idx, channels=1, dtype="float32", callback=self._callback, blocksize=0)
        self.sample_rate = int(self._stream.samplerate)
        self._stream.start()
        self.started_at = time.monotonic()
        try:
            self.used_device = sd.query_devices(idx if idx is not None else sd.default.device[0])["name"]
        except Exception:  # noqa: BLE001
            self.used_device = ""
        log.info("Recording at %d Hz from %s", self.sample_rate, self.used_device or "default microphone")

    def _callback(self, indata, frames, time_info, status) -> None:  # PortAudio thread
        mono = indata[:, 0].copy()
        with self._lock:
            self._chunks.append(mono)
        self.level = float(min(1.0, np.sqrt(np.mean(mono * mono)) * 8)) if mono.size else 0.0

    def stop(self) -> np.ndarray:
        s, self._stream = self._stream, None
        if s is not None:
            try:
                s.stop()
            finally:
                s.close()
        with self._lock:
            audio = np.concatenate(self._chunks) if self._chunks else np.zeros(0, np.float32)
            self._chunks = []
        self.level = 0.0
        return audio

    @property
    def active(self) -> bool:
        return self._stream is not None


class FileRecorder(Recorder):
    """Plays a wav file as if it were the microphone (self-tests and the smoke test)."""

    def __init__(self, wav_path: str):
        super().__init__("")
        from .model import read_wav

        self._audio, self.sample_rate = read_wav(wav_path)
        self._active = False

    def start(self) -> None:
        self._active = True
        self.started_at = time.monotonic()
        self.used_device = "test file"

    def stop(self) -> np.ndarray:
        self._active = False
        return self._audio.copy()

    @property
    def active(self) -> bool:
        return self._active
