# Training a Scribe speech model

Status: **tools ready, nothing trained yet.** Training needs a rented NVIDIA GPU, which is a new
service and a cost, so it waits for the owner's OK. Until a model passes the gate at the end,
the app ships Parakeet TDT v2 as today, and any Scribe model shows as "Coming soon".

**Chorus** (the head model and its members, `docs/CHORUS.md`) is separate and already runs in the
app: `scenes.py` mixes one voice with background sounds, `head.py` trains the head, `mic_rule.py`
the rule that spots other people, `make_ear.py` and `make_cleaner.py` repack the two public models.
A speech model fine-tuned here for one condition would become that member's own model.

## Why this works

Scribe's speech model, Parakeet TDT 0.6B v2 (NVIDIA), is licensed **CC-BY-4.0**: Scribe may change
it and ship the result, with credit (already in Credits & licenses). A fine-tune keeps the same
architecture and vocabulary, so the result converts to Core ML with the same tools FluidAudio
used for v2 and loads in Scribe with `AsrModels.loadLocal(from:version: .v2)`.

## The loop

1. **Measure the baseline.** Run the scoreboard on the shipping model (below). Write the numbers
   in `BENCHMARKS.md` with where they were measured.
2. **Prepare data** (`prepare_data.py`, any computer).
3. **Fine-tune** (`finetune.py`, GPU machine).
4. **Quick check** (`eval_nemo.py`, GPU machine): drop any run that is worse than the start.
5. **Convert to Core ML** (FluidAudio's `mobius` tools, a Mac).
6. **Score in the app** (`--suite scoreboard --asr-dir`, runner and a real Mac).
7. **Ship only if it wins** (the gate).

## 1. Baseline and scoring in the app

```sh
gh workflow run build.yml --ref <branch> -f selftest=scoreboard
```

The table lands on the run's summary page and in the `selftest` artifact as `scoreboard.md`.
On a Mac with a build of the app:

```sh
Scribe.app/Contents/MacOS/Scribe --selftest --suite scoreboard \
  --libri-dir Tests/librispeech --noise-wav Tests/noise/crowd_noise_16k.wav \
  --asr-dir /path/to/converted-model --asr-version v2
```

`--asr-dir` adds a column for the candidate next to the shipping model, same clips, same path.

## 2. Data

Use only data whose license allows training and shipping a model. Check each before use.

| Source | What it adds | Notes |
| --- | --- | --- |
| Mozilla Common Voice (English) | Many accents and microphones | Download from commonvoice.mozilla.org; check the release's license |
| AMI Meeting Corpus | Real meetings, overlap, far microphones | CC-BY-4.0; cut into utterances with its transcripts, then `--pairs` |
| Synthetic vocabulary | Names, app words, jargon | macOS `say` voices speaking sentences with the words, as Scribe's self-tests do; `--pairs` |
| Your own opted-in Corrections | The exact mistakes Scribe makes | Settings › Models › Corrections; leaves the Mac only with the owner's explicit decision |
| Noise files | Noisy rooms | `--noise`; copies of clips mixed at 0 to 20 dB |

```sh
python3 prepare_data.py --commonvoice ~/cv-corpus/en --commonvoice-limit 200000 \
  --pairs ~/ami-utterances --pairs ~/vocab-say-clips --noise ~/noise --out data
```

Two rules the script enforces:

- **Text keeps capitals and punctuation.** Parakeet v2 writes punctuated text; ALL-CAPS training
  text (LibriSpeech style) would teach it to stop.
- **The scoreboard's test clips are never trained on** (anything named in
  `Tests/librispeech/refs.json` is skipped), so the scoreboard stays a fair test.

## 3. Fine-tune

```sh
pip install -r requirements.txt
python3 finetune.py --train data/train_manifest.json --val data/val_manifest.json \
  --out runs/scribe-v1 --max-steps 20000
```

It validates the starting model first, then every 1,000 steps, keeps the 3 best checkpoints by
validation word error, and saves `runs/scribe-v1/scribe-parakeet.nemo`. With little data, add
`--freeze-encoder` to train only the decoder and joint.

## 4. Quick check

```sh
python3 eval_nemo.py --models nvidia/parakeet-tdt-0.6b-v2 runs/scribe-v1/scribe-parakeet.nemo \
  --manifest data/val_manifest.json --libri ../Tests/librispeech
```

If the fine-tune is worse on LibriSpeech than the start, it has forgotten general English:
lower `--lr`, train fewer steps, or add more general speech to the mix.

## 5. Convert to Core ML

FluidAudio converts models with its public **mobius** repo
([github.com/FluidInference/mobius](https://github.com/FluidInference/mobius), see FluidAudio's
`Documentation/ModelConversion.md`). Use its Parakeet TDT v2 conversion with the `.nemo` file
from step 3 in place of NVIDIA's. The output folder must hold what FluidAudio's v2 loader expects:
`Preprocessor.mlmodelc`, `Encoder.mlmodelc`, `Decoder.mlmodelc`, `JointDecision.mlmodelc` and
`parakeet_vocab.json`. Check that the Core ML outputs match the NeMo outputs on a few clips.

## 6 and 7. Score and the gate

Run the scoreboard with `--asr-dir` (step 1). A Scribe model replaces v2 as the default only if:

- word error on clean speech and in noise is lower than v2's on the scoreboard;
- names and app words are spelled right at least as often;
- release-to-text speed is no worse, **measured on a real Mac** (the runner has no Neural Engine).

Then it ships like every other model: hosted files, a new component in `Resources/ModelManifest.json`
(written by `scripts/make_model_manifest.py`, with sizes and hashes), a choice in Settings › Model,
and its license credit in `Resources/Licenses/licenses.json`. Hosting is a new service decision too.

## What is not decided yet

- Which GPU service and what monthly budget.
- Whether opted-in Corrections may ever leave the Mac for training, or stay on-device only.
- Where converted models are hosted for download.
