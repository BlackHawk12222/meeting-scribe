"""Self-tests that need the real speech models. Used by CI (`Scribe.exe --selftest-suite ...` on the
packaged app, and `python -m scribe.selftest ...` from source).

    wer      LibriSpeech clips (Tests/librispeech, refs.json): WER and real-time factor
    meeting  synthetic two-voice mix (LibriSpeech speakers 3575 and 8224 taking turns):
             speakers found, speaker-time accuracy, WER, notes, Markdown + PDF export
Results are printed as key=value lines and written as JSON when --out is given.
"""
from __future__ import annotations

import argparse
import json
import re
import sys
import tempfile
import time
from pathlib import Path

import numpy as np

from . import meetings
from .model import Transcriber, model_path, read_wav


def _print(s: str) -> None:
    if sys.stdout is not None:  # the windowed exe has no stdout
        print(s, flush=True)


def norm_words(s: str) -> list[str]:
    s = s.lower().replace("-", " ")
    return re.sub(r"[^a-z0-9' ]+", " ", s).split()


# British/American spellings in LibriSpeech refs vs Parakeet output; counted as equal.
EQUIV = {"colour": "color", "colours": "colors", "grey": "gray", "honour": "honor", "favour": "favor",
         "mr": "mister", "mrs": "missus", "labour": "labor", "neighbour": "neighbor"}


def canon(ws):
    return [EQUIV.get(w, w) for w in ws]


def edit_ops(ref, hyp) -> int:
    d = list(range(len(hyp) + 1))
    for i, r in enumerate(ref, 1):
        prev, d[0] = d[0], i
        for j, h in enumerate(hyp, 1):
            cur = min(d[j] + 1, d[j - 1] + 1, prev + (r != h))
            prev, d[j] = d[j], cur
    return d[len(hyp)]


def wer_suite(tr: Transcriber, clips_dir: Path, limit: int) -> dict:
    refs = json.loads((clips_dir / "refs.json").read_text(encoding="utf-8"))
    names = sorted(refs)[:limit]
    errs = nref = 0
    audio_s = dec_s = 0.0
    worst = []
    for n in names:
        a, sr = read_wav(clips_dir / n)
        t0 = time.time()
        hyp = tr.transcribe(a, sr)
        dec_s += time.time() - t0
        audio_s += a.size / sr
        r, h = canon(norm_words(refs[n])), canon(norm_words(hyp))
        e = edit_ops(r, h)
        errs += e
        nref += len(r)
        worst.append((e / max(len(r), 1), n, hyp))
    worst.sort(reverse=True)
    return {"clips": len(names), "ref_words": nref, "errors": errs, "wer": round(errs / max(nref, 1), 4),
            "audio_seconds": round(audio_s, 1), "decode_seconds": round(dec_s, 2),
            "rtf": round(dec_s / max(audio_s, 1e-6), 4), "worst": [w[1:] for w in worst[:3]]}


SPEAKER_A = ["ls_3575-170457-0019.wav", "ls_3575-170457-0035.wav", "ls_3575-170457-0043.wav"]
SPEAKER_B = ["ls_8224-274381-0015.wav", "ls_8224-274384-0012.wav"]


def synthetic_mix(clips_dir: Path, gap: float = 0.9):
    refs = json.loads((clips_dir / "refs.json").read_text(encoding="utf-8"))
    order = [(SPEAKER_A[0], 0), (SPEAKER_B[0], 1), (SPEAKER_A[1], 0), (SPEAKER_B[1], 1), (SPEAKER_A[2], 0)]
    parts, truth, text, t = [], [], [], 0.0
    for name, k in order:
        a, sr = read_wav(clips_dir / name)
        assert sr == 16000
        a = a * (0.9 if k == 0 else 0.7)
        parts += [a, np.zeros(int(gap * sr), np.float32)]
        truth.append((t, t + a.size / sr, k))
        text.append(refs[name])
        t += a.size / sr + gap
    return np.concatenate(parts), truth, " ".join(text)


def meeting_suite(tr: Transcriber, clips_dir: Path, diar_root: Path, threads: int) -> dict:
    audio, truth, ref_text = synthetic_mix(clips_dir)
    tmp = Path(tempfile.mkdtemp(prefix="scribe-meet-"))
    store = meetings.MeetingStore(tmp / "meetings")
    t0 = time.time()
    m = meetings.build_meeting(store, "Synthetic two-voice test", time.time(), audio, 16000, tr, diar_root,
                               True, "synthetic mix", keep_audio=False, num_threads=threads)
    total = time.time() - t0
    lines = m.line_objs()
    hyp_text = " ".join(l.text for l in lines)
    r, h = canon(norm_words(ref_text)), canon(norm_words(hyp_text))
    acc = meetings.speaker_accuracy(truth, lines)
    md = meetings.to_markdown(m)
    (tmp / "meeting.md").write_text(md, encoding="utf-8")
    pdf_ok = False
    pdf_bytes = 0
    try:
        from PySide6.QtGui import QGuiApplication

        _app = QGuiApplication.instance() or QGuiApplication(["selftest"])
        meetings.export_pdf(m, tmp / "meeting.pdf")
        pdf_bytes = (tmp / "meeting.pdf").stat().st_size
        pdf_ok = pdf_bytes > 1000 and (tmp / "meeting.pdf").read_bytes()[:5] == b"%PDF-"
    except Exception as e:  # noqa: BLE001
        _print(f"pdf export failed: {e}")
    hits = store.search("the")
    (tmp / "meeting.json").write_text(json.dumps({"truth": truth}), encoding="utf-8")
    res_paths = {"meeting_json": str(store.root / m.id / "meeting.json"), "markdown": str(tmp / "meeting.md"),
                 "pdf": str(tmp / "meeting.pdf")}
    return {
        "audio_seconds": round(audio.size / 16000, 1), "process_seconds": round(total, 2),
        "rtf": round(total / (audio.size / 16000), 4), "diarized": m.diarized,
        "speakers_true": 2, "speakers_found": len({l.speaker for l in lines}),
        "speaker_time_accuracy": round(acc, 4), "lines": len(lines),
        "wer": round(edit_ops(r, h) / max(len(r), 1), 4),
        "notes_summary": m.notes.get("summary", ""), "outline_sections": len(m.notes.get("outline", [])),
        "actions": len(m.notes.get("actions", [])), "markdown_bytes": len(md.encode()),
        "pdf_ok": pdf_ok, "pdf_bytes": pdf_bytes, "search_hits": len(hits), "files": res_paths,
    }


def main(argv=None) -> int:
    p = argparse.ArgumentParser(prog="Scribe --selftest-suite", allow_abbrev=False)
    p.add_argument("--models", required=True, help="folder with the ASR model folder")
    p.add_argument("--speaker-models", default=None, help="folder with the speaker models (default: --models)")
    p.add_argument("--clips", required=True, help="Tests/librispeech folder")
    p.add_argument("--wer-limit", type=int, default=12)
    p.add_argument("--max-wer", type=float, default=0.08)
    p.add_argument("--threads", type=int, default=2)
    p.add_argument("--only", choices=["wer", "meeting"], default=None)
    p.add_argument("--out")
    a = p.parse_args(argv)
    models = Path(a.models)
    clips = Path(a.clips)
    t0 = time.time()
    tr = Transcriber(model_path(models), a.threads)
    res: dict = {"model_load_seconds": round(time.time() - t0, 2), "threads": a.threads}
    ok = True
    if a.only in (None, "wer"):
        res["wer_suite"] = w = wer_suite(tr, clips, a.wer_limit)
        _print(f"WER {w['wer']:.4f} on {w['clips']} clips ({w['ref_words']} words), RTF {w['rtf']}")
        ok &= w["wer"] <= a.max_wer
    if a.only in (None, "meeting"):
        res["meeting_suite"] = m = meeting_suite(tr, clips, Path(a.speaker_models) if a.speaker_models else models,
                                                a.threads)
        _print(json.dumps(m, indent=1))
        ok &= m["lines"] > 0 and m["wer"] <= 0.15 and m["pdf_ok"] and m["markdown_bytes"] > 200
        ok &= (not m["diarized"]) or m["speakers_found"] >= 2
        res["diarization_pass"] = bool(m["diarized"] and m["speakers_found"] == 2 and m["speaker_time_accuracy"] >= 0.8)
    res["pass"] = bool(ok)
    if a.out:
        Path(a.out).write_text(json.dumps(res, indent=1), encoding="utf-8")
    _print("PASS" if ok else "FAIL")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
