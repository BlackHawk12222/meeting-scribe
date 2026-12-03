"""Meeting recording: microphone + what the PC plays (WASAPI loopback). Per-user, no admin.

    microphone     sounddevice (PortAudio), the mic chosen in Settings
    system audio   soundcard's WASAPI loopback of the default speakers (shared mode; Windows
                   lets any user app do this, no driver, no admin)

Each source is written to its own 16 kHz mono wav while recording (so a long meeting never sits
in memory), timed by the wall clock so silence gaps in the loopback stream are filled with zeros.
On stop they are mixed into audio.wav.
"""

from __future__ import annotations

import logging
import threading
import time
import wave
from pathlib import Path

import numpy as np

from .meetings import SR, read_wav_any, resample, write_wav

log = logging.getLogger("scribe")


class _TrackWriter:
    def __init__(self, path: Path, t0: float):
        self.path = path
        self.t0 = t0
        self.written = 0
        self._w = wave.open(str(path), "wb")
        self._w.setnchannels(1)
        self._w.setsampwidth(2)
        self._w.setframerate(SR)
        self._lock = threading.Lock()
        self.level = 0.0
        self.last = time.monotonic()  # when the source last delivered audio (a mic turned off sends nothing)

    def add(self, block: np.ndarray, sr: int, now: float | None = None) -> None:
        a = resample(block, sr, SR)
        now = time.monotonic() if now is None else now
        expected_end = int((now - self.t0) * SR)
        with self._lock:
            gap = expected_end - (self.written + a.size)
            if gap > SR // 5:  # the source sent nothing for a while (loopback with no sound playing)
                self._w.writeframes(np.zeros(gap, np.int16).tobytes())
                self.written += gap
            self._w.writeframes((np.clip(a, -1, 1) * 32767).astype(np.int16).tobytes())
            self.written += a.size
        self.level = float(min(1.0, np.sqrt(np.mean(a * a)) * 8)) if a.size else 0.0
        self.last = now

    def close(self) -> None:
        with self._lock:
            self._w.close()


class MeetingCapture:
    def __init__(self, folder: Path, mic_name: str = "", system_audio: bool = True):
        self.folder = Path(folder)
        self.mic_name = mic_name
        self.want_system = system_audio
        self.t0 = 0.0
        self._stop = threading.Event()
        self._threads: list[threading.Thread] = []
        self._mic_stream = None
        self.mic: _TrackWriter | None = None
        self.system: _TrackWriter | None = None
        self.problems: list[str] = []

    @property
    def seconds(self) -> float:
        return time.monotonic() - self.t0 if self.t0 else 0.0

    @property
    def level(self) -> float:
        return max(self.mic.level if self.mic else 0.0, self.system.level if self.system else 0.0)

    def sources(self) -> str:
        parts = []
        if self.mic:
            parts.append("microphone")
        if self.system:
            parts.append("system audio")
        return " + ".join(parts) or "nothing"

    def start(self) -> None:
        self.folder.mkdir(parents=True, exist_ok=True)
        self.t0 = time.monotonic()
        try:
            import sounddevice as sd

            from .recorder import _device_index

            self.mic = _TrackWriter(self.folder / "mic.wav", self.t0)
            idx = _device_index(self.mic_name)
            self._mic_stream = sd.InputStream(device=idx, channels=1, dtype="float32", blocksize=0,
                                              callback=lambda d, f, ti, st: self.mic.add(d[:, 0].copy(), self._mic_sr))
            self._mic_sr = int(self._mic_stream.samplerate)
            self._mic_stream.start()
        except Exception as e:  # noqa: BLE001
            log.exception("meeting microphone failed")
            self.problems.append(f"Microphone: {e}")
            if self.mic:
                self.mic.close()
            self.mic = None
        if self.want_system:
            th = threading.Thread(target=self._loopback, name="loopback", daemon=True)
            th.start()
            self._threads.append(th)
        if not self.mic and not self.want_system:
            raise RuntimeError("No microphone could be opened.")

    def _loopback(self) -> None:
        try:
            import soundcard as sc

            spk = sc.default_speaker()
            dev = sc.get_microphone(id=str(spk.name), include_loopback=True)
            rate = 48000
            self.system = _TrackWriter(self.folder / "system.wav", self.t0)
            with dev.recorder(samplerate=rate, channels=2, blocksize=rate // 50) as rec:
                while not self._stop.is_set():
                    data = rec.record(numframes=rate // 10)
                    if data is None or len(data) == 0:
                        continue
                    self.system.add(np.asarray(data, np.float32).mean(axis=1), rate)
        except Exception as e:  # noqa: BLE001
            log.exception("system audio (loopback) failed")
            self.problems.append(f"System audio: {e}")

    def stop(self) -> tuple[np.ndarray, str]:
        self._stop.set()
        if self._mic_stream is not None:
            try:
                self._mic_stream.stop()
                self._mic_stream.close()
            except Exception:  # noqa: BLE001
                pass
        for th in self._threads:
            th.join(timeout=3)
        for w in (self.mic, self.system):
            if w is not None:
                w.close()
        paths = [w.path for w in (self.mic, self.system) if w is not None]
        mix = mix_tracks(paths)
        if mix.size == 0:
            return mix, self.sources()
        write_wav(self.folder / "audio.wav", mix)
        for pth in paths:
            try:
                pth.unlink()
            except OSError:
                pass
        return mix, self.sources()


def read_track(path: Path) -> np.ndarray:
    """A 16 kHz 16-bit mono track, also when its WAV header was never finished (Scribe quit or crashed
    mid-recording): the samples after the 'data' tag are read to the end of the file."""
    try:
        a, _sr = read_wav_any(path)
        if a.size:
            return a
    except Exception:  # noqa: BLE001
        pass
    raw = Path(path).read_bytes()
    i = raw.find(b"data")
    body = raw[i + 8:] if i >= 0 else raw[44:]
    body = body[: len(body) // 2 * 2]
    return np.frombuffer(body, dtype=np.int16).astype(np.float32) / 32768.0


def mix_tracks(paths) -> np.ndarray:
    tracks = [read_track(p) for p in paths if Path(p).exists()]
    tracks = [t for t in tracks if t.size]
    if not tracks:
        return np.zeros(0, np.float32)
    n = max(t.size for t in tracks)
    mix = np.zeros(n, np.float32)
    for t in tracks:
        peak = float(np.max(np.abs(t))) if t.size else 0
        if peak > 0.01:  # skip a silent track instead of amplifying its noise
            mix[: t.size] += t * (0.6 / peak)
    if len(tracks) > 1:
        mix /= max(1.0, float(np.max(np.abs(mix))) / 0.9)
    return mix


def recoverable(root: Path, skip: str | None = None) -> list[Path]:
    """Meeting folders with audio but no meeting.json: a recording or its processing was cut off."""
    out = []
    for f in sorted(Path(root).iterdir()) if Path(root).is_dir() else []:
        if not f.is_dir() or f.name == skip or (f / "meeting.json").exists():
            continue
        try:
            tries = int((f / "recover-tries").read_text()) if (f / "recover-tries").exists() else 0
        except ValueError:
            tries = 0
        if tries >= 2:
            continue
        if any((f / n).exists() and (f / n).stat().st_size > 44 + 16000 for n in ("audio.wav", "mic.wav", "system.wav")):
            out.append(f)
    return out
