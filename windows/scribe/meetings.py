"""Meetings: turn a recording into a transcript with speaker labels, then notes, then exports.

Pipeline (all on this PC):
    16 kHz mono audio
      -> speaker diarization (scribe.engine on onnxruntime: pyannote segmentation 3.0 + NeMo
         TitaNet small embeddings + complete-linkage clustering), if the models are there and Settings allows it
      -> segments merged per speaker turn, split to <= 25 s
      -> Parakeet TDT transcribes each turn
      -> notes by rules: summary, outline, action items with owners, decisions
Without diarization (or if it fails) the audio is cut at pauses and every line is "Speaker 1".

Storage: %LOCALAPPDATA%\\Scribe\\meetings\\<id>\\meeting.json (+ audio.wav if kept).
"""

from __future__ import annotations

import datetime as dt
import html
import json
import logging
import math
import re
import shutil
import time
import uuid
import wave
from dataclasses import asdict, dataclass, field
from pathlib import Path
from typing import Callable, Optional

import numpy as np

from .textpipe import words as tp_words

log = logging.getLogger("scribe")

SR = 16000
MAX_TURN = 25.0

SEG_DIR = "sherpa-onnx-pyannote-segmentation-3-0"
EMB_FILE = "nemo_en_titanet_small.onnx"

Progress = Optional[Callable[[str, Optional[float]], None]]


# ---------------------------------------------------------------------------------------------
# Data
# ---------------------------------------------------------------------------------------------


@dataclass
class Line:
    start: float
    end: float
    speaker: str  # label, e.g. "S1"
    text: str


@dataclass
class Notes:
    summary: str = ""
    outline: list = field(default_factory=list)  # [{"title": str, "points": [str]}]
    actions: list = field(default_factory=list)  # [{"task": str, "owner": str}]
    decisions: list = field(default_factory=list)  # [str]
    method: str = "rules"


@dataclass
class Meeting:
    id: str
    title: str
    created: float
    duration: float
    lines: list = field(default_factory=list)
    speakers: dict = field(default_factory=dict)  # label -> display name
    notes: dict = field(default_factory=dict)
    sources: str = ""  # "microphone + system audio", "imported file", ...
    diarized: bool = False
    process_seconds: float = 0.0

    def name(self, label: str) -> str:
        return self.speakers.get(label) or label.replace("S", "Speaker ", 1)

    def line_objs(self) -> list[Line]:
        return [Line(**l) if isinstance(l, dict) else l for l in self.lines]


# ---------------------------------------------------------------------------------------------
# Audio helpers
# ---------------------------------------------------------------------------------------------


def read_wav_any(path: Path) -> tuple[np.ndarray, int]:
    with wave.open(str(path), "rb") as w:
        sr, ch, width = w.getframerate(), w.getnchannels(), w.getsampwidth()
        raw = w.readframes(w.getnframes())
    if width == 2:
        a = np.frombuffer(raw, dtype=np.int16).astype(np.float32) / 32768.0
    elif width == 4:
        a = np.frombuffer(raw, dtype=np.int32).astype(np.float32) / 2147483648.0
    elif width == 1:
        a = (np.frombuffer(raw, dtype=np.uint8).astype(np.float32) - 128) / 128.0
    else:
        raise ValueError(f"unsupported wav sample width {width}")
    if ch > 1:
        a = a.reshape(-1, ch).mean(axis=1)
    return a, sr


def write_wav(path: Path, audio: np.ndarray, sr: int = SR) -> None:
    a = np.clip(np.asarray(audio, dtype=np.float32), -1, 1)
    with wave.open(str(path), "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(sr)
        w.writeframes((a * 32767).astype(np.int16).tobytes())


def resample(a: np.ndarray, sr_in: int, sr_out: int = SR) -> np.ndarray:
    """Band-limited resampling (scribe.engine.resample)."""
    from .engine import resample as _resample

    return _resample(a, sr_in, sr_out)


def speech_chunks(a: np.ndarray, sr: int = SR, max_len: float = MAX_TURN) -> list[tuple[float, float]]:
    """Energy-based pause finder: (start, end) seconds of speech chunks, each <= max_len."""
    hop = int(sr * 0.03)
    if a.size < hop:
        return []
    n = a.size // hop
    e = np.sqrt(np.mean(a[: n * hop].reshape(n, hop) ** 2, axis=1) + 1e-12)
    floor = np.percentile(e, 20)
    thr = max(floor * 3.0, 0.004)
    voiced = e > thr
    out, start, silent = [], None, 0
    for i, v in enumerate(voiced):
        t = i * hop / sr
        if v:
            if start is None:
                start = max(0.0, t - 0.15)
            silent = 0
        elif start is not None:
            silent += 1
            if silent * hop / sr >= 0.5:
                out.append((start, t))
                start, silent = None, 0
        if start is not None and t - start >= max_len:
            out.append((start, t))
            start = t
    if start is not None:
        out.append((start, n * hop / sr))
    return [(s, e2) for s, e2 in out if e2 - s >= 0.3]


# ---------------------------------------------------------------------------------------------
# Words first (Mac 0.8.1+): catch speech the speaker model missed in a noisy room
# ---------------------------------------------------------------------------------------------

WORDS_FIRST_MODES = ("auto", "on", "off")
LOUD_SPREAD_DB = 25.0


def room_noise(a: np.ndarray, sr: int = SR) -> tuple[float, float] | None:
    """(floor dB, speech dB): 10th and 90th percentile of 100 ms frame levels (Mac RoomNoise). None if <3 s."""
    frame = sr // 10
    n = a.size // frame
    if n < 1:
        return None
    e = np.mean(a[: n * frame].reshape(n, frame) ** 2, axis=1)
    db = 10 * np.log10(np.maximum(e, 1e-12))
    db = np.sort(db[db > -80])  # digital silence (a muted stretch) isn't the room
    if db.size < 30:
        return None
    pct = lambda p: float(db[min(db.size - 1, max(0, int(round((db.size - 1) * p))))])  # noqa: E731
    return pct(0.10), pct(0.90)


def words_first_decide(mode: str, a: np.ndarray) -> tuple[bool, str]:
    if mode == "on":
        return True, "on"
    if mode == "off":
        return False, "off"
    n = room_noise(a)
    if n is None:
        return False, "auto: too little audio to measure"
    loud = (n[1] - n[0]) < LOUD_SPREAD_DB
    return loud, f"auto: {'loud' if loud else 'not loud'}, floor {n[0]:.0f} dBFS, speech {n[1]:.0f} dBFS"


def uncovered(chunks: list[tuple[float, float]], turns: list[tuple[float, float, int]],
              min_len: float = 0.35) -> list[tuple[float, float]]:
    """Pieces of speech chunks that no speaker turn covers."""
    out = []
    for s, e in chunks:
        pieces = [(s, e)]
        for ts, te, _k in turns:
            nxt = []
            for a0, b0 in pieces:
                if te <= a0 or ts >= b0:
                    nxt.append((a0, b0))
                    continue
                if ts > a0:
                    nxt.append((a0, ts))
                if te < b0:
                    nxt.append((te, b0))
            pieces = nxt
        out += [(a0, b0) for a0, b0 in pieces if b0 - a0 >= min_len]
    return out


def nearest_speaker(s: float, e: float, turns: list[tuple[float, float, int]]) -> int | None:
    if not turns:
        return None
    return min(turns, key=lambda t: (max(t[0] - e, s - t[1], 0), t[0]))[2]


# ---------------------------------------------------------------------------------------------
# Diarization
# ---------------------------------------------------------------------------------------------


def diarization_models_present(root: Path) -> bool:
    return (root / SEG_DIR / "model.int8.onnx").is_file() and (root / EMB_FILE).is_file()


class Diarizer:
    def __init__(self, root: Path, num_threads: int = 2, threshold: float = 0.75, num_speakers: int = 0):
        from .engine import Diarizer as _EngineDiarizer

        self._sd = _EngineDiarizer(root / SEG_DIR / "model.int8.onnx", root / EMB_FILE, num_threads,
                                   threshold=threshold, num_speakers=num_speakers,
                                   min_duration_on=0.3, min_duration_off=0.5)

    def run(self, a: np.ndarray, progress: Progress = None) -> list[tuple[float, float, int]]:
        def cb(done, total):
            if progress:
                progress("Finding who spoke", done / max(total, 1))

        return self._sd.run(a, cb)


def turns_from_segments(segs: list[tuple[float, float, int]], gap: float = 0.8,
                        max_len: float = MAX_TURN) -> list[tuple[float, float, int]]:
    """Merge back-to-back segments of one speaker, then split anything longer than max_len."""
    merged: list[list] = []
    for s, e, k in sorted(segs):
        if merged and merged[-1][2] == k and s - merged[-1][1] <= gap:
            merged[-1][1] = max(merged[-1][1], e)
        else:
            merged.append([s, e, k])
    out = []
    for s, e, k in merged:
        n = max(1, math.ceil((e - s) / max_len))
        step = (e - s) / n
        for i in range(n):
            out.append((s + i * step, s + (i + 1) * step, k))
    return out


# ---------------------------------------------------------------------------------------------
# Pipeline
# ---------------------------------------------------------------------------------------------


def transcribe_meeting(audio: np.ndarray, sr: int, transcriber, diar_root: Path | None,
                       diarize: bool = True, progress: Progress = None, num_threads: int = 2,
                       num_speakers: int = 0, words_first: str = "auto") -> tuple[list[Line], bool]:
    a = resample(audio, sr, SR) if sr != SR else np.asarray(audio, dtype=np.float32)
    peak = float(np.max(np.abs(a))) if a.size else 0.0
    if 0 < peak < 0.3:  # quiet recordings: normalize so both models hear it well
        a = a * (0.5 / peak)
    turns: list[tuple[float, float, int]] = []
    diarized = False
    if diarize and diar_root is not None and diarization_models_present(diar_root):
        try:
            t0 = time.time()
            d = Diarizer(diar_root, num_threads, num_speakers=num_speakers)
            turns = turns_from_segments(d.run(a, progress))
            diarized = bool(turns)
            log.info("Diarization: %d turns, %d speakers in %.1fs", len(turns), len({t[2] for t in turns}), time.time() - t0)
        except Exception:  # noqa: BLE001
            log.exception("diarization failed; using one speaker")
            turns = []
    if not turns:
        turns = [(s, e, 0) for s, e in speech_chunks(a)]
    elif words_first != "off":
        on, why = words_first_decide(words_first, a)
        added = 0
        if on:
            extra = []
            for s, e in uncovered(speech_chunks(a), turns):
                k = nearest_speaker(s, e, turns)
                if k is not None:
                    extra.append((s, e, k, True))
            turns = sorted([(s, e, k) for s, e, k in turns] + [(s, e, k) for s, e, k, _ in extra])
            added = len(extra)
        log.info("meeting: words first %s (%s), %d extra piece(s)", "used" if on else "not used", why, added)
    # Relabel speakers in order of first appearance: S1, S2, ...
    order: dict[int, str] = {}
    lines: list[Line] = []
    for i, (s, e, k) in enumerate(turns):
        if progress:
            progress("Writing the transcript", i / max(len(turns), 1))
        seg = a[int(s * SR): int(e * SR)]
        if seg.size < SR * 0.25:
            continue
        text = transcriber.transcribe(seg, SR).strip()
        if not text:
            continue
        if k not in order:
            order[k] = f"S{len(order) + 1}"
        lines.append(Line(round(s, 2), round(e, 2), order[k], text))
    if progress:
        progress("Writing the transcript", 1.0)
    return lines, diarized


# ---------------------------------------------------------------------------------------------
# Notes by rules (no AI)
# ---------------------------------------------------------------------------------------------

STOPWORDS = set(
    """the a an and or but so to of in on at for with is are was were be been it its it's this that these
    those i you we they he she me my your our their them us do did does have has had not no yes yeah okay
    ok um uh like just if then there here what which who how why when can could would should will i'll
    we'll don't i'm we're you're that's there's gonna really very also about think know mean right well
    go get got one all some more as from by up out because maybe kind sort thing things lot mm hmm oh
    actually going yup yep now first need let's let want said say see his her him than again into were""".split()
)
ACTION_RX = re.compile(
    r"(?i)\b(i'll|i will|i'm going to|i am going to|let me|we'll|we will|we need to|we have to|we should|"
    r"let's|you need to|can you|could you|would you|please|make sure|remember to|don't forget|action item|"
    r"by (monday|tuesday|wednesday|thursday|friday|saturday|sunday|tomorrow|tonight|next week|the end of))\b"
)
DECISION_RX = re.compile(
    r"(?i)\b(we decided|we've decided|we have decided|decided to|decision is|the decision|we agreed|"
    r"we all agree|agreed to|we're going with|we are going with|we'll go with|let's go with|going with the|"
    r"settled on|we chose|final answer|that's final|it's decided)\b"
)


def sentences(text: str) -> list[str]:
    parts = re.split(r"(?<=[.!?])\s+", text.strip())
    return [p.strip() for p in parts if p.strip()]


def fmt_time(sec: float) -> str:
    sec = int(round(sec))
    h, rem = divmod(sec, 3600)
    m, s = divmod(rem, 60)
    return f"{h}:{m:02d}:{s:02d}" if h else f"{m}:{s:02d}"


def make_notes(lines: list[Line], name: Callable[[str], str] = lambda x: x) -> Notes:
    allsent = []  # (speaker, text, order, start)
    for l in lines:
        for s in sentences(l.text):
            allsent.append((name(l.speaker), s, len(allsent), l.start))
    freq: dict[str, int] = {}
    for _sp, s, _o, _t in allsent:
        for w in tp_words(s):
            if w not in STOPWORDS and len(w) > 2:
                freq[w] = freq.get(w, 0) + 1

    actions, seen = [], set()
    for sp, s, _o, _t in allsent:
        n = len(tp_words(s))
        if not (4 <= n <= 40) or not ACTION_RX.search(s) or s.lower() in seen:
            continue
        seen.add(s.lower())
        low = s.lower()
        if low.startswith(("we", "let's")):
            owner = f"Team ({sp} said)"
        elif any(k in low for k in ("can you", "could you", "you need to", "would you")):
            owner = f"Asked by {sp}"
        else:
            owner = sp
        actions.append({"task": s, "owner": owner})

    decisions, dseen = [], set()
    for sp, s, _o, _t in allsent:
        if DECISION_RX.search(s) and 3 <= len(tp_words(s)) <= 45 and s.lower() not in dseen:
            dseen.add(s.lower())
            decisions.append(f"{s} ({sp})")

    def score(s: str) -> float:
        ws = tp_words(s)
        return sum(freq.get(w, 0) for w in ws) / math.sqrt(max(len(ws), 1))

    # Outline: up to 6 time sections, each titled by its top topic words, with its best sentences.
    outline = []
    if allsent:
        end = max(l.end for l in lines)
        nsec = max(1, min(6, int(end // 120) + 1))
        span = end / nsec if end else 1
        for i in range(nsec):
            sec = [x for x in allsent if i * span <= x[3] < (i + 1) * span or (i == nsec - 1 and x[3] >= end)]
            if not sec:
                continue
            f: dict[str, int] = {}
            for _sp, s, _o, _t in sec:
                for w in tp_words(s):
                    if w not in STOPWORDS and len(w) > 2:
                        f[w] = f.get(w, 0) + 1
            topics = [w for w, _ in sorted(f.items(), key=lambda kv: (-kv[1], kv[0]))[:3]]
            cands = [x for x in sec if 6 <= len(tp_words(x[1])) <= 40]
            best = sorted(sorted(cands, key=lambda x: -score(x[1]))[:2], key=lambda x: x[2])
            title = f"{fmt_time(i * span)}  " + (", ".join(topics) if topics else "Conversation")
            outline.append({"title": title, "points": [f"{sp}: {s}" for sp, s, _o, _t in best]})

    talk: dict[str, int] = {}
    for l in lines:
        talk[name(l.speaker)] = talk.get(name(l.speaker), 0) + len(tp_words(l.text))
    total = max(sum(talk.values()), 1)
    spk = sorted(talk.items(), key=lambda kv: -kv[1])[:4]
    topics = [w for w, _ in sorted(freq.items(), key=lambda kv: (-kv[1], kv[0]))[:6]]
    n = len(talk)
    summary = f"{n} {'person' if n == 1 else 'people'} talked"
    if spk:
        summary += ", mostly " + ", ".join(f"{k} ({round(v / total * 100)}%)" for k, v in spk)
    summary += "."
    if topics:
        summary += " Words that came up most: " + ", ".join(topics) + "."
    if actions:
        summary += f" {len(actions)} action item{'s' if len(actions) != 1 else ''}"
        summary += f" and {len(decisions)} decision{'s' if len(decisions) != 1 else ''}." if decisions else "."
    return Notes(summary=summary, outline=outline, actions=actions[:15], decisions=decisions[:10])


# ---------------------------------------------------------------------------------------------
# Store
# ---------------------------------------------------------------------------------------------


class MeetingStore:
    def __init__(self, root: Path):
        self.root = Path(root)
        self.root.mkdir(parents=True, exist_ok=True)

    def new_id(self) -> str:
        return dt.datetime.now().strftime("%Y%m%d-%H%M%S-") + uuid.uuid4().hex[:6]

    def folder(self, mid: str) -> Path:
        p = self.root / mid
        p.mkdir(parents=True, exist_ok=True)
        return p

    def save(self, m: Meeting) -> None:
        p = self.folder(m.id) / "meeting.json"
        d = asdict(m)
        d["lines"] = [asdict(l) if isinstance(l, Line) else l for l in m.lines]
        tmp = p.with_suffix(".tmp")
        tmp.write_text(json.dumps(d, indent=1, ensure_ascii=False), encoding="utf-8")
        tmp.replace(p)

    def load(self, mid: str) -> Meeting | None:
        p = self.root / mid / "meeting.json"
        try:
            d = json.loads(p.read_text(encoding="utf-8"))
            return Meeting(**{k: v for k, v in d.items() if k in Meeting.__dataclass_fields__})
        except Exception:  # noqa: BLE001
            log.exception("could not read %s", p)
            return None

    def all(self) -> list[Meeting]:
        out = []
        for p in sorted(self.root.glob("*/meeting.json"), reverse=True):
            m = self.load(p.parent.name)
            if m:
                out.append(m)
        out.sort(key=lambda m: -m.created)
        return out

    def delete(self, mid: str) -> None:
        shutil.rmtree(self.root / mid, ignore_errors=True)

    def search(self, query: str) -> list[tuple[Meeting, list[Line]]]:
        q = query.strip().lower()
        if not q:
            return []
        out = []
        for m in self.all():
            hits = [l for l in m.line_objs() if q in l.text.lower() or q in m.name(l.speaker).lower()]
            if hits or q in m.title.lower():
                out.append((m, hits))
        return out


def build_meeting(store: MeetingStore, title: str, created: float, audio: np.ndarray, sr: int, transcriber,
                  diar_root: Path | None, diarize: bool, sources: str, keep_audio: bool = True,
                  progress: Progress = None, num_threads: int = 2, mid: str | None = None,
                  num_speakers: int = 0, words_first: str = "auto") -> Meeting:
    t0 = time.time()
    lines, diarized = transcribe_meeting(audio, sr, transcriber, diar_root, diarize, progress, num_threads,
                                         num_speakers, words_first)
    m = Meeting(id=mid or store.new_id(), title=title, created=created, duration=round(audio.size / sr, 2),
                lines=lines, sources=sources, diarized=diarized)
    m.notes = asdict(make_notes(lines, m.name))
    m.process_seconds = round(time.time() - t0, 2)
    if keep_audio:
        write_wav(store.folder(m.id) / "audio.wav", resample(audio, sr, SR) if sr != SR else audio)
    store.save(m)
    return m


def refresh_notes(m: Meeting) -> None:
    m.notes = asdict(make_notes(m.line_objs(), m.name))


# ---------------------------------------------------------------------------------------------
# Export
# ---------------------------------------------------------------------------------------------


def to_markdown(m: Meeting) -> str:
    n = Notes(**m.notes) if m.notes else Notes()
    when = dt.datetime.fromtimestamp(m.created).strftime("%A %d %B %Y, %H:%M")
    out = [f"# {m.title}", "", f"{when} · {fmt_time(m.duration)} · {len({l.speaker for l in m.line_objs()})} speakers", ""]
    out += ["## Summary", "", n.summary or "(no notes)", ""]
    if n.outline:
        out += ["## Outline", ""]
        for sec in n.outline:
            out.append(f"- **{sec['title']}**")
            out += [f"  - {p}" for p in sec["points"]]
        out.append("")
    out += ["## Action items", ""]
    out += [f"- [ ] {a['task']} (owner: {a['owner']})" for a in n.actions] or ["- None found"]
    out += ["", "## Decisions", ""]
    out += [f"- {d}" for d in n.decisions] or ["- None found"]
    out += ["", "## Transcript", ""]
    for l in m.line_objs():
        out.append(f"**{m.name(l.speaker)}** [{fmt_time(l.start)}]: {l.text}  ")
    out += ["", "_Notes were picked from the transcript by rules on this PC (no AI, no cloud)._", ""]
    return "\n".join(out)


def to_html(m: Meeting) -> str:
    n = Notes(**m.notes) if m.notes else Notes()
    e = html.escape
    when = dt.datetime.fromtimestamp(m.created).strftime("%A %d %B %Y, %H:%M")
    parts = [
        "<html><head><meta charset='utf-8'><style>",
        "body{font-family:'Segoe UI',Arial,sans-serif;color:#111113;font-size:10.5pt}",
        "h1{font-size:20pt;margin:0 0 4px 0} h2{font-size:12.5pt;margin:16px 0 4px 0;"
        "border-bottom:1px solid #E8E8EB;padding-bottom:3px} .meta{color:#6B6B73}",
        ".spk{font-weight:600} .t{color:#707078} li{margin:2px 0}",
        "</style></head><body>",
        f"<h1>{e(m.title)}</h1><div class='meta'>{e(when)} · {fmt_time(m.duration)}</div>",
        f"<h2>Summary</h2><p>{e(n.summary)}</p>",
    ]
    if n.outline:
        parts.append("<h2>Outline</h2><ul>")
        for sec in n.outline:
            parts.append(f"<li><b>{e(sec['title'])}</b><ul>" + "".join(f"<li>{e(p)}</li>" for p in sec["points"]) + "</ul></li>")
        parts.append("</ul>")
    parts.append("<h2>Action items</h2><ul>" + ("".join(f"<li>{e(a['task'])} <span class='t'>({e(a['owner'])})</span></li>" for a in n.actions) or "<li>None found</li>") + "</ul>")
    parts.append("<h2>Decisions</h2><ul>" + ("".join(f"<li>{e(d)}</li>" for d in n.decisions) or "<li>None found</li>") + "</ul>")
    parts.append("<h2>Transcript</h2>")
    for l in m.line_objs():
        parts.append(f"<p><span class='spk'>{e(m.name(l.speaker))}</span> <span class='t'>{fmt_time(l.start)}</span><br>{e(l.text)}</p>")
    parts.append("<p class='t'>Notes were picked from the transcript by rules on this PC (no AI, no cloud).</p></body></html>")
    return "".join(parts)


def export_pdf(m: Meeting, path: Path) -> None:
    """Needs a QGuiApplication (the app has one; tests create an offscreen one)."""
    from PySide6.QtCore import QMarginsF
    from PySide6.QtGui import QPageLayout, QPageSize, QPdfWriter, QTextDocument

    w = QPdfWriter(str(path))
    w.setPageSize(QPageSize(QPageSize.PageSizeId.A4))
    w.setPageMargins(QMarginsF(16, 16, 16, 16), QPageLayout.Unit.Millimeter)
    w.setResolution(144)
    w.setTitle(m.title)
    w.setCreator("Scribe for Windows")
    doc = QTextDocument()
    doc.setHtml(to_html(m))
    doc.setPageSize(w.pageLayout().paintRectPixels(w.resolution()).size().toSizeF())
    doc.print_(w)


# ---------------------------------------------------------------------------------------------
# Scoring helpers for the self-test (synthetic 2-voice mix)
# ---------------------------------------------------------------------------------------------


def speaker_accuracy(truth: list[tuple[float, float, int]], lines: list[Line]) -> float:
    """Share of truth speech time whose hypothesis label (best one-to-one mapping) is right."""
    step = 0.1
    end = max([e for _s, e, _k in truth] + [l.end for l in lines] + [0])
    n = int(end / step) + 1
    ref = np.full(n, -1)
    hyp = np.full(n, -1)
    for s, e, k in truth:
        ref[int(s / step): int(e / step)] = k
    labels = sorted({l.speaker for l in lines})
    for l in lines:
        hyp[int(l.start / step): int(l.end / step)] = labels.index(l.speaker)
    mask = ref >= 0
    if not mask.any():
        return 0.0
    rk = sorted(set(ref[mask].tolist()))
    hk = list(range(len(labels)))
    best = 0
    import itertools

    for perm in itertools.permutations(hk, min(len(hk), len(rk))):
        mp = dict(zip(perm, rk))
        mapped = np.array([mp.get(h, -2) for h in hyp])
        best = max(best, int(np.sum(mapped[mask] == ref[mask])))
    return best / int(mask.sum())
