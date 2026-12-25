#!/usr/bin/env python3
"""Train the rule that tells you from someone else in the room (Family/MicProfile.swift).

    python3 mic_rule.py train --voices voices/ --out ../Resources/Family/voice.json
    python3 mic_rule.py cut in.wav out.wav --rule voice.json [--mine my1.wav my2.wav ...]

Voices: folder of clips whose names start with a 4-letter speaker id (VCTK: p225_001.wav).
It makes conversations: you, then another person further from the microphone while you pause, then
you again, with random loudness, rooms and distances, and you moving closer and further. Each second is compared with your profile (from other clips
of yours) and with how you sound in that recording; a 16-unit network learns to say who it is.
`looks` and `inputs` must stay the same as in MicProfile.swift and Spectrum.swift.
Needs numpy, scipy, scikit-learn.
"""
import argparse
import glob
import json
import os

import numpy as np

import scenes

EDGES = [0, 60, 100, 150, 200, 300, 400, 510, 630, 770, 920, 1080, 1270, 1480, 1720, 2000, 2320, 2700, 3150,
         3700, 4400, 5300, 6400, 8000]
FFT, HOP, LOOK, STEP = 512, 256, 62, 15
HANN = 0.5 - 0.5 * np.cos(2 * np.pi * np.arange(FFT) / FFT)
BANDS = []
for lo, hi in zip(EDGES, EDGES[1:]):
    a = int(np.ceil(lo / (scenes.SR / FFT)))
    BANDS.append((a, max(a + 1, int(np.ceil(hi / (scenes.SR / FFT))))))
SURE, SHORTEST, GAP_DB = 0.8, 5, 26


def spectrum(x):
    x = np.pad(x, (0, max(0, FFT - len(x))))
    n = 1 + (len(x) - FFT) // HOP
    p = np.abs(np.fft.rfft(np.stack([x[i * HOP:i * HOP + FFT] for i in range(n)]) * HANN, axis=1)) ** 2 / FFT
    return np.stack([p[:, a:b].mean(1) for a, b in BANDS], 1), 10 * np.log10(p.mean(1) + 1e-10)


def looks(x):
    power, loud = spectrum(x)
    rows = []
    for s in range(0, max(1, len(loud) - LOOK + 1), STEP):
        p, t = power[s:s + LOOK], loud[s:s + LOOK]
        ok = t > t.max() - 25
        db = 10 * np.log10(p[ok].mean(0) + 1e-10)
        d = np.sort(t[4:] - t[:-4]) if len(t) > 4 else np.zeros(1)
        rows.append(np.r_[10 * np.log10((10 ** (t[ok] / 10)).mean() + 1e-12), db - db.mean(),
                          np.percentile(t, 95) - np.percentile(t, 10), d[int(0.05 * len(d))], d[int(0.15 * len(d))]])
    return np.array(rows), np.percentile(loud, 95) - np.percentile(loud, 8)


def here(rows):
    return np.median(rows[rows[:, 0] > np.percentile(rows[:, 0], 90) - 5], 0)


def profile(clips):
    """What MicProfile.learn ends up with after these dictations."""
    return np.mean([here(looks(c)[0]) for c in clips], 0)


def inputs(rows, mine=None):
    now = here(rows)
    mix = now if mine is None else 0.6 * now + 0.4 * mine if now[0] > mine[0] - 12 else mine
    out = []
    for c in (mix, now):
        d = rows - c
        out += [d[:, 0], np.sqrt((d[:, 1:24] ** 2).mean(1)), d[:, 18:24].mean(1), d[:, 1:5].mean(1),
                d[:, 8:14].mean(1), d[:, 24], d[:, 25], d[:, 26]]
    return np.stack(out, 1)


def answer(rule, f):
    h = np.maximum(0, (f - np.array(rule["mean"])) / np.array(rule["std"]) @ np.array(rule["w1"]) + np.array(rule["b1"]))
    return 1 / (1 + np.exp(-(h @ np.array(rule["w2"]) + rule["b2"])))


def others(rule, x, mine=None):
    """Stretches of samples where someone else talks: the same steps as VoiceLooks.others."""
    rows, gap = looks(x)
    if len(rows) <= 4 or gap < GAP_DB:
        return []
    p = answer(rule, inputs(rows, mine))
    p[rows[:, 0] - np.percentile(rows[:, 0], 90) < -24] = np.nan
    bad, out, cut, i = np.nan_to_num(p, nan=0.5) >= 0.5, [], 0, 0
    mid = lambda k: k * STEP * HOP + 8000
    while i < len(p):
        if not bad[i]:
            i += 1
            continue
        j = i
        while j < len(p) and bad[j]:
            j += 1
        v = p[i:j][~np.isnan(p[i:j])]
        if len(v) >= SHORTEST and v.mean() > rule["sure"]:
            a, b = 0 if i == 0 else mid(i) - 2000, len(x) if j == len(p) else min(len(x), mid(j - 1) + 2000)
            if b - a >= 16000:
                out.append((a, b))
                cut += len(v)
        i = j
    return [] if cut * 2 > (~np.isnan(p)).sum() else out


def talk(by, rng):
    names = sorted(by)
    a, b = rng.choice(len(names), 2, replace=False)
    A, B = by[names[a]], by[names[b]]
    r = rng.permutation(len(A))
    usual = rng.uniform(-34, -16)
    mine = profile([scenes.level(scenes.read_wav(A[r[k]]), usual + rng.uniform(-3, 3)) for k in range(4)])
    now = usual + rng.uniform(-6, 4)
    # People lean in and back: one of your sentences may be up to 11 dB louder or quieter.
    move = [0.0, 0.0, 0.0]
    if rng.random() < 0.6:
        move[rng.integers(3)] = rng.uniform(-11, 11)
    me = [scenes.level(scenes.read_wav(A[r[4 + k]]), now + move[k] + rng.uniform(-2, 2)) for k in range(3)]
    if rng.random() < 0.35:
        t = rng.uniform(0.4, 1.3)
        me = [scenes.room(m, t, rng, 1) for m in me]
    o = scenes.room(scenes.read_wav(B[rng.integers(len(B))]), rng.uniform(0.2, 0.9), rng, rng.uniform(0.5, 1.6))
    parts = [(me[0], 0), (scenes.level(o, now - rng.uniform(2, 16)), 1), (me[1], 0), (me[2], 0)]
    if rng.random() < 0.35:
        parts.pop(1)
    x = np.concatenate([s for s, _ in parts])
    who = np.concatenate([np.full(len(s), k) for s, k in parts])
    x = x + rng.normal(size=len(x)) * 10 ** ((now - rng.uniform(28, 45)) / 20)
    rows, _ = looks(x)
    y = who[np.minimum(np.arange(len(rows)) * STEP * HOP + 8000, len(who) - 1)]
    ok = rows[:, 0] > np.percentile(rows[:, 0], 90) - 24
    return inputs(rows, mine if rng.random() < 0.8 else None)[ok], y[ok]


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    t = sub.add_parser("train")
    t.add_argument("--voices", required=True)
    t.add_argument("--out", required=True)
    t.add_argument("--talks", type=int, default=900)
    c = sub.add_parser("cut")
    c.add_argument("input")
    c.add_argument("output")
    c.add_argument("--rule", required=True)
    c.add_argument("--mine", nargs="*", default=[])
    a = ap.parse_args()
    if a.cmd == "cut":
        x = scenes.read_wav(a.input)
        mine = profile([scenes.read_wav(m) for m in a.mine]) if a.mine else None
        for s, e in others(json.load(open(a.rule)), x, mine):
            print(f"someone else: {s / scenes.SR:.1f}-{e / scenes.SR:.1f} s")
            x[s:e] = 0
        scenes.write_wav(a.output, x)
        return
    from sklearn.neural_network import MLPClassifier
    by = {}
    for v in sorted(glob.glob(os.path.join(a.voices, "*.wav"))):
        by.setdefault(os.path.basename(v)[:4], []).append(v)
    by = {k: v for k, v in by.items() if len(v) >= 7}
    rng = np.random.default_rng(1)
    got = [talk(by, rng) for _ in range(a.talks)]
    X, y = np.concatenate([g[0] for g in got]), np.concatenate([g[1] for g in got])
    mean, std = X.mean(0), X.std(0) + 1e-6
    m = MLPClassifier((16,), alpha=0.3, max_iter=60, random_state=1).fit((X - mean) / std, y)
    r = lambda v: np.round(v, 5).tolist()
    json.dump({"mean": r(mean), "std": r(std), "w1": r(m.coefs_[0]), "b1": r(m.intercepts_[0]),
               "w2": r(m.coefs_[1][:, 0]), "b2": round(float(m.intercepts_[1][0]), 5), "sure": SURE}, open(a.out, "w"))
    print(f"{len(y)} seconds from {a.talks} talks, {100 * m.score((X - mean) / std, y):.1f}% right on them; wrote {a.out}")


if __name__ == "__main__":
    main()
