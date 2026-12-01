# NOTSOFAR-1 real room recordings

Microsoft's NOTSOFAR-1 Recorded Meeting Dataset is distributed under
[Creative Commons Attribution 4.0 International](https://creativecommons.org/licenses/by/4.0/).
The [publisher's dataset license notice](https://huggingface.co/datasets/microsoft/NOTSOFAR/blob/ba8fd0f034ce185fe4d24f47e53b4b8194795f07/README.md#data-license)
and [license text](LICENSE.txt) cover the audio and reference annotations. CC BY 4.0 permits
using and adapting these recordings for tests and redistributing the excerpts with attribution.

Source: [Microsoft NOTSOFAR, recorded dev-set-1](https://huggingface.co/datasets/microsoft/NOTSOFAR/tree/ba8fd0f034ce185fe4d24f47e53b4b8194795f07/benchmark-datasets/dev_set/240825.1_dev1/MTG).
Both source sessions carry the collector's `#TransientNoise=high` tag. The clips preserve the noise,
room acoustics and overlapping speech captured by the device. No noise was added. There is no calibrated SNR.

| Fixture | Source session and channel | Excerpt (seconds from source start) | Reference speakers |
|---|---|---:|---:|
| `MTG_30884` | `MTG_30884/sc_meetup_0/ch0.wav` | 60–120 | 6 |
| `MTG_30921` | `MTG_30921/sc_meetup_0/ch0.wav` | 30–90 | 5 |

The WAVs are sample-exact crops of the original mono 16 kHz PCM. The RTTM references use absolute
word intervals from each session's `gt_transcription.json`, rebased and clipped to the excerpt,
rounded to 10 ms, and merged where intervals touch or overlap for the same speaker.
They contain only timing and clip-local speaker labels.

The noisy suite finds this directory next to the AMI WAV passed via `--meeting-wav`.
Use `--real-noise-dir <path>` to specify its location explicitly. The suite scores the full
60-second excerpts independently of the AMI `--seconds` and `--snrs` settings.
