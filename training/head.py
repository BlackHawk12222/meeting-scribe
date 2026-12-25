#!/usr/bin/env python3
"""Train Chorus's head model: it hears what conditions you are in and picks the member to use.

    python3 head.py --ear ../Resources/Family/ear.onnx --voices voices/ --sounds sounds/ \
        --test-voices t/ --test-sounds ts/ --out ../Resources/Family/head.json

The ear (make_ear.py) turns each 0.975 s of sound into 1,024 numbers. The head takes their average
and their highest values over the recording and weighs them into one score per condition of
scenes.CONDITIONS. Sources/Scribe/Family/SceneHead.swift does the same sums.
It never sees words. Test voices and sounds must be people and recordings the training folders
don't have; made-up sounds are not used in the test.
Needs numpy, scipy, scikit-learn, onnxruntime.
"""
import argparse
import json
import os
from concurrent.futures import ProcessPoolExecutor

import numpy as np

import scenes

PIECE, EVERY = 15600, 12000


def pieces(x):
    """The voice at a fixed loudness, cut into the ear's piece size."""
    x = x * (0.1 / np.sqrt(scenes.speech_power(x)))
    x = np.pad(x, (0, max(0, PIECE - len(x)))).astype(np.float32)
    return [x[s:s + PIECE] for s in range(0, len(x) - PIECE + 1, EVERY)]


def make(job):
    voices, folder, count, seed, ear, made = job
    import onnxruntime
    o = onnxruntime.SessionOptions()
    o.intra_op_num_threads = 1
    ear = onnxruntime.InferenceSession(ear, o)
    if not made:
        scenes.MADE = {}
    sounds, rng = scenes.Sounds(folder), np.random.default_rng(seed)
    files = [os.path.join(voices, f) for f in sorted(os.listdir(voices)) if f.endswith(".wav")]
    X, y, db = [], [], []
    for i in range(count):
        name = list(scenes.CONDITIONS)[i % len(scenes.CONDITIONS)]
        a = rng.integers(len(files))
        v = []
        for j in range(2):
            v += [scenes.read_wav(files[(a + j) % len(files)]), np.zeros(int(scenes.SR * rng.uniform(0.05, 0.8)))]
        x, recipe = scenes.scene(np.concatenate(v)[:int(scenes.SR * rng.uniform(2, 6))], name, sounds, rng)
        e = np.concatenate([ear.run(None, {"sound": p})[0] for p in pieces(x)])
        X.append(np.r_[e.mean(0), e.max(0)])
        y.append(i % len(scenes.CONDITIONS))
        db.append(recipe["layers"][0]["voice_above_db"] if recipe["layers"] else 99)
    return np.array(X, np.float32), np.array(y), np.array(db)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    for n in ("ear", "voices", "sounds", "test-voices", "test-sounds", "out"):
        ap.add_argument("--" + n, required=True)
    ap.add_argument("--count", type=int, default=2400)
    ap.add_argument("--workers", type=int, default=3)
    a = ap.parse_args()
    each = a.count // (2 * a.workers)
    jobs = [(a.voices, a.sounds, each, s, a.ear, True) for s in range(2 * a.workers)]
    test = [(a.test_voices, a.test_sounds, 240, 900 + s, a.ear, False) for s in range(2)]
    with ProcessPoolExecutor(a.workers) as pool:
        got = list(pool.map(make, jobs + test))
    join = lambda g: [np.concatenate([p[k] for p in g]) for k in range(3)]
    (X, y, _), (Xt, yt, dbt) = join(got[:-2]), join(got[-2:])
    from sklearn.linear_model import LogisticRegression
    mean, std = X.mean(0), X.std(0) + 1e-3
    m = LogisticRegression(C=0.0003, max_iter=400).fit((X - mean) / std, y)
    w, b = m.coef_ / std, m.intercept_ - (m.coef_ / std) @ mean          # so the app needs no mean and std
    p = (Xt @ w.T + b).argmax(1)
    names = list(scenes.CONDITIONS)
    print(f"trained on {len(y)} scenes. New people, new recordings: {100 * (p == yt).mean():.1f}% right ({len(yt)} scenes)")
    for k, n in enumerate(names):
        print(f"  {n:9s}{100 * (p[yt == k] == k).mean():4.0f}%   heard as " + ", ".join(
            f"{names[j]} {int(c)}" for j, c in enumerate(np.bincount(p[yt == k], minlength=len(names))) if c))
    noisy = [names.index(n) for n in ("crowd", "steady", "outdoors", "wind")]
    print(f"  noise or no noise: {100 * (np.isin(p, noisy) == np.isin(yt, noisy)).mean():.1f}% right; loud noise "
          f"(under 6 dB) noticed: {100 * np.isin(p[dbt < 6], noisy).mean():.1f}%")
    r = lambda v: [float(f"{q:.4g}") for q in v]
    json.dump({"conditions": names, "test_accuracy": round(float((p == yt).mean()), 3), "w": [r(row) for row in w], "b": r(b)},
              open(a.out, "w"), separators=(",", ":"))
    print(f"wrote {a.out} ({os.path.getsize(a.out) // 1024} KB)")


if __name__ == "__main__":
    main()
