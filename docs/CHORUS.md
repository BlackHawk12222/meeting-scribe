# Chorus: a head model and its members

Since 0.9.5.2 Chorus only trains by default: dictation gets the sound as recorded unless "Use Chorus on
dictations" (Settings > Learning) is on. What follows describes it switched on.

Chorus works out where you are and hands your voice to the member for that place. It learns from
your own dictations, on your Mac. Code: `Sources/Scribe/Family/`. Models: `Resources/Family/`.
Settings › Learning shows it; the Sound lab there lets you mix your voice with noise.

| Part | What it does | File |
| --- | --- | --- |
| Head | Listens while you talk and names the place: Quiet, Wind, Outdoors, Crowd, Steady noise, Echo | `SceneHead.swift`, `ear.net`, `head.json` |
| Members | One per place. Each decides how much of the cleaned sound to use (0, 60 or 80%) | `ChorusState.swift`, `members.json` |
| Cleaner | Takes noise out of the voice while you talk (DPDFNet-8) | `SoundCleaner.swift`, `cleaner.net` |
| Mic profile | How you sound on each microphone; leaves out someone further away talking in your pauses | `MicProfile.swift`, `voice.json` |
| Runner | Runs the two small networks with Apple's Accelerate; no outside library | `SmallNet.swift` |
| Scene mixer | One main voice plus any mix of wind, birds, traffic, crowd, fan, rain and echo | `SceneMixer.swift`, `training/scenes.py` |

**What the members are today.** They all use the same speech model, Parakeet v2, each with its own
clean-up. They are not separately trained speech models: that needs a GPU (`training/README.md`).

## What happens in a dictation

1. While you talk, the head listens and, if its member cleans, cleaning runs a little behind you.
2. When you let go, the last bit is cleaned. If cleaning would add more than 350 ms, it is skipped.
3. Nothing to clean and nobody to leave out: the recording is used untouched (about 1 ms).
4. If the sound was changed, the text Tachys prepared while you talked is for the old sound, so
   the recording is recognised again after you let go.

## What it learns, and when

- **After every clear dictation**: the profile for that microphone (27 averages).
- **After a clean dictation of 3 to 14 seconds**: one practice run, 3 seconds later, only while you
  aren't dictating or in a meeting, and not in Low Power Mode. The dictation is mixed into one
  noisy scene in memory and recognised at each clean-up strength. The strength with the fewest
  wrong words for *your* voice wins. The right answer is what Scribe wrote for the clean sound.
- The shipped measurements count as 300 words of practice, and cleaning must win by 1.5 points.
- Kept: counts and averages in `chorus.json`. Not kept: audio and words. Nothing is uploaded.
  "Delete all" in Settings › Learning removes it.

Tried and dropped: training the head's last layer on your Mac. On unseen real noise it did nothing
(60.2% → 60.1%, 12 people).

## Measured

40 LibriSpeech clips, 753 words, Parakeet v2 on Linux (the int8 ONNX version, not the app's Core ML
one). Percent of words wrong; "0 dB" = noise as loud as the voice, "-5 dB" = louder. **Differences
under about 0.7 points mean nothing here**: the same clips with a rounding difference scored 5.31
and 4.65.

The whole chain, head included (the head decides per clip whether to clean):

| | As recorded | With Chorus | Clips cleaned |
| --- | --- | --- | --- |
| Clean | 1.3 | 1.3 | 0 of 40 |
| People talking, 0 dB | 18.2 | 11.7 | 40 |
| People talking, -5 dB | 62.4 | 54.1 | 40 |
| One other talker, 0 dB | 56.4 | 38.1 | 28 |
| Fan, 0 dB | 5.8 | 4.4 | 40 |
| Fan, -5 dB | 35.5 | 19.7 to 19.8 | 40 |
| Rain, -5 dB | 61.0 | 48.1 to 50.1 | 40 |
| Traffic, -5 dB | 22.8 | 14.1 to 14.5 | 40 |
| Birds, 0 dB | 3.5 | 2.8 | 37 |
| Birds, -5 dB | 9.7 | 6.0 | 37 |
| Wind, 0 dB | 1.3 | 1.7 (within chance) | 29 |
| Wind, -5 dB | 3.3 | no real change | 27 |
| Echo | 5.3 | 5.3 | 0 |

A range means every clip is cleaned but at 60 or 80%, depending on the member picked; both ends
were measured. Cleaning in wind and echo made no difference bigger than chance, so those two members
use the sound as recorded until your practice shows otherwise.

Mic profile: someone 4 to 14 dB quieter talks in a pause, new people and rooms (40 clips):

| | Before | With the profile |
| --- | --- | --- |
| Words wrong, all 40 clips | 31.3 | 18.1 |
| Words wrong, 23 clips on a known microphone | 31.3 | 16.7 |

The app leaves nobody out before 3 clear dictations on a microphone, so the second row is the one
that applies. **It can cut you:** 1 of the 40 clean clips lost 1.4 s of the reader's own speech
(5 words; clean speech went from 1.33 to 1.99). In 220 made-up takes with only you, moving up to
10 dB closer or further, it cut nothing, and removed about half of the other person. Stricter
settings only left more of the other person in. Settings › Learning › "Leave out other voices"
turns it off.

Head: right place 78.5% of the time on new people and new recordings (480 scenes): quiet, crowd
and echo 100%, steady 88%, outdoors 46%, wind 38%. Noise or no noise: 98.5%.

A Mac hands apps one finished microphone signal, not its separate microphones, so there is no
direction to use, only loudness, tone and echo.

**Not measured yet:** anything on a Mac. Speed, battery and wrong words with the app's own Core ML
model still need a run there.

## Where the sounds and models come from

- `crowd.wav`, `fan.wav`: Microsoft's MS-SNSD noise set, CC0 clips. Wind, birds, traffic and rain are
  made by `SceneMixer.swift`.
- Trained on: MS-SNSD CC0 clips and the CC-BY clips of ESC-10. ESC-50 as a set is non-commercial, so
  nothing that ships was trained on it.
- YAMNet (Google) and DPDFNet-8 (Ceva): Apache 2.0.

Rebuild them with `training/make_ear.py`, `make_cleaner.py`, `pack_net.py`, `head.py` and `mic_rule.py`.
`SmallNet.swift` gives the same numbers as ONNX Runtime 1.20.0: the largest difference was 0.000008 on
values up to 27, over 56 runs. `Scribe --selftest --suite chorus` checks the whole chain in about a
minute (`SelfTestChorus.swift`); it is also part of `--suite targeted`.
