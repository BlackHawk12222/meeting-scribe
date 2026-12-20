#!/usr/bin/env python3
"""Build NeMo training manifests for a Scribe speech model (see training/README.md).

Reads openly licensed speech you downloaded yourself and writes JSON-lines manifests:
    {"audio_filepath": "/abs/clip.wav", "duration": 3.42, "text": "Can you open it in Figma?"}

Sources (each optional, use any mix):
  --pairs DIR          a folder of clip.wav + clip.txt pairs (your own opted-in data, synthetic
                       vocabulary clips, AMI segments you cut, ...). 16 kHz mono WAV.
  --commonvoice DIR    an extracted Mozilla Common Voice English release (validated.tsv + clips/).
                       MP3 clips are converted to 16 kHz mono WAV with ffmpeg.
  --noise DIR          WAV noise files: a copy of some training clips is mixed with noise at a
                       random 0-20 dB SNR (the same idea as Scribe's NoisyBench).

Text is kept with its capitals and punctuation: Parakeet v2 writes punctuated, capitalized
text, and training on ALL-CAPS unpunctuated text (LibriSpeech style) teaches it to stop.

Never train on the scoreboard's test clips: anything whose file name is in
Tests/librispeech/refs.json is skipped, so the scoreboard stays a fair test.
"""

import argparse
import csv
import json
import os
import random
import subprocess
import sys
import wave

import numpy as np

SR = 16_000


def read_wav(path):
    with wave.open(path, "rb") as w:
        if w.getframerate() != SR or w.getnchannels() != 1 or w.getsampwidth() != 2:
            raise ValueError(f"{path}: need 16 kHz mono 16-bit WAV")
        return np.frombuffer(w.readframes(w.getnframes()), dtype=np.int16).astype(np.float32) / 32768.0


def write_wav(path, samples):
    pcm = (np.clip(samples, -1.0, 1.0) * 32767.0).astype(np.int16)
    with wave.open(path, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(SR)
        w.writeframes(pcm.tobytes())


def duration(path):
    with wave.open(path, "rb") as w:
        return w.getnframes() / float(w.getframerate())


def to_wav(src, dst):
    """Any audio file -> 16 kHz mono WAV with ffmpeg (needed for Common Voice MP3)."""
    subprocess.run(["ffmpeg", "-nostdin", "-loglevel", "error", "-y", "-i", src, "-ac", "1", "-ar", str(SR), dst],
                   check=True)


def from_pairs(folder, skip):
    for name in sorted(os.listdir(folder)):
        if not name.endswith(".wav") or name in skip:
            continue
        txt = os.path.join(folder, name[:-4] + ".txt")
        if not os.path.exists(txt):
            continue
        text = open(txt, encoding="utf-8").read().strip()
        if text:
            path = os.path.abspath(os.path.join(folder, name))
            yield {"audio_filepath": path, "duration": duration(path), "text": text}


def from_commonvoice(folder, out_dir, limit):
    tsv = os.path.join(folder, "validated.tsv")
    os.makedirs(out_dir, exist_ok=True)
    with open(tsv, encoding="utf-8") as f:
        rows = list(csv.DictReader(f, delimiter="\t", quoting=csv.QUOTE_NONE))
    random.shuffle(rows)
    for row in rows[:limit] if limit else rows:
        text = (row.get("sentence") or "").strip()
        if not text:
            continue
        src = os.path.join(folder, "clips", row["path"])
        dst = os.path.abspath(os.path.join(out_dir, os.path.splitext(row["path"])[0] + ".wav"))
        if not os.path.exists(dst):
            try:
                to_wav(src, dst)
            except (subprocess.CalledProcessError, FileNotFoundError) as e:
                print(f"skip {src}: {e}", file=sys.stderr)
                continue
        yield {"audio_filepath": dst, "duration": duration(dst), "text": text}


def add_noise(items, noise_dir, out_dir, share):
    noises = [read_wav(os.path.join(noise_dir, n)) for n in sorted(os.listdir(noise_dir)) if n.endswith(".wav")]
    if not noises:
        return []
    os.makedirs(out_dir, exist_ok=True)
    out = []
    for i, it in enumerate(random.sample(items, int(len(items) * share))):
        x = read_wav(it["audio_filepath"])
        n = random.choice(noises)
        if len(n) < len(x):
            n = np.tile(n, len(x) // len(n) + 1)
        start = random.randint(0, len(n) - len(x))
        n = n[start:start + len(x)]
        snr = random.uniform(0.0, 20.0)
        ps, pn = float(np.mean(x ** 2)) + 1e-10, float(np.mean(n ** 2)) + 1e-10
        y = x + n * np.sqrt(ps / (pn * 10 ** (snr / 10)))
        path = os.path.abspath(os.path.join(out_dir, f"noisy_{i:06d}.wav"))
        write_wav(path, y)
        out.append({"audio_filepath": path, "duration": it["duration"], "text": it["text"]})
    return out


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--pairs", action="append", default=[], help="folder of clip.wav + clip.txt (repeatable)")
    ap.add_argument("--commonvoice", help="extracted Common Voice English folder")
    ap.add_argument("--commonvoice-limit", type=int, default=0, help="at most this many Common Voice clips (0 = all)")
    ap.add_argument("--noise", help="folder of WAV noise files")
    ap.add_argument("--noisy-share", type=float, default=0.3, help="share of clips to copy with noise")
    ap.add_argument("--out", default="data", help="output folder for manifests and converted audio")
    ap.add_argument("--val-share", type=float, default=0.02)
    ap.add_argument("--max-seconds", type=float, default=20.0, help="drop clips longer than this")
    ap.add_argument("--seed", type=int, default=1)
    args = ap.parse_args()
    random.seed(args.seed)

    refs = os.path.join(os.path.dirname(__file__), "..", "Tests", "librispeech", "refs.json")
    skip = set(json.load(open(refs))) if os.path.exists(refs) else set()

    items = []
    for folder in args.pairs:
        items += list(from_pairs(folder, skip))
    if args.commonvoice:
        items += list(from_commonvoice(args.commonvoice, os.path.join(args.out, "cv_wav"), args.commonvoice_limit))
    items = [it for it in items if 0.3 <= it["duration"] <= args.max_seconds
             and os.path.basename(it["audio_filepath"]) not in skip]
    if not items:
        sys.exit("no clips found: give --pairs and/or --commonvoice")

    random.shuffle(items)
    n_val = max(1, int(len(items) * args.val_share))
    val, train = items[:n_val], items[n_val:]
    if args.noise:
        train += add_noise(train, args.noise, os.path.join(args.out, "noisy_wav"), args.noisy_share)
        random.shuffle(train)

    os.makedirs(args.out, exist_ok=True)
    for name, rows in (("train", train), ("val", val)):
        with open(os.path.join(args.out, f"{name}_manifest.json"), "w", encoding="utf-8") as f:
            for r in rows:
                f.write(json.dumps(r, ensure_ascii=False) + "\n")
    hours = sum(r["duration"] for r in train) / 3600
    print(f"train: {len(train)} clips, {hours:.1f} h · val: {len(val)} clips · written to {args.out}/")


if __name__ == "__main__":
    main()
