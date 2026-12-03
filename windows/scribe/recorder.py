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


def is_bluetooth(name: str) -> bool:
    n = (name or "").lower()
    return any(k in n for k in ("bluetooth", "hands-free", "handsfree", "headset (", "airpods", "bt "))


class Recorder:
    """The dictation microphone. Mac 0.8.7 MicCapture behavior:
    * linger: after a take the mic keeps running LINGER seconds (not a Bluetooth mic), so a quick next press
      starts warm (no device start delay) and gets PREROLL seconds of audio from just before the press;
    * otherwise the stream opens at the press and closes after the take."""

    LINGER = 1.5
    PREROLL = 0.4

    def __init__(self, device_name: str = ""):
        self.device_name = device_name
        self._chunks: list[np.ndarray] = []
        self._ring: list[np.ndarray] = []
        self._ring_n = 0
        self._lock = threading.Lock()
        self._stream = None
        self._stream_device = None
        self._taking = False
        self._linger_gen = 0
        self.sample_rate = 16000
        self.level = 0.0  # last chunk loudness 0..1, for the capsule
        self.started_at = 0.0
        self.used_device = ""
        self.warm = False
        self.preroll_ms = 0

    def _open(self) -> None:
        import sounddevice as sd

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
        self._stream_device = self.device_name
        try:
            self.used_device = sd.query_devices(idx if idx is not None else sd.default.device[0])["name"]
        except Exception:  # noqa: BLE001
            self.used_device = ""

    def _close(self) -> None:
        s, self._stream = self._stream, None
        if s is not None:
            try:
                s.stop()
            finally:
                s.close()
        with self._lock:
            self._ring, self._ring_n = [], 0

    def start(self) -> None:
        self._linger_gen += 1  # a pending linger stop no longer applies
        t0 = time.monotonic()
        if self._stream is not None and self._stream_device != self.device_name:
            self._close()
        self.warm = self._stream is not None
        with self._lock:
            self._chunks = list(self._ring) if self.warm else []
            self.preroll_ms = int(1000 * sum(c.size for c in self._chunks) / max(1, self.sample_rate))
            self._ring, self._ring_n = [], 0
            self._taking = True
        if not self.warm:
            try:
                self._open()
            except Exception:
                self._taking = False
                raise
        self.started_at = time.monotonic()
        log.info("Recording at %d Hz from %s (%s, pre-roll %d ms, start %d ms)", self.sample_rate,
                 self.used_device or "default microphone", "warm: mic was still running" if self.warm else "mic started",
                 self.preroll_ms, int(1000 * (self.started_at - t0)))

    def _callback(self, indata, frames, time_info, status) -> None:  # PortAudio thread
        mono = indata[:, 0].copy()
        with self._lock:
            if self._taking:
                self._chunks.append(mono)
            else:  # lingering: keep only the last PREROLL seconds
                self._ring.append(mono)
                self._ring_n += mono.size
                cap = int(self.PREROLL * self.sample_rate)
                while self._ring and self._ring_n - self._ring[0].size >= cap:
                    self._ring_n -= self._ring.pop(0).size
        self.level = float(min(1.0, np.sqrt(np.mean(mono * mono)) * 8)) if mono.size else 0.0

    def stop(self) -> np.ndarray:
        with self._lock:
            self._taking = False
            audio = np.concatenate(self._chunks) if self._chunks else np.zeros(0, np.float32)
            self._chunks = []
        self.level = 0.0
        if self.LINGER > 0 and self._stream is not None and not is_bluetooth(self.used_device):
            self._linger_gen += 1
            g = self._linger_gen

            def end():
                if g == self._linger_gen and not self._taking:
                    self._close()

            t = threading.Timer(self.LINGER, end)
            t.daemon = True
            t.start()
        else:
            self._close()
        return audio

    def close(self) -> None:
        self._linger_gen += 1
        self._taking = False
        self._close()

    @property
    def active(self) -> bool:
        return self._taking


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
