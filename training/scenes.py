#!/usr/bin/env python3
"""Scene mixer: one main person speaking, plus whatever is going on around them.

Takes a clean voice clip and layers sounds on it, each with its own level, in a room, through a
microphone. The words don't change, so the clip keeps its transcript: that is what makes it
training data (and a fair before/after test).

One scene by hand:
    python3 scenes.py mix voice.wav out.wav --add wind:5 --add birds:12 --room 0.4 --mic phone
      --add NAME:DB    a sound and how far the voice sits ABOVE it, in dB (20 = faint, 0 = as loud
                       as the voice, -5 = louder than the voice). NAME is a made-up sound (below),
                       a folder in --sounds, or a WAV file.
      --room SECONDS   echo time (0.2 = furnished room, 0.6 = kitchen, 1.2 = hall)
      --mic NAME       laptop, phone, headset, far

Many scenes at once (every voice clip in every condition, with a manifest):
    python3 scenes.py batch --voices clips/ --sounds sounds/ --out data/scenes --per-clip 3

Made-up sounds need no files: wind, birds, hum, rain, traffic, hiss. Recorded ones are better where you
have them: put 16 kHz mono WAVs in sounds/<name>/ and that name uses the recordings instead.
Check each recording's license before training a model you will ship (training/README.md).
"""

import argparse
import json
import os
import wave

import numpy as np
from scipy.signal import butter, fftconvolve, lfilter, sosfilt

SR = 16_000

# The conditions the Scribe family knows, and the scenes each one is made of. Order matters: it is
# the head model's output order.
CONDITIONS = {
    "quiet": [],
    "wind": ["wind"],
    "outdoors": ["birds", "traffic", "street"],
    "crowd": ["crowd"],
    "steady": ["fan", "rain", "hum", "hiss"],      # one group: a loud fan and heavy rain fail the same way
    "echo": [],
}


# ---- files ----

def read_wav(path):
    with wave.open(path, "rb") as w:
        if w.getframerate() != SR or w.getnchannels() != 1 or w.getsampwidth() != 2:
            raise ValueError(f"{path}: need 16 kHz mono 16-bit WAV")
        return np.frombuffer(w.readframes(w.getnframes()), dtype="<i2").astype(np.float32) / 32768.0


def write_wav(path, x):
    with wave.open(path, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(SR)
        w.writeframes((np.clip(x, -1, 1) * 32767).astype("<i2").tobytes())


# ---- made-up sounds ----

def _band(x, lo, hi, order=2):
    if lo and hi:
        return sosfilt(butter(order, [lo, hi], "bandpass", fs=SR, output="sos"), x)
    return sosfilt(butter(order, lo or hi, "highpass" if lo else "lowpass", fs=SR, output="sos"), x)


def _slow(rng, n, seconds):
    """A smooth random curve around 0, changing about every `seconds`."""
    k = max(4, int(n / SR / seconds) + 4)
    return np.interp(np.linspace(0, k - 1, n), np.arange(k), rng.normal(size=k))


def wind(rng, n):
    """Air hitting the microphone: strong lows that come in gusts, with some rumble bursts."""
    x = _band(rng.normal(size=n), None, rng.uniform(90, 260), 1)
    x += 0.25 * _band(rng.normal(size=n), 200, rng.uniform(500, 1200), 1) * rng.uniform(0.2, 1)
    if rng.random() < 0.6:       # wind around the microphone, not into it: a howl that slides up and down
        f = rng.uniform(200, 900)
        howl = sum(_band(rng.normal(size=n), f * k, f * k * 1.25, 1) * np.exp(_slow(rng, n, rng.uniform(0.5, 2)))
                   for k in (1, 1.3, 1.7))
        x = x / x.std() * rng.uniform(0.02, 1) + howl / howl.std() + rng.uniform(0, 0.3) * rng.normal(size=n)
    gust = np.exp(rng.uniform(0.5, 1.1) * _slow(rng, n, rng.uniform(0.3, 1.2)))
    return x * gust


def birds(rng, n):
    """Chirps: short falling or rising whistles, in little phrases, over a faint outdoor hiss."""
    out = 0.01 * _band(rng.normal(size=n), 300, 3000, 1)
    t = 0
    while t < n:
        t += int(SR * rng.uniform(0.1, 1.2))
        f0, step = rng.uniform(2200, 6000), rng.uniform(0.06, 0.2)
        for _ in range(rng.integers(2, 9)):
            m = int(SR * rng.uniform(0.03, 0.14))
            if t + m >= n:
                return out
            f = f0 * (1 + np.linspace(0, rng.uniform(-0.35, 0.35), m) + 0.04 * np.sin(np.linspace(0, rng.uniform(5, 50), m)))
            out[t:t + m] += np.sin(2 * np.pi * np.cumsum(np.minimum(f, 7600)) / SR) * np.hanning(m) * rng.uniform(0.3, 1)
            t += m + int(SR * step)
    return out


def hum(rng, n):
    """A fan, fridge or air conditioner: mains tones plus steady air noise."""
    t = np.arange(n) / SR
    f = rng.choice([50, 60]) * rng.uniform(0.98, 1.02) * rng.choice([1, 2])
    x = sum(rng.uniform(0.2, 1) / k * np.sin(2 * np.pi * f * k * t + rng.uniform(0, 6)) for k in range(1, 9))
    return x + rng.uniform(0.5, 3) * _band(rng.normal(size=n), 80, rng.uniform(400, 3000), 1)


def rain(rng, n):
    """Steady hiss with drops."""
    x = _band(rng.normal(size=n), 700, 7000, 1)
    drops = (rng.random(n) < rng.uniform(0.0005, 0.004)) * rng.exponential(12, n)
    return x + lfilter([1], [1, -0.85], drops * rng.choice([-1, 1], n))


def traffic(rng, n):
    """Cars going past: low road noise that swells and fades, with a little engine tone."""
    x = _band(rng.normal(size=n), 30, rng.uniform(300, 1200), 1)
    f = rng.uniform(40, 120) * (1 + 0.05 * _slow(rng, n, 1.5))
    x = x / x.std() + rng.uniform(0, 1) * np.sign(np.sin(2 * np.pi * np.cumsum(f) / SR))
    return x * np.exp(0.6 * _slow(rng, n, rng.uniform(1, 3)))


def hiss(rng, n):
    return rng.normal(size=n)


MADE = {"wind": wind, "birds": birds, "hum": hum, "rain": rain, "traffic": traffic, "hiss": hiss}


class Sounds:
    """Recorded sounds from folders, made-up ones for the rest."""

    def __init__(self, folder=None):
        self.files, self.cache = {}, {}
        if folder:
            for name in sorted(os.listdir(folder)):
                d = os.path.join(folder, name)
                if os.path.isdir(d):
                    w = [os.path.join(d, f) for f in sorted(os.listdir(d)) if f.endswith(".wav")]
                    if w:
                        self.files[name] = w

    def has(self, name):
        return name in self.files or name in MADE or name.endswith(".wav")

    def get(self, name, rng, n):
        """`n` samples of the sound, starting somewhere random. Returns (audio, where it came from)."""
        use_made = name in MADE and (name not in self.files or rng.random() < 0.3)
        if name.endswith(".wav"):
            path = name
        elif use_made:
            return np.asarray(MADE[name](rng, n), dtype=np.float32), f"made:{name}"
        elif name in self.files:
            path = self.files[name][rng.integers(len(self.files[name]))]
        else:
            raise ValueError(f"no sound called '{name}' (made-up: {', '.join(MADE)}; recorded: {', '.join(self.files) or 'none'})")
        if path not in self.cache:
            self.cache[path] = read_wav(path)
        x = self.cache[path]
        if len(x) < n + 1:
            x = np.tile(x, n // max(len(x), 1) + 2)
        a = int(rng.integers(0, len(x) - n))
        return x[a:a + n], path


# ---- the mix ----

def speech_power(x):
    """Power of the talking parts only, so pauses don't make the voice look quieter than it is."""
    f = SR // 50
    p = np.array([np.mean(x[i:i + f] ** 2) for i in range(0, max(len(x) - f, 1), f)])
    loud = p[p > p.max() * 1e-3] if p.size else p
    return float(loud.mean()) if loud.size else 1e-10


def add(voice, sound, db):
    """The voice with `sound` mixed in so the voice sits `db` dB above it."""
    g = np.sqrt(speech_power(voice) / ((float(np.mean(sound ** 2)) + 1e-12) * 10 ** (db / 10)))
    return voice + g * sound


def room(x, seconds, rng, closeness=1.0):
    """Echo: the direct voice plus a decaying tail. Same length and level as the input."""
    n = int(SR * seconds)
    t = np.arange(n) / SR
    tail = _band(rng.normal(size=n), 150, 5000, 1) * np.exp(-6.9 * t / seconds)
    tail[:int(SR * 0.004)] = 0
    tail *= 1 / (closeness * np.sqrt(np.sum(tail ** 2)) + 1e-9)
    tail[0] = 1
    y = fftconvolve(x, tail)[:len(x)]
    return y * np.sqrt(speech_power(x) / speech_power(y))


def mic(x, name, rng):
    if name == "phone":          # an old phone line or a headset in call mode
        return _band(x, 300, 3400, 3)
    if name == "headset":
        return _band(x, 120, 7000, 1)
    if name == "far":            # across the room: quiet, dull, echoey
        return 0.25 * _band(room(x, 0.45, rng, 0.8), 100, 5000, 1)
    if name == "laptop":
        return _band(x, 90, None, 1)
    raise ValueError(f"no microphone called '{name}'")


def level(x, dbfs):
    x = x * 10 ** (dbfs / 20) / np.sqrt(speech_power(x) + 1e-12)
    peak = np.abs(x).max()
    return x * (0.98 / peak) if peak > 0.98 else x


def scene(voice, condition, sounds, rng, db=None):
    """One random scene of a condition. Returns (audio, recipe)."""
    recipe = {"condition": condition, "layers": []}
    x = voice
    if condition == "echo":
        recipe["room"] = round(float(rng.uniform(0.5, 1.4)), 2)
        x = room(x, recipe["room"], rng, float(rng.uniform(0.5, 1.0)))
    options = [s for s in CONDITIONS[condition] if sounds.has(s)]
    if options:
        name = options[rng.integers(len(options))]
        snr = float(rng.uniform(-3, 15)) if db is None else db
        s, src = sounds.get(name, rng, len(x))
        x = add(x, s, snr)
        recipe["layers"].append({"sound": name, "voice_above_db": round(snr, 1), "source": os.path.basename(src)})
    if condition in ("quiet", "echo"):       # no real room is silent
        x = add(x, hum(rng, len(x)), float(rng.uniform(28, 45)))
    recipe["dbfs"] = round(float(rng.uniform(-34, -16)), 1)
    return level(x, recipe["dbfs"]).astype(np.float32), recipe


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    m = sub.add_parser("mix")
    m.add_argument("voice")
    m.add_argument("out")
    m.add_argument("--add", action="append", default=[], metavar="NAME:DB")
    m.add_argument("--room", type=float, default=0)
    m.add_argument("--mic", choices=["laptop", "phone", "headset", "far"])
    m.add_argument("--sounds")
    m.add_argument("--seed", type=int, default=1)
    b = sub.add_parser("batch")
    b.add_argument("--voices", required=True, help="folder of clip.wav (+ clip.txt with the words)")
    b.add_argument("--sounds")
    b.add_argument("--out", required=True)
    b.add_argument("--per-clip", type=int, default=3, help="scenes per voice clip")
    b.add_argument("--seed", type=int, default=1)
    a = ap.parse_args()
    rng = np.random.default_rng(a.seed)
    sounds = Sounds(a.sounds)

    if a.cmd == "mix":
        x = read_wav(a.voice)
        if a.room:
            x = room(x, a.room, rng)
        dry = x
        for spec in a.add:
            name, _, db = spec.rpartition(":")
            s, _ = sounds.get(name, rng, len(x))
            x = x + (add(dry, s, float(db)) - dry)
        if a.mic:
            x = mic(x, a.mic, rng)
        write_wav(a.out, level(x, -22))
        print(f"wrote {a.out}")
        return

    os.makedirs(a.out, exist_ok=True)
    names = list(CONDITIONS)
    count = 0
    with open(os.path.join(a.out, "scenes.jsonl"), "w", encoding="utf-8") as f:
        for v in sorted(p for p in os.listdir(a.voices) if p.endswith(".wav")):
            x = read_wav(os.path.join(a.voices, v))
            txt = os.path.join(a.voices, v[:-4] + ".txt")
            text = open(txt, encoding="utf-8").read().strip() if os.path.exists(txt) else None
            for _ in range(a.per_clip):
                cond = names[count % len(names)]
                y, recipe = scene(x, cond, sounds, rng)
                path = os.path.abspath(os.path.join(a.out, f"{v[:-4]}_{count:06d}_{cond}.wav"))
                write_wav(path, y)
                if text and not os.path.exists(path[:-4] + ".txt"):
                    open(path[:-4] + ".txt", "w", encoding="utf-8").write(text)
                f.write(json.dumps({"audio_filepath": path, "duration": len(y) / SR, "text": text, **recipe}) + "\n")
                count += 1
    print(f"{count} scenes in {a.out}")


if __name__ == "__main__":
    main()
