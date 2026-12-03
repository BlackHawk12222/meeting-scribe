# Scribe for Windows (preview)

A separate Windows app (Python, PySide6, Microsoft ONNX Runtime) that brings Scribe's dictation and meetings to
Windows. The Mac app (SwiftUI, in `Sources/`) does not run on Windows and shares no code with this
folder. **It never needs administrator rights** (see "No admin, ever" below).

| Piece | How |
| --- | --- |
| Dictation key | Low-level keyboard hook (pynput, user mode). Right Alt by default; Right Ctrl, Right Shift, Caps Lock, F8–F15, … in Settings. Hold to talk, double-tap for hands-free, or press-to-toggle. The key is swallowed so apps never see it. |
| AltGr | When Right Alt is the key, the fake Left Ctrl that AltGr layouts send (scan 0x21D) is swallowed too; Settings warns when the layout uses AltGr. |
| Microphone | sounddevice (PortAudio, shared mode), picker + level test in Settings |
| Speech to text | NVIDIA Parakeet TDT 0.6B v2 int8 ONNX on Microsoft's onnxruntime (features + TDT decoding in scribe/engine.py), on the CPU |
| Text | Styles Natural / Polished / Exact (rules only, no cloud), Boost my words (respells your terms, never everyday English words), Dictionary fix-ups |
| Insert text | Clipboard + Ctrl+V (SendInput), then the previous clipboard is put back; or "Type it" (Unicode keystrokes). If the target app runs as admin (Windows blocks typing into it), the text stays on the clipboard and the capsule says "press Ctrl+V". |
| Capsule | Black `#141416` pill (Poster design): Listening (red dot, waveform, timer), Thinking, Done ("Pasted into Notepad"), Problem (+ Open Settings). Never takes focus. |
| History + stats | SQLite in `%LOCALAPPDATA%\Scribe\scribe.db`: words this week, streak, words per minute, 26-week heatmap, Where you talk. Optional: keep counts only, no text. |
| Meetings | Microphone + system audio (WASAPI loopback via soundcard, no driver), speaker labels (diarization in scribe/engine.py on onnxruntime: pyannote segmentation 3.0 + NeMo TitaNet small), transcript, notes by rules (summary, outline, action items with owners, decisions), search, Markdown/PDF export, name speakers, re-run with a speaker count, import a WAV. Consent reminder when recording starts. |
| Main window | Home, History, Meetings, Dictionary, Settings, Credits & licenses; light/dark (follows Windows or forced) |
| Updates | Terminal install (0.3.0+): over the air. At start and every 4 hours Scribe reads the `windows` branch's commit and the `__version__` at that commit, shows "Update ready", and (Settings › Updates › Install updates automatically, on by default) pip-reinstalls itself into its own venv from that commit's zip and restarts, never during a dictation or meeting (`scribe/ota.py`). Scribe.exe build: GitHub releases tagged `windows-*`, swapped on restart by a cmd script running as the user |
| Lid closed | Settings › Dictation › "Keep listening with the lid closed" (on): while Scribe runs the power plan's lid-close action is "Do nothing" (powercfg, per user, originals saved in `lid-original.json` and put back on quit / when turned off); `SetThreadExecutionState` keeps the PC awake while recording (`scribe/power.py`) |
| Look | Poster A (Mac 0.8.7 DESIGN.md): Inter 4.1 bundled (SIL OFL), indigo/coral/green/black tiles, hairlines, 68 px rail, Home, History, Meetings, Dictionary, Profile, Settings, light and dark |
| Package | PyInstaller one-folder build: `Scribe-Windows.zip` (portable) and `Scribe-Windows-Setup.exe` (per-user Inno Setup). Unsigned. |

## No admin, ever

- `Scribe.exe` has an `asInvoker` manifest (`packaging/Scribe.manifest`), `uiAccess=false`.
- Portable zip: unzip anywhere you can write (Documents, Desktop) and run `Scribe.exe`.
- Installer: `PrivilegesRequired=lowest`, installs to `%LOCALAPPDATA%\Programs\Scribe`, uninstall entry in HKCU.
- Everything Scribe writes is in `%LOCALAPPDATA%\Scribe` (settings, history, meetings, model, log, updates).
- Start at login is opt-in and uses `HKCU\Software\Microsoft\Windows\CurrentVersion\Run`.
- No services, drivers, HKLM keys, Program Files, firewall rules or UAC prompts.
- CI gate `tests/check_no_admin.py` fails the build if an exe manifest or the installer script asks for
  more, and CI launches the packaged app, the installer and the uninstaller as a non-admin,
  medium-integrity user (`tests/run_limited.py`, Windows Safer API).
- SmartScreen's "Windows protected your PC" (unknown publisher) is not an admin prompt: click
  **More info → Run anyway**. Only paid code signing removes it.

## Run from source (Windows, Python 3.10+)

```powershell
cd windows
pip install -r requirements.txt
python packaging\fetch_speaker_models.py speaker-models   # optional, for speaker labels from source
python run_scribe.py
```

## Terminal install (no Scribe.exe, no admin)

`install/terminal-install.txt` has three PowerShell blocks to paste (install, update, uninstall). The
install block puts Python 3.12 (python.org, per user) in place if needed, makes
`%LOCALAPPDATA%\Scribe\venv`, pip-installs this folder from the `windows` branch with exact pins
(`pyproject.toml`, same list as `requirements-source.txt`), fetches the speaker models and adds
Start menu › Scribe (`pythonw.exe -m scribe_win`). The built-in updater is off for this kind of
install (the update block updates it). CI runs the exact blocks as a limited user, once in
Constrained Language Mode, and writes an Authenticode report of every .exe/.dll/.pyd installed
(`ci-out/windows-sac-dll-report.md`).

## Microsoft Store (MSIX)

`packaging/build_msix.ps1` turns `dist\Scribe` into an unsigned `Scribe-Windows.msix`
(full-trust desktop app, `runFullTrust` + microphone, StartupTask off until the user turns it on,
`scribe-app.exe` alias). Identity comes from the repository variables `MSIX_IDENTITY_NAME`,
`MSIX_PUBLISHER`, `MSIX_PUBLISHER_DISPLAY_NAME`, `MSIX_DISPLAY_NAME` (placeholders
`SCRIBE-PLACEHOLDER.Scribe` / `CN=SCRIBE-PLACEHOLDER` until set). When packaged, the self-updater is
off (the Store updates it), start at login uses the StartupTask, and data that Scribe writes to
`%LOCALAPPDATA%\Scribe` really lands in `%LOCALAPPDATA%\Packages\<PackageFamilyName>\LocalCache\Local\Scribe`
(Settings › Your data shows and opens that folder; Windows deletes it on uninstall). CI signs a copy
with a throwaway self-signed certificate on the runner only, installs it, runs the tests from the
packaged install, and runs the App Certification Kit if the runner has it.

## Test and build

```powershell
pip install -r requirements-build.txt
python tests\test_units.py
python tests\test_transcribe.py ..\Resources\SelfTest\dictation_sample.wav ..\Resources\SelfTest\dictation_sample.txt --model-dir models
powershell -ExecutionPolicy Bypass -File packaging\build.ps1      # dist\Scribe, Scribe-Windows.zip, Scribe-Windows-Setup.exe (if Inno Setup 6 is installed)
python tests\check_no_admin.py --dist dist\Scribe --setup Scribe-Windows-Setup.exe --iss packaging\Scribe.iss --src scribe
dist\Scribe\Scribe.exe --selftest-suite --models models --speaker-models speaker-models --clips ..\Tests\librispeech --out suite.json
python tests\run_limited.py -- dist\Scribe\Scribe.exe --privcheck --out priv.json
```

Other built-in test modes: `--smoke` (full app, one dictation from `--fake-mic file.wav`),
`--screenshots DIR` (synthetic demo data; point `LOCALAPPDATA` at a temp folder first).

CI: `.github/workflows/windows.yml` (push to the `windows` branch or run by hand) runs all of the
above on `windows-latest` and uploads the `Scribe-Windows` artifact. It publishes nothing.

## Publishing a Windows update (later, by hand)

The updater (`scribe/updater.py`) only looks at releases whose tag starts with `windows-`, so Mac
releases are never picked up. To publish version X.Y.Z:

1. Set `__version__ = "X.Y.Z"` in `scribe/__init__.py`, push to `windows`, wait for CI to pass.
2. Download the artifact; rename the zip to `Scribe-Windows-X.Y.Z.zip`.
3. Create a GitHub release with tag `windows-vX.Y.Z` (mark it pre-release while in preview; the
   updater skips pre-releases unless allowed) and attach the zip, its `Scribe-Windows-X.Y.Z.zip.sha256`
   (one line: the hex SHA-256) and optionally `Scribe-Windows-Setup.exe`. GitHub also reports an asset
   `digest`; Scribe accepts either and refuses an update with no checksum.
4. Running copies find it within a day (Settings › Updates › Check now to test), download it to
   `%LOCALAPPDATA%\Scribe\updates`, and swap it in on "Restart to update".

## Not in this preview

Apple Intelligence-style AI notes or polish (rules only here), the Tachys speed engine, voice
profiles / People page, learn-from-my-fixes, other languages, code signing.

## Credits

NVIDIA Parakeet TDT 0.6B v2 and NeMo TitaNet small (CC BY 4.0), pyannote segmentation 3.0 (MIT),
ONNX Runtime (MIT), sherpa-onnx model exports (Apache 2.0), Qt / PySide6 and pynput (LGPL 3.0), and others: Settings › About ›
Credits & licenses, or `licenses/licenses.json`.
