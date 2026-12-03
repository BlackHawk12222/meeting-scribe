Scribe for Windows (preview)
============================

Hold a key, talk, let go: your words are typed where your cursor is. Record meetings and get a
transcript with speaker labels, action items and decisions. Everything runs on this PC.
Scribe never needs administrator rights.

First run
  1. Unzip this folder anywhere you like (for example Documents\Scribe). Keep the files together.
  2. Double-click Scribe.exe.
     Windows may say "Windows protected your PC" because this preview isn't signed. That is not an
     admin prompt: click "More info", then "Run anyway".
  3. Scribe downloads its speech model once (about 480 MB, about 650 MB unpacked) into
     %LOCALAPPDATA%\Scribe\models. A window shows the progress.
  4. When the black capsule says "Ready", click into any text box, hold Right Alt, speak, let go.
     Tap the key twice quickly for hands-free; press once more to finish.

The Scribe window (tray icon > Open Scribe)
  Home        your words this week, streak, speed, where you talk
  History     every dictation (copy, edit, delete)
  Meetings    Record (top right) captures your mic and what the PC plays; notes follow
  Dictionary  Boost my words and fix-ups
  Settings    key, microphone, style, meetings, start at login, updates, credits

Good to know
  - If nothing is heard: Windows Settings > Privacy & security > Microphone >
    "Let desktop apps access your microphone".
  - Apps running as administrator don't accept typing from normal apps; Scribe leaves the text on
    the clipboard and tells you to press Ctrl+V.
  - On keyboards that use AltGr for characters, pick another key in Settings.
  - Your data: %LOCALAPPDATA%\Scribe. To remove Scribe, quit it from the tray and delete this folder
    and that one.
  - English only in this preview.

Credits: NVIDIA Parakeet TDT 0.6B v2 and NeMo TitaNet (CC BY 4.0), pyannote segmentation 3.0 (MIT),
ONNX Runtime (MIT), sherpa-onnx model exports (Apache 2.0), Qt/PySide6 and pynput (LGPL 3.0). See NOTICE.txt and Settings > About.
