# Benchmarks — what was actually measured

Rule: every number says where it was measured. **Nothing here was measured on a real Mac yet.**
Three places numbers come from:
- **Sandbox** = Hark's Linux box (aarch64, 2 vCPU, no Apple hardware, no Xcode). ONNX models on CPU.
- **Runner** = GitHub Actions `macos-15` runner: `Apple M1 (Virtual)`, 3 cores, 7 GB RAM, macOS 15.8.2,
  Xcode 26.3 / macOS 26.2 SDK. A virtual Mac with no (or limited) Neural Engine/GPU — speeds are a floor.
- **Expected on a real Mac** = FluidAudio's own published numbers (M4 Pro / M5 Pro). Not verified by us.

## Scoreboard (one table per release)

`--suite scoreboard` (Sources/Scribe/SelfTest/Scoreboard.swift) runs the real dictation path over
fixed clips and prints one table: word error on LibriSpeech test-clean (model output and final
text), the same clips in crowd noise at 10 and 5 dB (synthetic), names and app words spoken by a
macOS `say` voice with and without names from People (synthetic), and release-to-text speed
(runner: a floor, not a real Mac). `--asr-dir` adds a column for a candidate model, such as a
fine-tuned Scribe model (training/README.md). Run it with:

    gh workflow run build.yml --ref <branch> -f selftest=scoreboard

First run: 2026-12-20, run 50582180011, commit d32db85, GitHub Actions `macos-26` runner (virtual Mac, no
Neural Engine). All rows runner; names rows synthetic (say voice Samantha); noisy rows synthetic mixes.

| Group | Measure | Parakeet v2 (shipping) | Measured on |
| --- | --- | --- | --- |
| Clean speech | Word error, model output | 1.46 % | runner; 40 LibriSpeech test-clean clips |
| Clean speech | Word error, final text | 1.46 % | runner; same clips, after fix-ups and clean-up |
| Noisy room | Word error at 10 dB | 0.78 % | runner; synthetic mix, first 20 clips + crowd noise |
| Noisy room | Word error at 5 dB | 2.59 % | runner; synthetic mix, first 20 clips + crowd noise |
| Names and app words | Spelled right, word list only | 9 of 10 | runner; synthetic, say voice Samantha |
| Names and app words | Spelled right, with names from People | 9 of 10 | runner; synthetic, say voice Samantha |
| Speed | Release to text, median | 270 ms | runner (no Neural Engine): a floor, not a real Mac |
| Speed | Release to text, 95th percentile | 483 ms | runner (no Neural Engine): a floor, not a real Mac |
| Accents | Word error | not measured yet | needs accented clips in Tests/ |
| Meetings | Who spoke when | not measured yet | full suite measures speakers |

Reading it:
- The noisy rows use only the first 20 clips and clean uses all 40, so this run's clean and noisy numbers don't
  compare. Later runs add "Word error, no noise (same 20 clips)" to fix that.
- Names from People made no difference here: the one miss, "Priya" heard as "Pridaya", isn't fixed because
  near-miss repair only applies to names of 6+ letters. Fixed in the next run (below).

Second run: 2026-12-23, run 51425296443, commit 3fb191f, same runner type. Adds a short-name repair: a heard
word that isn't a real English word, starts with the same letter and is 1 letter off a 3-5 letter name from
People (2 off for 5 letters) becomes that name. All rows runner; names rows synthetic; noisy rows synthetic.

| Group | Measure | Parakeet v2 (shipping) | Measured on |
| --- | --- | --- | --- |
| Clean speech | Word error, model output | 1.46 % | runner; 40 LibriSpeech test-clean clips |
| Clean speech | Word error, final text | 1.46 % | runner; same clips, after fix-ups and clean-up |
| Noisy room | Word error, no noise (same 20 clips) | 1.55 % | runner; the 20 clips the noisy rows use |
| Noisy room | Word error at 10 dB | 0.78 % | runner; synthetic mix, 20 clips + crowd noise |
| Noisy room | Word error at 5 dB | 2.59 % | runner; synthetic mix, 20 clips + crowd noise |
| Names and app words | Spelled right, word list only | 9 of 10 | runner; synthetic, say voice Samantha |
| Names and app words | Spelled right, with names from People | 10 of 10 | runner; synthetic, say voice Samantha |
| Speed | Release to text, median | 408 ms | runner (no Neural Engine): a floor, not a real Mac |
| Speed | Release to text, 95th percentile | 705 ms | runner (no Neural Engine): a floor, not a real Mac |
| Accents | Word error | not measured yet | needs accented clips in Tests/ |
| Meetings | Who spoke when | not measured yet | full suite measures speakers |

Reading it:
- Names with People: 10 of 10, up from 9 ("Pridaya" now becomes "Priya"). Clean word error didn't change
  (1.46 %), so the repair didn't hurt the LibriSpeech clips. Ten names is a small, synthetic test.
- 10 dB noise scored better than no noise on the same 20 clips (0.78 % vs 1.55 %). That's a handful of words
  either way on ~350 words, so read it as "about the same", not "noise helps".
- Speed is slower than the first run (408 vs 270 ms median). The word repair is text-only and tiny; this is
  most likely a slower runner. Speed on a runner varies run to run; only a real Mac settles it.


## 0.9.2 model updates (GitHub Actions macOS runner = virtual Mac, no Neural Engine; run 49039615853)

All numbers below are runner numbers from one run of the targeted self-test (SelfTest092), not a real Mac.

- **FluidAudio 0.18.3 → 0.18.7**: dictation accuracy guard (Parakeet v2, 40 LibriSpeech test-clean clips, 753 words,
  real speech) **1.73 % WER = baseline 1.73 %** (13 edits). Kept.
- **Speaker vectors, WeSpeaker vs CAM++ v2** (AMI ES2004a, first 300 s, real meeting; diarized once, then each model):

  | | WeSpeaker | CAM++ v2 |
  |---|---|---|
  | DER, diarizer turns (same for both: FluidAudio's VBx clusters on WeSpeaker) | 19.23 % | 19.23 % |
  | DER after words-first (assigns missed speech by voice) | 18.46 % | 17.80 % |
  | …confusion (seconds) | 4.53 | 3.50 |
  | Same crowd noise at 5 dB SNR, DER after words-first | 60.31 % | 60.31 % |
  | Mean cosine same / different speaker (10 clean reference turns) | 0.70 / 0.01 | 0.77 / 0.29 |
  | ms per turn (first CAM++ call includes its load) | 29 | 671 (37 in noise pass) |

  Decision: **WeSpeaker stays the default.** CAM++ is 0.66 points lower on the clean clip (about 1 s less confusion) but
  equal under noise, it is one 300 s clip, and its different-speaker cosines (~0.29) sit much closer to the naming
  thresholds (0.40 / 0.55, tuned on WeSpeaker), so switching would need re-tuned thresholds and rebuilt voiceprints.
  CAM++ v2 stays as a hidden option (`speakerEmbeddingModel = campplus-v2`), not used unless turned on.
- **Decode-time "Boost my words" for Parakeet v3** (no CTC model; uncommon terms only): LibriSpeech WER 2.39 % with and
  without (753 words, real speech), default-term hits 4/6 with and without, 0 terms inserted into "false friend"
  sentences either way (term sentences are synthetic `say` voices). As good, no measured gain; kept on for v3-family
  models only (v2, the default, ignores it).

## P. Scribe 0.8.2 dictation starts listening on press — 2026-12-02

[Targeted run 46994252711](https://github.com/BlackHawk12222/meeting-scribe/actions/runs/46994252711)
(commit `a83b090`) on a GitHub Actions `macos-26-arm64` runner: Apple M1 (Virtual), no Neural
Engine, macOS 26.7.2, Xcode 26.6. Its input is "Apple Virtual Sound Device" (48 kHz × 2 ch).
**Runner / virtual Mac numbers only; no real-Mac microphone latency was measured.**

**Real engine on the runner's virtual input** (MicCapture + AVAudioEngine, engine prepared first):

| Press | press→capture-started | press→first buffer |
|---|---:|---:|
| Cold (engine stopped), 3 presses | 52 / 36 / 33 ms | 152 / 141 / 139 ms |
| Within the 0.5 s test linger, 3 presses | 30 / 3 / 1 ms | 137 / 65 / 89 ms (+ 0 / 104 / 293 ms pre-roll) |

The virtual device delivers ~100 ms buffers, so "first buffer" is mostly one buffer's length.
The older startup check (`dictation_startup.press_to_mic_running_ms`, press → start completion on
the main thread) read [52, 17] ms in this run vs [535, 33] ms in the 0.8.1 run 46810299893.
Configuration change mid-take (engine stopped + AVAudioEngineConfigurationChange posted, as macOS
does): the tap was rebuilt and restarted in 54 ms and audio kept coming (0.8.1 left the take silent).

**Fake mic** (same MicCapture code on a pretend 16 kHz mic; measures Scribe's own path only):
warm press→capture-started 0 ms, first buffer 7 ms, no rebuild at the press; config change mid-take
0.25 ms of audio lost; config change while idle → rebuilt before the press; dead USB default →
restart at 250 ms, built-in fallback, first audio at 1128 ms, next press 17 ms on the built-in mic;
every mic dead → "No microphone sound" at 1875 ms; Bluetooth waking 1.5 s → no restart, first audio
1510 ms, mic released at once; linger → 400 ms pre-roll, no gap, mic off after the linger;
30 rapid press/release cycles (with and without linger) → the next take complete, no gap, mic off;
USB mic unplugged mid-take → switched to the built-in mic, 0.4 ms lost.
## O. Scribe 0.9 preview: Only my voice (bigger test), accuracy guard baseline — 2026-12-01

Where: GitHub Actions `macos-26` runner, **Apple M1 (Virtual)**, 3 cores, 7 GB RAM, no Neural
Engine, macOS 26.7.2, Xcode 26.6. Not a real Mac. Speech model: Parakeet v2 (the default).
[Targeted run 46812620149](https://github.com/BlackHawk12222/meeting-scribe/actions/runs/46812620149)
(commit `1c09e6e`, no baseline yet: the guard recorded it) and
[targeted run 46814833934](https://github.com/BlackHawk12222/meeting-scribe/actions/runs/46814833934)
(commit `7713c0b`, baseline committed: guard **passed**, ALL PASS). Both runs gave identical numbers
for everything below except the timing lines.

**Accuracy guard** (`SelfTest090.accuracyGuard`). Dictation on the 40 bundled LibriSpeech test-clean
clips (real read speech, 753 words): **13 edits = 1.73% WER**, the same in both runs (change 0.00
points). Committed as `Resources/SelfTest/accuracy_baseline.json`. A targeted run now fails when WER
is more than 0.5 points above it, or when the clip set changes. With no baseline file the guard
records the measurement (prints `ACCURACY_BASELINE_RECORD:`) instead of failing.

**Only my voice, bigger test** (`SelfTest090.onlyMyVoiceBig`). 6 LibriSpeech speaker pairs; the
primary speaker enrolled from one of their own clips; the other voice mixed in software
(synthetic). 151 primary words, 156 background words per condition, totals over the 6 pairs.

| Condition (other voice vs primary) | Background words heard, off → on | Primary WER, off → on |
|---|---:|---:|
| Separate turn, −8 dB | 148 → 32 (116 removed) | 28.5% → **5.3%** |
| True overlap, −8 dB | 37 → 33 | 27.8% → 24.5% |
| True overlap, −4 dB | 39 → 38 | 39.7% → **48.3% (worse)** |
| True overlap, 0 dB | 96 → 47 | 59.6% → **72.8% (worse)** |

Reading: Only my voice works when the other person talks in their own turn (most background words
gone, primary WER down 23 points). When both talk at once it does not help: at −8 dB it is about
even, at −4 dB and 0 dB it costs primary words, and at 0 dB it dropped the whole primary clip in 3 of
6 pairs. It filters whole stretches by voice; it does not separate overlapping voices. Synthetic
mixes only; no real second talker in a real room was measured.

**Timing lines in scribe.log** (runner, not a real Mac). The self-test process logged
`TIMING launch→ready` 12,634 ms (run 46812620149) and 18,785 ms (run 46814833934): process start →
dictation models loaded, inside a self-test that loads models while other checks run, so it is not a
user launch time. Dictation startup check in the same runs: launch → dictation ready 2,153 / 2,136 ms,
first press release → text 913 / 837 ms, warm release → text (5 s clip) 297–361 ms.

**Other 0.9 checks** (pass/fail, runner): notes decisions + action items (rules; Apple Intelligence
not available on the runner), search (ranking, accents, every word, people, decisions), Markdown /
PDF export (120-line sample = 5 PDF pages, 39,247 bytes), contrast of the new colour pairs (lowest:
white on coral tile 3.04, large text only, needs 3), call voices with no name now read
"Call speaker N" (was the raw key "Speaker call:N").

Not measured: a real Mac (Neural Engine), a real microphone, a real second talker or call, real
launch times, Apple Intelligence notes.

## N. Scribe 0.8.1 fixes: words first on Auto, call voices — 2026-12-01

**Words first on Auto** (`Audio/NoiseMeter.swift` RoomNoise, `Engine/WordsFirst.swift`).
[Noisy run 46808403371](https://github.com/BlackHawk12222/meeting-scribe/actions/runs/46808403371)
(commit `04b4ae8`, options `--suite noisy --variants baseline,words_first`) on a GitHub Actions
`macos-26-arm64` runner: Apple M1 (Virtual), no Neural Engine, macOS 26.7.2, Xcode 26.6. Same data
and scoring as §I/§L. The run measured the two recorded NOTSOFAR clips and all four AMI ES2004a
conditions, then stopped: the AMI mirror answered HTTP 503 for ES2004b (4 tries), so **ES2004b and
ES2004c were not measured** and the rows below are ES2004a only, not the 3-meeting means of §I/§L.

The rule: 100 ms frames of the whole recording; the 10th percentile is the room, the 90th the
talkers; their gap ("spread") is a gain-independent SNR estimate. Spread below 25 dB = loud, and
Auto then runs words first (tight + voice, as the On setting does); otherwise Auto changes nothing.

| Clip | Spread | Auto decided | Baseline DER (miss / FA / conf) | Auto DER (miss / FA / conf) |
|---|---:|---|---:|---:|
| MTG_30884 (real noise) | 18.1 dB | on | 65.7% (56.7 / 0.5 / 8.4) | 63.6% (54.0 / 0.5 / 9.1) |
| MTG_30921 (real noise) | 18.9 dB | on | 56.0% (35.5 / 1.1 / 19.4) | 50.7% (29.7 / 1.6 / 19.4) |
| ES2004a clean | 34.3 dB | off | 19.2% (14.0 / 3.5 / 1.7) | 19.2% (identical) |
| ES2004a + crowd 10 dB | 12.2 dB | on | 31.9% (17.9 / 7.8 / 6.2) | 32.5% (17.3 / 9.0 / 6.2) |
| ES2004a + crowd 5 dB | 8.5 dB | on | 47.1% (32.9 / 6.1 / 8.1) | 47.9% (32.9 / 6.9 / 8.1) |
| ES2004a + crowd 0 dB | 6.1 dB | on | 83.1% (78.9 / 1.8 / 2.5) | 83.9% (78.3 / 2.5 / 3.1) |

The NOTSOFAR baselines match §I exactly. The ES2004a baseline rows are that meeting's own numbers
(the 18.9% of §I is the mean of ES2004a/b/c). On clean ES2004a, Auto measured "not loud" and the
result is the baseline itself; the clean ES2004b/c spreads were not measured in this run. On the
recorded rooms Auto gains 2.1 and 5.3 points (same as §L tight + emb). On the software-mixed crowd
it costs 0.6–0.8 points (more false alarm than missed speech recovered), as in §L.
Sandbox check of the same estimator in Python on the same files: clean ES2004a 34.3 dB, mixes
12.2 / 8.5 / 6.1 dB, NOTSOFAR 18.1 / 19.0 dB (matches).

**Decision:** "Catch more speech in noisy rooms" is now Auto / On / Off, **Auto by default**. Auto
leaves clean meetings exactly as before (measured on ES2004a only) and turns on in loud recordings,
where it helped the two real noisy rooms and slightly hurt the synthetic crowd mixes. An old "on"
from 0.8.0 stays On. Not measured: ES2004b/c (mirror down), a real Mac microphone, and how often a
quiet real meeting falls under 25 dB.

**Call voices** (`Engine/CallSplit.swift`). [Targeted run 46806959333](https://github.com/BlackHawk12222/meeting-scribe/actions/runs/46806959333)
(commit `16e2499`, same runner type), the §M software call fixture (two LibriSpeech voices on the
call track, AMI room 0–90 s). The call track alone gave 3 voices, as in §M: S3 = 13.2 s of one real
voice, S2 = 5.8 s of the other, and S1 = 5.7 s that mixed both (3.8 s + 1.9 s). Mean-embedding
cosines: S1–S2 0.556, S1–S3 0.560, S2–S3 −0.017. 0.8.1 merges call voices with cosine ≥ 0.5 (and
folds any call voice under 3 s into the closest one): 3 → 2 call voices. Merging S1 whole left
3.8 s of the wrong voice in one cluster (purity 0.80), so the merged-away voice's turns are now
re-embedded one by one and given to the kept voice they match best; the result of that step is in
the targeted run that published 0.8.1 (see the release). Software mix, not a real call.

## M. Scribe 0.8.0 room vs call, too-loud warning, unsure words — 2026-12-01

[Targeted run 46796688061](https://github.com/BlackHawk12222/meeting-scribe/actions/runs/46796688061)
tested commit `c3fb4b7` on a GitHub Actions `macos-26-arm64` runner (Apple M1 Virtual, no Neural
Engine, macOS 26.7.2, Xcode 26.6). All targeted checks passed.

**Room vs call** (`Engine/CallSplit.swift`). Software mix, not a real call: AMI ES2004a 0–90 s as
the room, four LibriSpeech clips from two voices on the call track (same RMS as the room), summed
as Recorder does. Room = mix minus call track; both diarized separately, then merged.

| Measure | Value |
|---|---:|
| Call speech time labeled with a call voice | 88.1% |
| Call-voice time outside the call speech | 0.0% |
| Voices found: room / call (call truth: 2; room truth for 0–90 s not checked) | 3 / 3 |
| Separate diarization time (both tracks, 90 s) | 3.9 s |
| Single pass over the mix: voices / voices mixing room and call turns | 6 / 0 |

The single pass did not merge a call voice with a room voice on this fixture either, so this run
shows the split works and marks call voices; it does not show a merge it prevented. The call was
over-split (2 real voices → 3). Not tested: a real call through the system-audio tap, speaker
echo into the mic, or headphones.

**Too loud** (`Audio/NoiseMeter.swift`): rule checks only, with synthetic level sequences
(quiet room, crowd 6 dB under the voice, close mic, recovery, too little history). The −40 dBFS
floor and 15 dB margin are not calibrated on a real Mac microphone yet.

**Unsure words**: words below confidence 0.5 are drawn lighter; §L gives the measured share of
such words per noise level. Rendering was not checked in screenshots in this run.

## L. Scribe 0.8.0 "Words first" for meetings — 2026-12-01

[Noisy run 46791762702](https://github.com/BlackHawk12222/meeting-scribe/actions/runs/46791762702)
(commit `b02dc29`) and [noisy run 46793990139](https://github.com/BlackHawk12222/meeting-scribe/actions/runs/46793990139)
(commit `d7002ec`, adds the "tight" rows) on a GitHub Actions `macos-26-arm64` runner: Apple M1
(Virtual), no Neural Engine, macOS 26.7.2, Xcode 26.6. Options `--suite noisy --variants baseline,words_first`.
Same data and scoring as §I (DER with overlap, no collar; parts are % of reference speaker time).
The baseline rows of both runs match §I exactly.

What it does: the whole recording is transcribed once (Parakeet v2, as the app already does);
words whose middle lies outside every diarizer turn are grouped into runs and added as turns of
the nearest speaker in time (`Engine/WordsFirst.swift`). Variants:
- **standard**: runs padded 0.12 s, words ≤ 0.4 s apart, one word is enough.
- **tight**: no padding, words ≤ 0.25 s apart, at least 2 words, a word counts for at most 0.6 s.
- **+emb**: runs ≥ 1 s are embedded and moved to a clearly better-matching voice (cosine +0.08).
- conf (standard, skip runs whose best word confidence < 0.5) was no better than standard.

### Recorded room noise (NOTSOFAR-1, 60 s each, real noise)

| Excerpt | Variant | DER | Missed | False alarm | Confusion |
|---|---|---:|---:|---:|---:|
| MTG_30884 | baseline (§I) | 65.7% | 56.7% | 0.5% | 8.4% |
| | standard | 65.6% | 52.7% | 1.0% | 11.9% |
| | standard + emb | 63.7% | 52.7% | 1.0% | 9.9% |
| | tight | 65.4% | 54.0% | 0.5% | 10.8% |
| | tight + emb | 63.6% | 54.0% | 0.5% | 9.1% |
| MTG_30921 | baseline (§I) | 56.0% | 35.5% | 1.1% | 19.4% |
| | standard | 52.6% | 26.3% | 4.7% | 21.5% |
| | standard + emb | 51.2% | 26.3% | 4.7% | 20.2% |
| | tight | 50.7% | 29.7% | 1.6% | 19.4% |
| | tight + emb | 50.7% | 29.7% | 1.6% | 19.4% |

### Software-mixed crowd noise (AMI ES2004a/b/c × DEMAND, mean of 3 meetings)

| Variant | Clean DER / missed | 10 dB | 5 dB | 0 dB |
|---|---:|---:|---:|---:|
| baseline (§I) | 18.9% / 11.6% | 31.6% / 17.9% | 50.9% / 35.4% | 69.2% / 61.3% |
| standard | 23.5% / 7.5% | 32.5% / 16.5% | 50.6% / 32.6% | 71.2% / 58.7% |
| standard + emb | 24.1% / 7.5% | 32.8% / 16.5% | 50.4% / 32.6% | 72.1% / 58.7% |
| tight | 19.2% / 10.1% | 31.8% / 17.6% | 50.9% / 34.5% | 69.4% / 60.6% |
| tight + emb | 19.5% / 10.1% | 31.8% / 17.6% | 50.9% / 34.5% | 69.6% / 60.6% |

False alarm with standard rose from 5.1% to 12.1% on clean AMI (tight: 6.2%). Extra cost: one
whole-recording transcription the app already does, plus the fill (milliseconds) and, for +emb,
one embedding call. Share of words below confidence 0.5 (the transcript's "unsure" color):
3.1–4.8% on clean AMI, 6.1–11.9% at 10 dB, 13.5–28.0% at 5 dB, 15.2–35.2% at 0 dB,
8.1% / 3.7% on the two recorded excerpts.

**Decision:** kept, **off by default** (Settings › Meetings › "Catch more speech in noisy rooms",
uses tight + emb). It cut missed speech everywhere and DER on both recorded excerpts
(−2.1 and −5.3 points with tight + emb), but it did not improve mean AMI DER at any level and made
clean AMI slightly worse (+0.3 to +0.6 points), so it fails the "no worse on clean" rule for a default.
Two recorded excerpts are too few to justify a default on their own.

## I. Scribe 0.8.0 noisy-room baseline — 2026-12-01

Measured before any production speech-pipeline changes in [GitHub Actions run 46767091358](https://github.com/BlackHawk12222/meeting-scribe/actions/runs/46767091358)
at commit `cf72105`. The `macos-26-arm64` runner was a virtual Mac with no Neural Engine, running
macOS 26.7.2 and Xcode 26.6. Command options: `--suite noisy --variants baseline,dictation`.
The meeting baseline uses the shipped Auto diarizer (pyannote Community-1, exclusive turns).
DER includes overlapping reference speech with no collar. Missed speech, false alarm and confusion
are percentages of reference speaker time.

### Recorded room noise

[NOTSOFAR-1 distant-mic excerpts](Tests/real-noise/README.md), 60 seconds each, from sessions tagged
for high transient noise. The noise was recorded with the speech. SNR is unknown.

| Excerpt | DER | Missed speech | False alarm | Speaker confusion |
|---|---:|---:|---:|---:|
| MTG_30884 | 65.7% | 56.7% | 0.5% | 8.4% |
| MTG_30921 | 56.0% | 35.5% | 1.1% | 19.4% |

### Software-mixed crowd noise

Meeting rows are per-meeting means across the first 300 seconds of AMI ES2004a/b/c mixed with
DEMAND. Dictation WER is over 386 reference words in 20 LibriSpeech clips mixed with DEMAND,
using Parakeet v2 and Silero 0.75. The clean column uses the respective source audio
without added DEMAND noise.

| Metric | Clean | 10 dB | 5 dB | 0 dB |
|---|---:|---:|---:|---:|
| Meeting DER | 18.9% | 31.6% | 50.9% | 69.2% |
| Meeting missed speech | 11.6% | 17.9% | 35.4% | 61.3% |
| Meeting false alarm | 5.1% | 8.3% | 6.8% | 3.7% |
| Meeting speaker confusion | 2.3% | 5.4% | 8.7% | 4.2% |
| Dictation WER | 2.1% | 0.8% | 2.6% | 8.5% |

Missed speech was the largest component of DER on both recorded excerpts and at all
software-mixed noise levels. The runner differs from Section H, so differences across
the two runs do not isolate an app change. The recorded excerpts have different speakers,
acoustics and overlap from AMI and do not represent calibrated SNR points.

## J. Scribe 0.8.0 Only my voice — nearby-talker test

[Targeted run 46774631678](https://github.com/BlackHawk12222/meeting-scribe/actions/runs/46774631678)
tested commit `bbd8cd8` on a GitHub Actions `macos-26-arm64` virtual Mac with no Neural Engine,
macOS 26.7.2 and Xcode 26.6. The fixture used software-mixed LibriSpeech test-clean audio with
Parakeet v2 and Silero 0.75. The background utterance was 8 dB below the primary utterance by
clip RMS. Enrollment used a separate recording of the primary speaker.

| Mix | Background words, off → on | Primary WER, off → on |
|---|---:|---:|
| Background starts 1.5 s after primary clip | 3 → 0 | 14.3% → 0.0% |
| Background overlaps the last 1 s of primary clip | 0 → 0 | 0.0% → 0.0% |

Each mix had 14 primary reference words and three countable background words. The scorer counts
in-order exact matches to background words absent from the primary reference, removes those matches
before computing primary WER, and leaves shared words unattributed. The distinct-turn mix removed
all three counted background words and reduced primary edits from two to zero. The overlap mix
had no background matches with the setting off, so it does not measure overlapping-speaker removal.
These are two synthetic arrangements of one sentence pair. The app filters whole speech chunks.

## K. Scribe 0.8.0 Crowd mode — Apple voice processing

[Targeted run 46777418880](https://github.com/BlackHawk12222/meeting-scribe/actions/runs/46777418880)
tested commit `23f5611` on a GitHub Actions `macos-26-arm64` virtual Mac with no Neural Engine.
The targeted checks cover a matching built-in default input, USB and Bluetooth rejection, and
a missing or different default input. The hosted test exercises those rules using synthetic
device records. There is no paired acoustic recording or WER measurement from this runner.

**Decision:** Crowd mode stays off in the app pending a measured WER improvement. The
software-mixed dictation suite sends samples straight to the recognizer. Apple voice processing
sits on the live input node, so sending it the same files through the recognizer cannot measure
the effect of enabling voice processing on the Mac's microphone.

**Physical Mac procedure.** Set the same built-in microphone as the Scribe and macOS default
input and grant microphone permission. Prepare a fixed, noisy dictation playlist with a matching
plain-text reference. For comparison with the 0 dB target, use the LibriSpeech and DEMAND fixture
mix at 0 dB. Play the playlist from an independent speaker with fixed placement and gain. Give the
capture window enough time for the playlist plus the playback cue.

```sh
Scribe.app/Contents/MacOS/Scribe --selftest --suite targeted \
  --crowd-mic-reference /path/to/reference.txt --crowd-mic-seconds 120
```

Replay the same playlist at each cue, first raw and then with Apple voice processing enabled.
The test uses the same Parakeet v2 dictation path for both takes and emits word counts, edits, and
WER under `targeted.v080.crowd_mic_acoustic`. Repeat the pair before deciding whether to ship.
The playlist is a controlled acoustic playback of a software mix.

## H. Noisy room: voice detection, "who spoke when" and names in a crowd (Runner) — 0.6 dev, 2026-11-23/24
**GitHub Actions macOS runner numbers. Measured on a GitHub Actions `macos-15` runner: `Apple M1 (Virtual)`, 3 cores, 7 GB RAM, macOS 15.8.2,
Xcode 26.3 — a virtual Mac with no Neural Engine. Not a real Mac, and not a real noisy room:** the noise was
mixed in by software (DEMAND crowd noise, CC BY-SA 3.0, into AMI meeting audio, CC BY 4.0). Runs 45324120424 (commit 730b758), 45329926142 (commit 1002573) and, for names/enrollment, 45494655920 (commit 428513d), branch v0.6-dev,
`Scribe --selftest --suite noisy` (Sources/Scribe/SelfTest/NoisyBench.swift). The baseline numbers were identical
in both runs (the pipeline is deterministic).

**Test set.** AMI ES2004a/b/c, first 300 s each (CC BY 4.0, same 4 people, room-mix mic) + crowd noise from DEMAND
(busy cafeteria + university restaurant, 184 s, CC BY-SA 3.0, `Tests/noise/`), mixed at SNR 10, 5 and 0 dB
(SNR = how much louder the talkers are than the crowd; speech level measured only where someone talks).
AMI already has real overlapping speech: 2.7–8.7 % of the reference speech in these clips.
DER = missed speech + false alarm + speaker confusion, % of reference speech, no collar, overlap scored.

**Baseline (Scribe 0.5 as shipped: pyannote Community-1 + WeSpeaker + VBx, Fa 0.2, one speaker at a time),
mean of the 3 meetings — DER (missed / false alarm / confusion):**

| | clean | 10 dB | 5 dB | 0 dB |
|---|---|---|---|---|
| DER | **18.9 %** (11.6 / 5.1 / 2.3) | **30.5 %** (17.9 / 8.3 / 4.4) | **53.8 %** (35.4 / 6.8 / 11.6) | **70.0 %** (61.4 / 3.7 / 4.9) |
| DER without overlap frames | 16.5 % | 28.5 % | 52.1 % | 69.1 % |
| diarizer's own speech detection: missed / false alarm (of non-speech) | 8.7 / 8.3 % | 15.1 / 13.1 % | 33.2 / 10.6 % | 60.1 / 6.3 % |

What goes wrong: mostly **missed speech**. As the crowd gets louder the model decides the meeting voices are part
of the background (missed speech 12 % → 61 %). Overlap is a small part of the error (DER with and without overlap
frames differ by ~1–2 points). Per meeting it varies a lot (5 dB: 67.8 / 55.3 / 38.2 %).

**What was tried (one at a time, same mixed audio). DER %, mean of 3 meetings:**

| variant | clean | 10 dB | 5 dB | 0 dB | verdict |
|---|---|---|---|---|---|
| baseline (0.5) | 18.9 | 30.5 | 53.8 | 70.0 | |
| keep overlapping speakers (`exclusiveSegments = false`) | 18.4 | 30.7 | 54.2 | 70.0 | ≈ same; not worth it (words need one speaker anyway) |
| Silero VAD gate on the diarizer output, threshold 0.3 / 0.5 | 19.4 / 19.3 | 37.2 / 38.0 | 61.5 / 64.8 | 81.2 / 82.5 | **worse**: removes false alarms but misses much more speech |
| LocalVQE v1.2 (5.5 MB) denoiser first | 22.7 | 55.7 | 77.6 | 88.0 | **much worse** |
| LocalVQE v1.3 (19.6 MB) denoiser first | 21.8 | 61.8 | 75.4 | 88.6 | **much worse** |
| Sortformer offline fp16 (242 MB) instead of pyannote | 35.0 | 65.0 | 66.3 | 72.2 | **worse** |
| Sortformer offline palettized (92 MB) | 30.8 | 72.3 | 68.6 | 73.5 | **worse** |
| clustering Fa 0.07 / Fa 0.3 | 20.6 / 19.4 | 29.2 / 41.5 | 59.5 / 71.6 | 72.6 / 83.1 | no consistent gain |
| clustering threshold 0.5 | 18.9 | 30.5 | 52.6 | 70.1 | ≈ same (one meeting better, one worse) |
| "exactly 4 people" | 23.3 | 31.1 | 60.4 | 73.2 | worse |
| voice-library merge / re-score (library from clean ES2004a; b + c only) | 18.8 vs 18.8 | 29.8 vs 29.8 | 46.7 vs 46.7 | 63.5 vs 63.5 | DER unchanged (see names below) |

Why they hurt, simply: a speech denoiser trained for calls treats far-away meeting voices like the crowd and
turns them down too (false alarms drop to ~0 %, missed speech jumps to 47–87 %). The VAD gate does the same thing
more crudely. Sortformer is trained to *ignore* background talkers, and on this room-mix audio it ignores real
talkers too (missed 27 % even when clean). Speed on the runner (300 s): diarization 13–40 s; LocalVQE v1.2 17–29 s,
v1.3 46–74 s extra; Sortformer 9–14 s.

**Names (voice library, enrolled from the clean first meeting).** ES2004c, frames with the right name:
0.5 rule (auto-name only ≥ 0.55) 51.0 / 50.4 / 32.0 / 0.0 % at clean / 10 / 5 / 0 dB. Also naming the
"maybe …?" suggestions (0.40–0.55): 93.2 / 92.5 / 74.2 / 42.2 %, with wrong names 1.5 / 1.4 / 0.2 / 1.9 % (same as
the 0.5 rule except +1.9 at 0 dB; measured in the enrollment run below). Auto-merging split clusters (≥ 0.55 for an
already-named person) changed nothing on this data. ES2004b stays low (45.7 % clean, ~0 % in noise) because the
first 300 s of ES2004a only had 3 of the 4 people and 1 sample for two of them — see guided enrollment below.

**Dictation in a crowd** (20 LibriSpeech sentences with 1.5 s of room before/after, 386 words, Parakeet v2): WER

| VAD trimming | clean | 10 dB | 5 dB | 0 dB |
|---|---|---|---|---|
| none | 1.6 % | 2.3 % | 3.4 % | 9.1 % |
| **Silero 0.75 (0.5 default)** | **1.6 %** | **0.8 %** | **2.6 %** | **8.0 %** |
| Silero 0.5 | 1.8 % | 0.8 % | 2.8 % | 8.8 % |
| Silero 0.3 | 1.8 % | 1.6 % | 3.1 % | 8.8 % |
The shipped trimming already helps in noise (it cuts the crowd before and after you talk), and lowering the
threshold does not help. Kept at 0.75. (1 word = 0.26 % here, so small differences are noise.) On far-field meeting
audio Silero at 0.75 (dictation segmentation) missed 6 / 31 / 55 / 80 % of speech — fine for close-mic dictation,
not usable as a meeting VAD.

**Guided enrollment ("Add person") and the naming rule — run 45494655920, commit 428513d, 2026-11-24.**
Same runner type (GitHub `macos-15`, virtual M1, 3 cores, no Neural Engine), same software-mixed noise (DEMAND
CC BY-SA 3.0 crowd into AMI CC BY 4.0 room-mix audio). `--suite noisy --variants enroll`
(Sources/Scribe/SelfTest/EnrollBench.swift).

How it was simulated (we can't record people reading prompts on a CI runner): the "enrollment" clips are real
speech of the same 4 people from a DIFFERENT meeting, the whole clean ES2004a (17.5 min). For each person, 6
stretches of 2.5–8 s where only they are heard (other people's words cut out), picked from quietest to loudest
as a stand-in for the 6 speaking styles. Tested on ES2004b and ES2004c (first 300 s, clean and crowd at 10/5/0 dB).
- **today** = what 0.5 does: library learned from the diarizer's clusters in the clean first 300 s of ES2004a
  (only 3 of the 4 people talk there; one has 8 samples, two have 1).
- **single clip** = one ~5 s clip per person → 1 voice sample.
- **one 30 s clip** = the same 6 clips glued → 1 voice sample (27–38 s).
- **multi-style (6 prompts)** = the 6 clips → 6 voice samples (what the app's "Add person" saves).

Scored on every 10 ms where exactly one person talks: **right** = labelled with that person's name,
**wrong** = labelled with someone else's name, the rest has no name (unknown speaker or speech the diarizer
missed). **Strict** = the 0.5 rule (name only if the match is ≥ 0.55). **Loose** = also name the 0.40–0.55
"maybe …?" match. DER is after merging clusters that got the same name. Mean of ES2004b + ES2004c.

| library, rule | clean: right / wrong | 10 dB | 5 dB | 0 dB |
|---|---|---|---|---|
| today, strict (0.5) | 48.3 / 0.9 % | 25.2 / 0.7 % | 16.0 / 0.1 % | 0.0 / 0.0 % |
| today, loose | 69.4 / 0.9 % | 47.3 / 0.7 % | 38.1 / 0.1 % | 21.1 / 1.0 % |
| single 5 s clip, strict | 89.6 / 1.0 % | 66.9 / 0.8 % | 57.8 / 0.3 % | 0.0 / 0.0 % |
| one 30 s clip, strict | 89.6 / 1.0 % | 67.9 / 0.9 % | 57.8 / 0.3 % | 17.4 / 0.2 % |
| multi-style (6 prompts), strict | 89.6 / 1.0 % | 67.9 / 0.9 % | 57.8 / 0.3 % | 0.0 / 0.0 % |
| any enrollment, loose | 89.6 / 1.0 % | 67.9 / 0.9 % | 58.8 / 0.4 % | 38.5 / 1.2 % |
| DER (every row; names don't change it here) | 18.8 % | 29.8 % | 46.7 % | 63.5 % |

Per meeting (right names, multi-style, loose): ES2004b 86.0 / 43.2 / 43.4 / 34.8 %, ES2004c 93.2 / 92.5 / 74.2 /
42.2 %. On ES2004c every library tops out at the same 93.2 % (the rest is speech the diarizer missed, or overlap).
Single turns (every stretch ≥ 1.5 s with one talker, 41 turns, closed set of 4): best-match accuracy today 82 /
74 / 69 / 47 %, multi-style 98 / 85 / 62 / 48 %; a WRONG name above 0.40 happened 0 times in any row.

What this means, simply:
- **Enrolling helps a lot.** Knowing everyone's voice from a different meeting roughly doubles the speech with
  the right name (48 → 90 % clean, 25 → 68 % at 10 dB, 16 → 58 % at 5 dB), and wrong names stay about 1 %.
  That 1 % is not a mix-up of people: it is a few words of one person landing inside another person's speaker
  turn (a diarizer error), and it is the same with or without names.
- **Six styles vs one clip: no measurable difference here.** All three enrollment kinds name the same clusters.
  The 6 clips only differ in loudness (meeting speech, not real "loud"/"question"/"quiet" reading), so this test
  can't show what real style variety does. At 0 dB, 6 separate samples score a bit lower than one glued 30 s
  sample (0.51 vs 0.56 for the same cluster), because the score averages the 5 closest samples.
- **The loose rule helps and costs almost nothing.** It adds 21–22 points of right names in every noise level
  for the meeting-learned library and 21–38 points at 0 dB for enrolled people; wrong names: +0 points clean, 10 and
  5 dB, +1 point at 0 dB. The one person missing from the "today" library was not given someone else's name (wrong names ≤ 0.2 % in
  the meeting where they talk).
- **Names never changed DER** on this data (no two clusters were given the same person).
- **Quality gate** (on the bundled 15.7 s close-mic dictation clip): clean clip accepted (speech −22.8 dBFS,
  43 dB above the room); crowd at 10 / 5 / 0 dB rejected as too noisy (12.0 / 7.9 / 5.2 dB above the room, gate 15
  dB); clipped copy rejected (0.67 % of samples at full scale); 2 s cut rejected (0.3 s of speech). An AMI room-mix
  turn is rejected as too quiet (−44.5 dBFS): far-away meeting audio is not what enrollment expects.

**Decision (v0.6-dev):** the loose rule is the default now (`VoiceMatcher.nameLikelyMatches = true`: a speaker's
best match ≥ 0.40 gets the name, one person per speaker, strongest pairs first; a split cluster's second match
stays a "maybe …?" suggestion because that case never happened in this test). Guided enrollment stays on (the
Add person button on the People page in v0.6) and keeps 6 prompts: 6 clips cost nothing over one 30 s clip here.

Limits: 2 test meetings × 300 s, the same 4 people (3–4 talk in each), no stranger who is completely unknown
to every library except the one person missing from "today"; noise mixed by software; a virtual Mac. Real
enrollment (someone reading the prompts on a real Mac mic, then a real noisy meeting) is still untested.

## G. Scribe 0.5 self-test (Runner) — GitHub Actions run 45111200196, commit dc5a21a, 2026-11-23
**Measured on a GitHub Actions `macos-15` runner: `Apple M1 (Virtual)`, 3 cores, 7 GB RAM, macOS 15.8.2,
Xcode 26.3. A virtual Mac with no Neural Engine — not a real Mac.** Parakeet pads every call to a 15 s window and
runs on CPU there, so a real Apple Silicon Mac should be much faster. Nothing below was measured on a real Mac.

**Accuracy — 40 LibriSpeech test-clean clips (287.8 s, 753 words), corpus WER, simple normalizer:**

| model | WER | key release → text, mean / median | RTF |
|---|---|---|---|
| Fast · Parakeet v2 (default) | **1.59 %** | 1496 / 1437 ms | 0.208 |
| Parakeet v2 + vocabulary acoustic helper (CTC 110M) | 1.99 % | 2492 / 2407 ms | 0.346 |
| Accurate · Parakeet Ultra | 1.73 % | 1866 / 1612 ms | 0.259 |

- **"Accurate" (Parakeet Ultra) stays hidden**: on the runner it was both less accurate (1.73 % vs 1.59 %) and slower
  (1866 vs 1496 ms mean) than v2 on LibriSpeech. (On the single 15.7 s dictation clip both had 2.9 % WER; Ultra took
  1978 ms vs v2 2844 ms in that one comparison.)
- **Vocabulary acoustic helper is now OFF by default**: on real speech it inserted "CAD" into ordinary sentences
  ("I will practise it" → "I will CAD it") and added ~1 s. The text pass alone (default) fixed every term in the
  vocabulary test.

**Dictation clip** (`dictation_sample.wav`, 15.67 s, 34 words): WER 2.9 % (1 error) on all 3 runs; total 2.28 / 1.85 /
2.11 s (RTF 0.146 / 0.118 / 0.135).

**Latency** (key release → final text, excl. 150 ms post-roll and the paste): 2 s clip cold 3332 ms, warm 2828 / 1733 /
1875 ms; 5 s warm 2057 / 2567 / 1631 ms; 15 s warm 1681 / 1594 / 1677 ms.

**Pause test** (LibriSpeech sentence with a 2.5 s pause inserted at 5.1 s, 15.2 s clip): PASS. With "I pause while
thinking" on: one sentence, 0 sentence breaks inside, 0 stray mid-sentence capitals, WER 0 %, release → text 4888 ms.
For comparison the 0.4-style stitch of the same halves produced "…was not contemptible. a more exact plan…".

**Back-to-back paste logic**: PASS — after two quick dictations the clipboard held sentence 2 (WER 5 % vs sentence 2),
not sentence 1. **Paste-logic checks**: 20 / 21 passed (focus classification, ⌘V events, overlay never key/main,
target never Scribe, chunk joining, stray capitals, numbers, vocabulary). The one failure is **"typing into
TextEdit"**: on the runner Scribe pressed ⌘V into TextEdit but the text did not land. Not yet known whether that is a
runner limitation or a real bug — needs a check on a real Mac.

**Vocabulary** (3 sentences spoken by macOS `say`, a synthetic voice — not a person; 11 terms): raw model 8 / 11,
after the text pass 11 / 11, with the acoustic helper 11 / 11. Cleanup + vocabulary on ~200 words: 4.6 ms.

**Meetings** (AMI ES2004 a/b/c, 300 s each): transcription 42.9 / 50.7 / 38.9 s (5.9–7.7× real time); speaker DER
19.2 % / 20.1 % / 17.5 % (auto setting).

**Setup** (runner): dictation models 465.5 MB downloaded in 12.2 s (38 MB/s, data-center network); dictation model
load 8.7 s.

## D. Dictation (Scribe 0.2, `Scribe --selftest`, Runner)
Clip: `Resources/SelfTest/dictation_sample.wav` — two LibriSpeech test-clean sentences (CC-BY 4.0) with 1.5 s / 2 s /
1.5 s of faint hiss around them, 15.67 s total, 34 reference words. Runs the exact hotkey pipeline
(`Dictation.run`: Silero VAD trim → Parakeet TDT v2 → cleanup), minus the mic and the paste.

| | run 1 (cold) | run 2 | run 3 |
|---|---|---|---|
| Total time (VAD + ASR + cleanup), CI run 2 (commit 2810c16) | 2.78 s | 1.88 s | 1.52 s |
| Real-time factor (lower = faster) | 0.177 | 0.120 | 0.097 |
| Total time, CI run 1 (commit 90c8cb4) | 2.43 s | 1.70 s | 1.62 s |
- VAD: 15.67 s → 11.24 s of speech kept; VAD itself took 0.02–0.03 s.
- Same clip without the VAD trim (meeting path): 1.50 s (run 1) / 1.86 s (run 2). So on this virtual Mac the trim did
  **not** make a measurable speed difference on a 16 s clip (it's within run-to-run noise). Its job is mainly to keep
  silence/hiss out of the model.
- Accuracy: WER **2.9 %** (1 error in 34 words: "I had not" → "I have not"), identical with and without VAD.
  Punctuation and capitals come from Parakeet itself.
- Rule cleanup (no AI), exact outputs:
  - "Um, so I I I think, uh, we should meet on Tuesday." → "So I think we should meet on Tuesday."
  - "uh i need the robot by friday um." → "I need the robot by friday."
  - "Hmm, okay, so, uh, the the motor is, um, overheating." → "Okay, so the the motor is overheating."
    (a doubled word is kept on purpose: "that that" can be correct English)
- Apple Intelligence on the runner: **not available** ("Needs macOS 26") — the runner runs macOS 15. The Foundation
  Models code **compiles** (Xcode 26.3 SDK) but its output has **never been run or judged**.
- What you'd feel on a real Mac: "time after you let go" = 0.15 s tail + this pipeline + ~0.4 s paste/restore.
  On the runner that is ~2 s for 16 s of speech. FluidAudio reports Parakeet at ~145–155× real time on an M4 Pro
  (LibriSpeech), which would make the transcription step ~0.1 s — **expected, not measured**.

## E. Choosing the speech model (Sandbox, 42 files ≈ 18 min: 2 TED-LIUM talks + 40 LibriSpeech test-clean)
ONNX int8 on CPU, word error rate after Whisper's English normalizer (`work/score.py`).

| model | WER TED | WER Libri | WER all | RTF (lower = faster) | peak RAM |
|---|---|---|---|---|---|
| **Parakeet TDT 0.6B v2** (app default) | 3.67 % | 1.72 % | **3.25 %** | **0.057** | 1.9 GB |
| Parakeet TDT 0.6B v3 (Settings option, 25 languages) | 5.68 % | 2.38 % | 4.96 % | 0.069 | 2.0 GB |
| Whisper large-v3-turbo (faster-whisper) | 4.19 % | 1.46 % | 3.59 % | 0.582 | 1.9 GB |
| Whisper small.en (faster-whisper) | 3.19 % | 1.99 % | 2.93 % | 0.296 | 1.1 GB |
Decision: Parakeet v2. Whisper small.en scored a bit better (2.93 % vs 3.25 %, a gap within noise on 18 minutes of
audio), but Parakeet was ~5× faster than small.en and ~10× faster than large-v3-turbo, and it runs on the Neural Engine
through FluidAudio. Whisper is not shipped: slower, and it can hallucinate text on
silence. FluidAudio's own (M4 Pro) LibriSpeech numbers agree on the ranking: v2 2.1% vs v3 2.5% WER.

## F. Meeting notes (Runner)
300 s of AMI ES2004a (copy in `Tests/`, CC-BY 4.0). Transcribe + diarize: 71.8 s (≈4.2× real time).
No-AI quick notes: 0.007 s. Apple Intelligence notes: **not run** (runner is macOS 15).
Honest quality note: the quick notes are a rough draft — on this clip 6 "action items" were found, of which
roughly 2 are real tasks (it flags phrases like "I'll go first"). Exact output is in the self-test JSON.

## Test data
AMI Meeting Corpus ES2004a / ES2004b / ES2004c (CC-BY 4.0): three meetings with the **same four people**
(FEE013, FEE016, MEE014, MEO015), room-mix microphone ("Mix-Headset"), British/European English, real
overlap and laughter. Reference "who spoke when" from pyannote/AMI-diarization-setup (only_words).
"Naming" a speaker is simulated with those reference labels (as if the user clicked the right name every time).

**ID-accuracy** = share of 10 ms frames where exactly one reference person talks that carry that person's name
(unknown/unlabeled counts as wrong). **Ceiling** = same metric if every cluster were named perfectly
(limited by the diarizer). **DER** = diarization error rate, no collar, overlap scored.

## A. GitHub Actions macOS runner — the real app binary (MeetingScribe --selftest)
Machine: `Apple M1 (Virtual)`, 3 CPU cores, 7 GB RAM, macOS 15.8.2, macos-15-arm64 image.
A virtual Mac: no (or limited) Neural Engine/GPU parity with a real Mac, so speeds are a floor, not a forecast.
Models: FluidAudio 0.18.3 — Parakeet TDT 0.6B v2 (Core ML), Community-1 diarizer (Core ML), WeSpeaker embeddings.
First 300 s of each meeting. Run 3 (settings comparison, commit b7cbdbf):

| setting | ES2004a clusters / DER | ES2004b clusters / DER | ES2004c clusters / DER |
|---|---|---|---|
| FluidAudio default (Fa 0.07) | 1 / 0.239 | 2 / 0.204 | 2 / 0.175 |
| **Fa 0.2 (now the app's Auto)** | 4 / 0.192 | 5 / 0.201 | 2 / 0.175 |
| Fb 0.4 | 3 / 0.192 | 2 / 0.204 | 2 / 0.175 |
| threshold 0.4 or 0.8 | 1 / 0.239 | 2 / 0.204 | 2 / 0.175 |
| exactly 4 speakers | 4 / 0.305 | 4 / 0.211 | 4 / 0.296 |
(Reference speakers in each 300 s clip: 3, 4, 4.)

Voice library, Fa 0.2:
| test | ID-accuracy | ceiling | clusters auto-named (correct) |
|---|---|---|---|
| ES2004b, library from A | 0.457 | 0.862 | 2 (2) — 2 voices weren't in the library yet |
| ES2004c, library from A only | 0.510 | 0.932 | 1 (1) — FEE016 scored 0.51 → only "maybe FEE016?" |
| ES2004c, library from A + B | **0.932** | 0.932 | 2 (2) — FEE016 now 0.66 → auto-labeled |
That last pair is the "it learns" effect: FEE016 had 1 voice sample after meeting A and 4 after meeting B.

Similarity scores seen (Core ML embeddings, Fa 0.2 runs): same person 0.59–0.86; different person ≤ 0.35.
App thresholds: auto-label ≥ 0.55, suggest 0.40–0.55.

Speed on this virtual M1 (CPU-bound): diarization 5.8–9.0× real time; Parakeet transcription 5.1–7.4× real time
(300 s of audio in 41–59 s); model load from cache ~9–12 s; first-time model download + compile ~41 s.
FluidAudio's own docs claim ~120–190× real time for Parakeet on M4 Pro with the Neural Engine — **not measured here**.

## B. Hark sandbox (Linux, 2 vCPU, ONNX) — algorithm prototype
sherpa-onnx with pyannote segmentation-3.0 + WeSpeaker ResNet34-LM (ONNX), first 600 s per meeting.
Different runtime and clustering from the app, same voice-library logic.
- Diarization (threshold 1.0): DER 0.372 / 0.141 / 0.195, RTF 0.27–0.34 (3–3.7× real time).
- Library from A → B: ID-accuracy 0.917 (ceiling 0.927). From A → C: 0.920 (ceiling 0.920).
- Samples per person vs accuracy (51 clean turns of ES2004c, 20 random draws, closed set):
  1 → 0.854 (worst 0.686), 2 → 0.876, 4 → 0.892, 8 → 0.919 (worst 0.902), 16 → 0.922.
- Unknown speaker (each person removed from the library): 0 of 4 wrongly auto-named at thresholds 0.40–0.60.

## Not tested yet
- Live microphone recording and Apple voice processing (needs a real Mac with a mic).
- Speed on a real Apple Silicon Mac (Neural Engine / GPU).
- Real users' voices, a noisy room, cross-talk.
- Word error rate on meeting audio (Parakeet v2 was measured earlier at 3.25% WER on TED-LIUM, sandbox ONNX).
- macOS 14: FluidAudio documents a macOS 14 Core ML/BNNS crash in the diarizer; macOS 15+ is recommended.
