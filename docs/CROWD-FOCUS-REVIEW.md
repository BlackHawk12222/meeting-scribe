# Crowd Focus preview: review and benchmark plan

## What this branch changes

- Adds an opt-in **Settings → Dictation → Microphone → Crowd Focus (preview)** switch. The ordinary dictation path remains the default. It does not change macOS Mic Mode, the configured microphone, or meeting audio.
- On 16 kHz dictation audio, applies a mild rumble filter and smooth downward expander only when a measurable, reasonably steady noise floor can be estimated from quiet frames. Keeps quiet, clipped, or unsupported recordings unchanged. Speech peaks and neighboring consonants are protected. No audio is sent off-device or written by this stage.
- With pre-existing Only my voice and enrollment enabled, the conservative path uses two embedding windows from the original audio. It removes a chunk only if both strongly disagree; short chunks, disagreements, unavailable embeddings, and regions beyond the probe budget stay in. It is not a speaker separator.
- Runs fresh VAD for processed audio instead of using confidence or speculative text from the unprocessed buffer. Existing model weights, meeting recordings, live microphone watchdog, Pro gating and updater are unchanged.

## Next experiment: voices talking at the same time

Apple documents Standard, Voice Isolation and Wide Spectrum as system modes, not two simultaneous streams from one input. Use one supported route and compare macOS modes in separate A/B recordings. For true overlap, test a small, licensed, on-device target-speaker separation model conditioned on the existing optional enrollment; measure it against raw and current processing before using it. Compare the Mac mic and a close-positioned LARK input before assuming that a new model is the best first step. See [Apple Mic Modes](https://support.apple.com/guide/mac-help/use-mic-modes-mchle82b42f0/mac) and [ICASSP personalized DNS](https://www.microsoft.com/en-us/research/publication/icassp-2023-deep-noise-suppression-challenge/).

## Acceptance gates (proposed, not measured)

- Hold out people, rooms, and microphones from tuning. Compare off/on using identical 16 kHz fixtures: quiet speech; fans/HVAC; café chatter; alternating speech; overlap at −8, −4 and 0 dB interferer-to-target ratios; distant and close microphones; no enrollment and mismatched enrollment. Real crowd clips require consent; do not upload them or their transcripts.
- Measure target word error rate, deleted target words, false words from other speakers per minute, and hotkey-release-to-paste P50/P95 on the target Mac. Seek at least 25% fewer false words without worse target deletion in crowd cases, no more than +2 percentage points of clean target WER, and no more than +200 ms P95 latency; reject any approach that misses the guardrails. Report per noise class and device, not an unmeasured “10×.”
- Current self-tests measure synthetic noise attenuation, sample count, quiet bypass, safe filtering and unknown cases. They do not demonstrate improved real-world WER or mixed-speaker separation. Run targeted tests and the real benchmark before enabling this by default.

Review focus: clean-path equivalence, actor/session state before fresh VAD, clipping and low-volume behavior, and whether the extra voice probes pay for their latency. Do not merge or release as part of this trial.
