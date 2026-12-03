"""On-device speech engine on Microsoft's onnxruntime + numpy (no other native code).

    Parakeet TDT 0.6B v2 (NVIDIA, CC BY 4.0): log-mel features as in NeMo, the int8 ONNX encoder,
        then greedy TDT decoding with the decoder (prediction network) and joiner.
    TitaNet small (NVIDIA, CC BY 4.0): speaker embeddings, 80 log-mel features.
    pyannote segmentation 3.0 (MIT): who-speaks-when per 10 s window (powerset output).

The ONNX files are the public exports published by the sherpa-onnx project (k2-fsa); this module
does what the sherpa-onnx runtime did with them (feature extraction, decoding, diarization steps),
so the same models give the same accuracy without the sherpa-onnx native library.
"""
from __future__ import annotations

import logging
import math
from pathlib import Path

import numpy as np

log = logging.getLogger("scribe")

SR = 16000


# ---------------------------------------------------------------------------------------------
# Session / audio helpers
# ---------------------------------------------------------------------------------------------


def _ensure_msvc_runtime() -> None:
    """onnxruntime.dll needs the Microsoft C++ runtime (msvcp140.dll, msvcp140_1.dll). Most PCs have
    it in System32; Python itself does not ship it. If it is missing, load the Microsoft-signed copy
    that the PySide6 wheel ships (a from-source install); the packaged app has it next to Scribe.exe."""
    import sys

    if sys.platform != "win32":
        return
    import ctypes
    import importlib.util
    import os

    try:
        ctypes.WinDLL("msvcp140.dll")
        ctypes.WinDLL("msvcp140_1.dll")
        return
    except OSError:
        pass
    try:
        spec = importlib.util.find_spec("PySide6")
        if spec and spec.submodule_search_locations:
            d = list(spec.submodule_search_locations)[0]
            os.add_dll_directory(d)
            for name in ("msvcp140.dll", "msvcp140_1.dll"):
                f = os.path.join(d, name)
                if os.path.isfile(f):
                    ctypes.WinDLL(f)
            log.info("C++ runtime loaded from %s", d)
    except Exception:  # noqa: BLE001
        log.exception("could not load the C++ runtime from PySide6")


_ORT = None


def ort_module():
    global _ORT
    if _ORT is None:
        _ensure_msvc_runtime()
        import onnxruntime as ort

        _ORT = ort
    return _ORT


def _session(path: Path, num_threads: int):
    ort = ort_module()

    so = ort.SessionOptions()
    so.intra_op_num_threads = max(1, int(num_threads))
    so.inter_op_num_threads = 1
    so.log_severity_level = 3
    return ort.InferenceSession(str(path), sess_options=so, providers=["CPUExecutionProvider"])


def _sinc_kernel(x: np.ndarray, cutoff: float, width: int, beta: float = 8.0) -> np.ndarray:
    r = x / (width + 1)
    return (2 * cutoff * np.sinc(2 * cutoff * x) * np.i0(beta * np.sqrt(np.clip(1 - r * r, 0, 1))) / np.i0(beta))


def resample(a: np.ndarray, sr_in: int, sr_out: int = SR) -> np.ndarray:
    """Band-limited resampling (Kaiser-windowed sinc, polyphase). Any ratio, e.g. 48k/44.1k -> 16k."""
    a = np.asarray(a, dtype=np.float32).reshape(-1)
    if sr_in == sr_out or a.size == 0:
        return a
    g = math.gcd(int(sr_in), int(sr_out))
    up, down = int(sr_out) // g, int(sr_in) // g
    scale = min(1.0, up / down)
    cutoff = 0.95 * scale / 2.0  # cycles per input sample
    width = int(math.ceil(12 / scale))  # taps on each side, in input samples
    taps = np.arange(-width + 1, width + 1)
    n_out = int(a.size * up // down)
    ap = np.concatenate([np.zeros(width, np.float32), a, np.zeros(width + 1, np.float32)])
    if up == 1:  # integer decimation: out[j] = sum_i a[j*down + taps[i]] * K(-taps[i])
        h = _sinc_kernel(-taps.astype(np.float64), cutoff, width).astype(np.float32)
        c = np.correlate(ap, h, mode="valid")  # c[k] = sum_i ap[k + i] * h[i]
        return np.ascontiguousarray(c[1: 1 + n_out * down: down][:n_out], dtype=np.float32)
    # Output j sits at input time j*down/up; its fractional part repeats with period up.
    phases = (np.arange(up) * down) % up / up
    bank = _sinc_kernel(phases[:, None] - taps[None, :], cutoff, width).astype(np.float32)
    out = np.empty(n_out, dtype=np.float32)
    block = 16384
    for s in range(0, n_out, block):
        j = np.arange(s, min(n_out, s + block))
        base = (j * down) // up
        idx = base[:, None] + taps[None, :] + width
        out[j] = np.einsum("ij,ij->i", ap[idx], bank[j % up])
    return out


# ---------------------------------------------------------------------------------------------
# Log-mel features
# ---------------------------------------------------------------------------------------------


def _hz_to_mel_slaney(f):
    f = np.asarray(f, dtype=np.float64)
    f_sp = 200.0 / 3
    mels = f / f_sp
    min_log_hz = 1000.0
    min_log_mel = min_log_hz / f_sp
    logstep = math.log(6.4) / 27.0
    return np.where(f >= min_log_hz, min_log_mel + np.log(np.maximum(f, 1e-10) / min_log_hz) / logstep, mels)


def _mel_to_hz_slaney(m):
    m = np.asarray(m, dtype=np.float64)
    f_sp = 200.0 / 3
    freqs = f_sp * m
    min_log_hz = 1000.0
    min_log_mel = min_log_hz / f_sp
    logstep = math.log(6.4) / 27.0
    return np.where(m >= min_log_mel, min_log_hz * np.exp(logstep * (m - min_log_mel)), freqs)


def mel_filters(sr: int, n_fft: int, n_mels: int, fmin: float = 0.0, fmax: float | None = None) -> np.ndarray:
    """librosa.filters.mel(sr, n_fft, n_mels, fmin, fmax, htk=False, norm='slaney'): (n_mels, n_fft//2+1)."""
    fmax = sr / 2 if fmax is None else fmax
    fftfreqs = np.linspace(0, sr / 2, 1 + n_fft // 2)
    mel_f = _mel_to_hz_slaney(np.linspace(_hz_to_mel_slaney(fmin), _hz_to_mel_slaney(fmax), n_mels + 2))
    fdiff = np.diff(mel_f)
    ramps = mel_f[:, None] - fftfreqs[None, :]
    lower = -ramps[:-2] / fdiff[:-1, None]
    upper = ramps[2:] / fdiff[1:, None]
    w = np.maximum(0, np.minimum(lower, upper))
    enorm = 2.0 / (mel_f[2: n_mels + 2] - mel_f[:n_mels])
    return (w * enorm[:, None]).astype(np.float32)


_FB_CACHE: dict = {}


def kaldi_logmel(audio: np.ndarray, n_mels: int, sr: int = SR, frame_len: int = 400, hop: int = 160,
                 n_fft: int = 512, window: str = "hann", preemph: float = 0.97, snip_edges: bool = True,
                 low: float = 0.0, high: float | None = None, eps: float = float(np.finfo(np.float32).eps),
                 normalize: bool = True) -> np.ndarray:
    """kaldi-native-fbank style log-mel (librosa Slaney mel bank), as the sherpa-onnx runtime used
    for the TitaNet speaker model: per-frame preemphasis, periodic Hann, no DC removal, no dither,
    log(max(x, eps)), then per-feature mean/std normalization. Returns (frames, n_mels) float32."""
    x = np.asarray(audio, dtype=np.float32).reshape(-1)
    if snip_edges:
        frames = 0 if x.size < frame_len else 1 + (x.size - frame_len) // hop
        if frames == 0:
            return np.zeros((0, n_mels), np.float32)
        idx = np.arange(frame_len)[None, :] + hop * np.arange(frames)[:, None]
        fr = x[idx].astype(np.float32)
    else:
        frames = (x.size + hop // 2) // hop
        start = hop * np.arange(frames) + hop // 2 - frame_len // 2
        idx = start[:, None] + np.arange(frame_len)[None, :]
        d = x.size
        idx = np.where(idx < 0, -idx - 1, idx)
        idx = np.where(idx >= d, 2 * d - 1 - idx, idx)
        fr = x[np.clip(idx, 0, d - 1)].astype(np.float32)
    if preemph:
        fr = np.concatenate([fr[:, :1] * (1 - preemph), fr[:, 1:] - preemph * fr[:, :-1]], axis=1)
    i = np.arange(frame_len)
    if window == "hann":
        w = 0.5 - 0.5 * np.cos(2 * np.pi * i / frame_len)
    elif window == "povey":
        w = (0.5 - 0.5 * np.cos(2 * np.pi * i / (frame_len - 1))) ** 0.85
    else:
        w = 0.5 - 0.5 * np.cos(2 * np.pi * i / (frame_len - 1))
    fr = fr * w.astype(np.float32)
    spec = np.fft.rfft(fr, n=n_fft, axis=1)
    power = (spec.real ** 2 + spec.imag ** 2).astype(np.float32)
    key = ("k", n_mels, sr, n_fft, low, high)
    if key not in _FB_CACHE:
        _FB_CACHE[key] = mel_filters(sr, n_fft, n_mels, low, high)
    fb = _FB_CACHE[key]
    mel = np.log(np.maximum(power @ fb.T, eps))
    if normalize and mel.shape[0] > 0:
        mean = mel.mean(axis=0, keepdims=True)
        std = np.sqrt(((mel - mean) ** 2).mean(axis=0, keepdims=True))
        mel = (mel - mean) / (std + 1e-5)
    return mel.astype(np.float32)


# ---------------------------------------------------------------------------------------------
# Parakeet TDT
# ---------------------------------------------------------------------------------------------


class ParakeetTDT:
    """Parakeet TDT transducer: encoder + greedy TDT search over decoder/joiner."""

    MAX_TOKENS_PER_FRAME = 5

    def __init__(self, model_dir: Path, num_threads: int = 2, prefix: str = ".int8"):
        d = Path(model_dir)
        self.enc = _session(d / f"encoder{prefix}.onnx", num_threads)
        self.dec = _session(d / f"decoder{prefix}.onnx", 1)
        self.joi = _session(d / f"joiner{prefix}.onnx", 1)
        meta = self.enc.get_modelmeta().custom_metadata_map
        self.feat_dim = int(meta.get("feat_dim", 128))
        self.vocab_size = int(meta.get("vocab_size", 1024)) + 1  # + blank
        self.blank = self.vocab_size - 1
        self.tokens = {}
        for line in (d / "tokens.txt").read_text(encoding="utf-8").splitlines():
            parts = line.rsplit(" ", 1)
            if len(parts) == 2:
                self.tokens[int(parts[1])] = parts[0]
        if self.tokens.get(self.blank) != "<blk>":
            raise RuntimeError("tokens.txt does not end with <blk>")
        di = self.dec.get_inputs()
        self._dec_in = [i.name for i in di]  # targets, target_length, h, c
        self._dec_out = [o.name for o in self.dec.get_outputs()]  # outputs, lengths, h, c
        self._pred_layers = int(meta.get("pred_rnn_layers", 2))
        self._pred_hidden = int(meta.get("pred_hidden", 640))
        self._joi_in = [i.name for i in self.joi.get_inputs()]

    def _decoder(self, token: int, h, c):
        out = self.dec.run(self._dec_out, {
            self._dec_in[0]: np.array([[token]], dtype=np.int32),
            self._dec_in[1]: np.array([1], dtype=np.int32),
            self._dec_in[2]: h, self._dec_in[3]: c})
        return out[0], out[2], out[3]

    def features(self, samples: np.ndarray) -> np.ndarray:
        # The front end the sherpa-onnx runtime used for this model (Kaldi-style frames with a Povey
        # window, 0-7600 Hz Slaney mel bank, per-feature normalization). Checked to give the same
        # transcripts as sherpa-onnx on the LibriSpeech test clips (tests/compare_sherpa.py).
        return kaldi_logmel(samples, self.feat_dim, window="povey", snip_edges=False, high=7600.0).T

    def encode(self, samples: np.ndarray) -> np.ndarray:
        f = self.features(samples)[None]
        enc, lens = self.enc.run(None, {"audio_signal": f, "length": np.array([f.shape[2]], dtype=np.int64)})
        return enc[0, :, : int(lens[0])].T  # (T, 1024)

    def decode(self, enc: np.ndarray) -> list[int]:
        z = np.zeros((self._pred_layers, 1, self._pred_hidden), np.float32)
        dec_out, h, c = self._decoder(self.blank, z, z.copy())
        tokens: list[int] = []
        T = enc.shape[0]
        t, per_frame = 0, 0
        V = self.vocab_size
        while t < T:
            logits = self.joi.run(None, {self._joi_in[0]: enc[t][None, :, None],
                                         self._joi_in[1]: dec_out})[0].reshape(-1)
            y = int(np.argmax(logits[:V]))
            skip = int(np.argmax(logits[V:]))
            if y != self.blank:
                tokens.append(y)
                dec_out, h, c = self._decoder(y, h, c)
                per_frame += 1
            if skip > 0:
                per_frame = 0
            if per_frame >= self.MAX_TOKENS_PER_FRAME:
                per_frame, skip = 0, 1
            if y == self.blank and skip == 0:
                per_frame, skip = 0, 1
            t += skip
        return tokens

    def text(self, tokens: list[int]) -> str:
        s = "".join(self.tokens.get(i, "") for i in tokens if i != self.blank)
        return s.replace("\u2581", " ").strip()

    def transcribe16k(self, samples: np.ndarray) -> str:
        return self.text(self.decode(self.encode(samples)))


# ---------------------------------------------------------------------------------------------
# Speaker embeddings (TitaNet small)
# ---------------------------------------------------------------------------------------------


class SpeakerEmbedder:
    def __init__(self, path: Path, num_threads: int = 2):
        self.sess = _session(path, num_threads)
        meta = self.sess.get_modelmeta().custom_metadata_map
        self.feat_dim = int(meta.get("feat_dim", 80))
        self.window = meta.get("window_type", "hann")
        self.dim = int(meta.get("output_dim", 192))
        self._out = [o.name for o in self.sess.get_outputs()]
        self._emb = self._out.index("embs") if "embs" in self._out else len(self._out) - 1

    def embed(self, samples: np.ndarray) -> np.ndarray | None:
        # Same front end as the sherpa-onnx runtime used for TitaNet (checked: cosine 1.0000 to its
        # embeddings): snip-edges frames, periodic Hann, 0-7600 Hz Slaney mel bank, per-feature norm.
        f = kaldi_logmel(samples, self.feat_dim, window=self.window, snip_edges=True, high=7600.0)
        n = f.shape[0]
        if n == 0:
            return None
        out = self.sess.run(None, {"audio_signal": f.T[None], "length": np.array([n], dtype=np.int64)})
        e = out[self._emb].reshape(-1).astype(np.float32)
        return None if not np.all(np.isfinite(e)) else e


# ---------------------------------------------------------------------------------------------
# Speaker diarization (pyannote segmentation 3.0 + TitaNet + complete-linkage clustering)
# ---------------------------------------------------------------------------------------------


def _complete_linkage(dist: np.ndarray, threshold: float | None, k: int | None) -> np.ndarray:
    """Agglomerative clustering with complete linkage on a full distance matrix.
    Stops when the next merge distance is > threshold (or when k clusters remain)."""
    n = dist.shape[0]
    clusters = {i: [i] for i in range(n)}
    d = dist.astype(np.float64).copy()
    np.fill_diagonal(d, np.inf)
    active = list(range(n))
    while len(active) > 1:
        if k is not None and len(active) <= k:
            break
        sub = d[np.ix_(active, active)]
        flat = int(np.argmin(sub))
        i, j = divmod(flat, len(active))
        if k is None and sub[i, j] > threshold:
            break
        a, b = active[i], active[j]
        clusters[a] += clusters.pop(b)
        newd = np.maximum(d[a], d[b])
        d[a, :] = newd
        d[:, a] = newd
        d[a, a] = np.inf
        active.remove(b)
    labels = np.zeros(n, dtype=np.int64)
    # Label clusters in order of their first member (stable, deterministic).
    for lab, key in enumerate(sorted(clusters, key=lambda c: min(clusters[c]))):
        labels[clusters[key]] = lab
    return labels


class Diarizer:
    """Offline speaker diarization, the same steps the sherpa-onnx pyannote pipeline takes."""

    def __init__(self, seg_model: Path, emb_model: Path, num_threads: int = 2, threshold: float = 0.75,
                 num_speakers: int = 0, min_duration_on: float = 0.3, min_duration_off: float = 0.5):
        self.seg = _session(seg_model, num_threads)
        meta = self.seg.get_modelmeta().custom_metadata_map
        self.window = int(meta.get("window_size", 160000))
        self.shift = int(meta.get("window_shift", 0)) or int(0.1 * self.window)
        self.rf_shift = int(meta.get("receptive_field_shift", 270))
        self.rf_size = int(meta.get("receptive_field_size", 991))
        self.nspk = int(meta.get("num_speakers", 3))
        self.emb = SpeakerEmbedder(emb_model, num_threads)
        self.threshold = threshold
        self.num_speakers = num_speakers
        self.min_on = min_duration_on
        self.min_off = min_duration_off
        # powerset -> multilabel: {}, {0}, {1}, {2}, {0,1}, {0,2}, {1,2}
        rows = [[0] * self.nspk]
        for j in range(self.nspk):
            r = [0] * self.nspk
            r[j] = 1
            rows.append(r)
        for j in range(self.nspk):
            for m in range(j + 1, self.nspk):
                r = [0] * self.nspk
                r[j] = r[m] = 1
                rows.append(r)
        self.powerset = np.array(rows, dtype=np.int32)

    def _segment(self, a: np.ndarray) -> list[np.ndarray]:
        n, W, S = a.size, self.window, self.shift
        chunks = []
        if n <= W:
            buf = np.zeros(W, np.float32)
            buf[:n] = a
            chunks.append(buf)
        else:
            num = (n - W) // S + 1
            for i in range(num):
                chunks.append(a[i * S: i * S + W])
            if (n - W) % S:
                buf = np.zeros(W, np.float32)
                rest = a[num * S:]
                buf[: rest.size] = rest
                chunks.append(buf)
        out = []
        for c in chunks:
            y = self.seg.run(None, {"x": np.ascontiguousarray(c, dtype=np.float32)[None, None]})[0][0]
            out.append(self.powerset[np.argmax(y, axis=1)])
        return out

    def run(self, a: np.ndarray, progress=None) -> list[tuple[float, float, int]]:
        a = np.asarray(a, dtype=np.float32).reshape(-1)
        n = a.size
        if n == 0:
            return []
        labels = self._segment(a)
        W, S, rf = self.window, self.shift, self.rf_shift
        if len(labels) == 1:
            if progress:
                progress(1, 1)
            return self._one_chunk(labels[0].astype(np.int32), n)
        num_chunks = len(labels)
        num_frames = (W + (num_chunks - 1) * S) // rf + 1
        count = np.zeros(num_frames, np.float32)
        weight = np.zeros(num_frames, np.float32)
        for i, lab in enumerate(labels):
            st = int(round(i * S / rf))
            e = min(num_frames, st + lab.shape[0])
            count[st:e] += lab.sum(axis=1)[: e - st]
            weight[st:e] += 1
        speakers_per_frame = (count / (weight + 1e-12) + 0.5).astype(np.int32)
        if speakers_per_frame.max() == 0:
            return []
        # (chunk, speaker) pairs and their sample ranges, overlapped frames excluded
        pairs, ranges = [], []
        for ci, lab in enumerate(labels):
            nf = lab.shape[0]
            excl = lab * (lab.sum(axis=1, keepdims=True) < 2)
            off = ci * S
            for sp in range(self.nspk):
                d = excl[:, sp]
                if d.sum() < 10:
                    continue
                segs, active, st = [], False, 0
                for k in range(nf):
                    if d[k]:
                        if not active:
                            active, st = True, k
                    elif active:
                        active = False
                        segs.append((int(st / nf * W) + off, int(k / nf * W) + off))
                if active:
                    segs.append((int(st / nf * W) + off, int((nf - 1) / nf * W) + off))
                pairs.append((ci, sp))
                ranges.append(segs)
        embs, keep = [], []
        for i, segs in enumerate(ranges):
            parts = [a[s: min(e, n)] for s, e in segs if min(e, n) - s > 0]
            if progress:
                progress(i + 1, len(ranges))
            if not parts:
                continue
            e = self.emb.embed(np.concatenate(parts))
            if e is None:
                continue
            embs.append(e)
            keep.append(i)
        if not embs:
            return []
        pairs = [pairs[i] for i in keep]
        E = np.stack(embs)
        E = E / (np.linalg.norm(E, axis=1, keepdims=True) + 1e-12)
        if len(E) == 1:
            cl = np.zeros(1, dtype=np.int64)
        else:
            dist = np.maximum(0.0, 1.0 - E @ E.T)
            k = self.num_speakers if self.num_speakers > 0 else None
            cl = _complete_linkage(dist, self.threshold, min(k, len(E)) if k else None)
        nclu = int(cl.max()) + 1
        c2c = {p: int(c) for p, c in zip(pairs, cl)}
        # Relabel each chunk's local speakers to global clusters
        new_labels = []
        for ci, lab in enumerate(labels):
            m = np.zeros((lab.shape[0], nclu), np.int32)
            for sp in range(self.nspk):
                c = c2c.get((ci, sp))
                if c is not None:
                    m[:, c] = np.maximum(m[:, c], lab[:, sp])
            new_labels.append(m)
        # Aggregate per-frame activity over overlapping chunks
        cnt = np.zeros((num_frames, nclu), np.float32)
        for i, lab in enumerate(new_labels):
            st = int(round(i * S / rf))
            e = min(num_frames, st + lab.shape[0])
            cnt[st:e] += lab[: e - st]
        if n > W and (n - W) % S > 0:
            last = min(n // rf, num_frames - 1)
            cnt = cnt[: last + 1]
        final = np.zeros(cnt.shape, np.int32)
        for t in range(cnt.shape[0]):
            k = min(int(speakers_per_frame[t]), nclu)
            if k <= 0:
                continue
            final[t, np.argsort(-cnt[t], kind="stable")[:k]] = 1
        return self._result(final, n)

    def _one_chunk(self, lab: np.ndarray, n: int):
        if n > self.window and (n - self.window) % self.shift > 0:
            lab = lab[: min(n // self.rf_shift, lab.shape[0])]
        return self._result(lab, n)

    def _result(self, final: np.ndarray, n: int) -> list[tuple[float, float, int]]:
        """Frames -> (start, end, speaker) segments; gaps shorter than min_duration_off are merged
        and segments not longer than min_duration_on are dropped."""
        scale = self.rf_shift / SR
        offset = 0.5 * self.rf_size / SR
        segs: list[tuple[float, float, int]] = []
        nf = final.shape[0]
        for c in range(final.shape[1]):
            d = final[:, c]
            run = []
            active = nf > 0 and d[0] > 0
            st = 0
            for k in range(1, nf):
                if active and d[k] == 0:
                    run.append([st * scale + offset, k * scale + offset])
                    active = False
                elif not active and d[k] == 1:
                    active, st = True, k
            if active:
                run.append([st * scale + offset, (nf - 1) * scale + offset])
            merged = []
            for s, e in run:
                if merged and s - merged[-1][1] < self.min_off:
                    merged[-1][1] = e
                else:
                    merged.append([s, e])
            segs += [(s, e, c) for s, e in merged if e - s > self.min_on]
        segs.sort()
        return [(round(s, 3), round(e, 3), c) for s, e, c in segs]


def onnxruntime_version() -> str:
    try:
        return ort_module().__version__
    except Exception:  # noqa: BLE001
        return "?"
