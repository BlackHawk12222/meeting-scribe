#!/usr/bin/env python3
"""Quick word-error check on the GPU machine, before converting to Core ML.

Compares the starting model and the fine-tuned one on the same clips:
    python eval_nemo.py --models nvidia/parakeet-tdt-0.6b-v2 runs/scribe-v1/scribe-parakeet.nemo \
        --manifest data/val_manifest.json --libri ../Tests/librispeech

--libri scores the same LibriSpeech clips as Scribe's scoreboard (case and punctuation ignored).
This is only a fast filter: the number that decides is the scoreboard in the app, on a real Mac.
"""

import argparse
import json
import os
import re

import jiwer
import nemo.collections.asr as nemo_asr


def norm(s):
    return re.sub(r"[^a-z0-9' ]+", " ", s.lower()).split()


def wer(refs, hyps):
    return jiwer.wer([" ".join(norm(r)) for r in refs], [" ".join(norm(h)) for h in hyps])


def load(name):
    if name.endswith(".nemo"):
        return nemo_asr.models.ASRModel.restore_from(name)
    return nemo_asr.models.ASRModel.from_pretrained(name)


def texts(out):
    return [o.text if hasattr(o, "text") else str(o) for o in out]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--models", nargs="+", required=True)
    ap.add_argument("--manifest", help="a NeMo manifest (e.g. data/val_manifest.json)")
    ap.add_argument("--libri", help="Scribe's Tests/librispeech folder (refs.json + WAVs)")
    ap.add_argument("--batch", type=int, default=16)
    args = ap.parse_args()

    sets = {}
    if args.manifest:
        rows = [json.loads(l) for l in open(args.manifest, encoding="utf-8") if l.strip()]
        sets["manifest"] = ([r["audio_filepath"] for r in rows], [r["text"] for r in rows])
    if args.libri:
        refs = json.load(open(os.path.join(args.libri, "refs.json")))
        names = sorted(refs)
        sets["librispeech"] = ([os.path.join(args.libri, n) for n in names], [refs[n] for n in names])

    for name in args.models:
        model = load(name)
        model.eval()
        for label, (files, refs) in sets.items():
            hyps = texts(model.transcribe(files, batch_size=args.batch))
            print(f"{os.path.basename(name):40s} {label:12s} WER {wer(refs, hyps) * 100:.2f}%  ({len(files)} clips)")


if __name__ == "__main__":
    main()
