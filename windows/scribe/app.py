"""Scribe for Windows: entry point and the app controller.

Threads:
    main     Qt event loop (main window, capsule, tray). Everything that touches widgets runs here.
    hook     pynput low-level keyboard hook (user mode); only emits a signal.
    workers  model download / load, each transcription, meeting processing, update checks.
Workers talk to the main thread only through Qt signals (queued across threads).

Nothing here needs or asks for administrator rights: files go to %LOCALAPPDATA%\\Scribe, start-at-
login is HKCU\\...\\Run, the keyboard hook and audio capture are per-user APIs, updates are swapped
by a cmd script running as the user.
"""

from __future__ import annotations

import argparse
import json
import logging
import os
import sys
import threading
import time
import traceback
from pathlib import Path

from . import APP_NAME, __version__, packaged, win32
from .config import (Settings, app_dir, meetings_dir, models_dir, resource_path, setup_logging,
                     speaker_models_dir, updates_dir)
from .model import Transcriber, ensure_model, is_installed, model_path, read_wav

log = logging.getLogger("scribe")

STORE_UPDATES = "Updates come from the Microsoft Store."
SOURCE_UPDATES = ("Installed from source: to update, paste the update command from the install instructions "
                  "into PowerShell.")


def updates_off_reason() -> str | None:
    """Why the built-in updater is off (MSIX: the Store updates it; source install: pip does), or None."""
    from .config import installed_from_source

    from . import ota

    if packaged.is_packaged():
        return STORE_UPDATES
    if ota.is_terminal_install():
        return None  # over-the-air updates (scribe/ota.py)
    if installed_from_source():
        return SOURCE_UPDATES
    return None


def _qt():
    from PySide6 import QtCore, QtGui, QtWidgets

    return QtCore, QtGui, QtWidgets


def load_fonts():
    from PySide6.QtGui import QFontDatabase

    # Inter 4.1 (SIL OFL), the typeface of the Mac app's Poster design; static weights (a variable font's
    # weight axis isn't applied by every Qt font engine). Inter Display ExtraBold = the big poster numbers.
    folder = resource_path("fonts")
    loaded = []
    for f in sorted(folder.glob("*.ttf")) if folder.is_dir() else []:
        if QFontDatabase.addApplicationFont(str(f)) >= 0:
            loaded.append(f.stem)
    log.info("fonts: %s", ", ".join(loaded) or "none loaded (Segoe UI)")


def app_icon():
    from PySide6.QtGui import QIcon

    p = resource_path("Scribe.ico")
    return QIcon(str(p)) if p.exists() else QIcon()


class Controller:
    """Owns the state; the UI pages call into it."""

    def __init__(self, qapp, test_opts: dict | None = None):
        QtCore, QtGui, QtWidgets = _qt()
        from .history import History
        from .meetings import MeetingStore
        from .recorder import FileRecorder, Recorder
        from .ui.capsule import Capsule

        self.qapp = qapp
        self.test = test_opts or {}
        self.settings = Settings.load()
        self.history = History(app_dir() / "scribe.db")
        self.meetings = MeetingStore(meetings_dir())
        fake = self.test.get("fake_mic")
        self.recorder = FileRecorder(fake) if fake else Recorder(self.settings.microphone)
        self.transcriber: Transcriber | None = None
        self.key = None
        self.busy = False
        self.meeting_state = "idle"
        self.meeting_progress = ("", None)
        self.capture = None
        self._mic_test = None
        self.update_status = "Not checked yet."
        self.update_ready = False
        self._update_pending = None
        import queue as _queue

        self._jobs: _queue.Queue = _queue.Queue()  # meeting processing, one at a time, in the background
        self.jobs_pending = 0
        self._jobs_lock = threading.Lock()
        self._job_worker = None
        self.events: list[str] = []  # for the smoke test
        self.last_result: dict = {}
        self.startup_pending = False

        class Bridge(QtCore.QObject):
            sig = QtCore.Signal(str, object)

        self.bridge = Bridge()
        self.bridge.sig.connect(self._on_signal, QtCore.Qt.ConnectionType.QueuedConnection)

        from .power import LidAction

        self.lid = LidAction(app_dir() / "lid-original.json")
        self.lid_message = ""
        self._meeting_awake = False
        self.apply_theme_setting(refresh=False)
        self.capsule = Capsule()
        self.capsule.open_settings.connect(lambda: self.show_window("settings"))
        from .ui.main_window import MainWindow

        self.window = MainWindow(self)
        self.download_window = None
        self._tray()
        self._tick = QtCore.QTimer()
        self._tick.timeout.connect(self._on_tick)
        self._tick.start(50)

    # ---- signals from worker threads -------------------------------------------------------

    def post(self, kind: str, payload=None):
        self.bridge.sig.emit(kind, payload)

    def _on_signal(self, kind: str, payload):
        try:
            self._handle(kind, payload)
        except Exception:  # noqa: BLE001
            log.exception("event %s failed", kind)

    def _handle(self, kind, payload):
        if kind == "key":
            self._key_event(payload)
        elif kind == "download_window":
            from .ui.download import DownloadWindow

            self.download_window = DownloadWindow(self.quit)
            self.download_window.setWindowIcon(app_icon())
            self.download_window.show()
        elif kind == "progress":
            st, fr, de = payload
            if self.download_window:
                self.download_window.update_progress(st, fr, de)
            if self.tray:
                self.tray.setToolTip(f"Scribe: {st}")
        elif kind == "ready":
            self.transcriber = payload
            if self.download_window:
                self.download_window.close_quietly = True
                self.download_window.hide()
                self.download_window.deleteLater()
                self.download_window = None
            self.apply_hotkey()
            if self.tray:
                self.tray.setToolTip(f"Scribe: hold {self.settings.hotkey} to dictate")
            self.capsule.show_state("done", f"Ready: hold {self.settings.hotkey} to dictate", hide_after_ms=2500)
            self.events.append("ready")
            if not self.test:
                try:
                    self.recover_meetings()
                except Exception:  # noqa: BLE001
                    log.exception("meeting recovery failed")
            if self.settings.check_updates and not self.test:
                self.check_updates(manual=False)
                QtCore, _, _ = _qt()
                self._update_timer = QtCore.QTimer()
                self._update_timer.timeout.connect(lambda: self.settings.check_updates and not self.update_ready
                                                   and self.check_updates(manual=False))
                self._update_timer.start(30 * 60 * 1000)  # looks every 30 min; checks GitHub every 4 hours
            res = None
            try:
                from . import ota

                res = ota.last_result(updates_dir()) if ota.is_terminal_install() else None
            except Exception:  # noqa: BLE001
                pass
            if res and res.get("time", 0) > time.time() - 600 and not self.test:
                self.capsule.show_state("done" if res.get("ok") else "problem",
                                        f"Updated to {res.get('version')}" if res.get("ok") else "The update didn't install",
                                        hide_after_ms=3500)
        elif kind == "fatal":
            _, _, QtWidgets = _qt()
            self.events.append("fatal:" + str(payload))
            if self.test:
                self.quit()
                return
            QtWidgets.QMessageBox.critical(None, "Scribe", payload)
            self.quit()
        elif kind == "result":
            self._deliver(payload)
        elif kind == "meeting_progress":
            st, fr = payload
            more = self.jobs_pending - 1
            self.meeting_progress = (st + (f" ({more} more waiting)" if more > 0 else ""), fr)
        elif kind == "meeting_done":
            self._settle_meeting_state()
            mp = self.window.pages["meetings"]
            if payload:
                mp.current_id = payload
            self.window.refresh_current() if self.window.current == "meetings" else None
            if self.tray:
                self.tray.showMessage("Scribe", "Your meeting notes are ready.", app_icon(), 4000)
        elif kind == "meeting_failed":
            self._settle_meeting_state()
            _, _, QtWidgets = _qt()
            QtWidgets.QMessageBox.warning(self.window, "Scribe", f"The meeting couldn't be processed:\n{payload}")
            self.window.refresh_current()
        elif kind == "startup_task":
            self.startup_pending = False
            log.info("start at login (startup task): %s", payload)
            if payload in packaged.STATE_NAMES.values():
                self.settings.start_at_login = payload in ("enabled", "enabled_by_policy")
                self.settings.save()
            if self.window.current == "settings":
                self.window.refresh_current()
        elif kind == "lid":
            self.lid_message = payload or ""
            if payload and self.tray:
                self.tray.showMessage("Scribe", payload, app_icon(), 6000)
            if self.window.current == "settings":
                self.window.refresh_current()
        elif kind == "update_status":
            self.update_status = payload
            if self.window.current == "settings":
                self.window.refresh_current()
        elif kind == "update_ready":
            self.update_ready = True
            if getattr(self, "_ota", None):
                auto = self.settings.auto_install_updates
                self.update_status = (f"Update ready: version {payload}. "
                                      + ("Scribe installs it by itself when you're not dictating or recording."
                                         if auto else "Click Restart to update."))
            else:
                self.update_status = f"Version {payload} is downloaded. Restart Scribe to finish updating."
            self.window.show_update_ready(payload)
            if self.tray:
                self.tray.showMessage("Scribe", self.update_status, app_icon(), 5000)
            if getattr(self, "_ota", None) and self.settings.auto_install_updates:
                QtCore, _, _ = _qt()
                QtCore.QTimer.singleShot(5_000, self._auto_install)

    # ---- startup -----------------------------------------------------------------------------

    def start(self, show_window: bool):
        threading.Thread(target=self._load_model, name="worker-load", daemon=True).start()
        if not self.test:
            self.apply_lid_setting(at_launch=True)
        if show_window:
            self.show_window("home")

    def _load_model(self):
        try:
            root = Path(self.test["model_dir"]) if self.test.get("model_dir") else models_dir()
            if not is_installed(root):
                self.post("download_window")
                ensure_model(root, progress=lambda st, fr, de: self.post("progress", (st, fr, de)))
            self.post("progress", ("Loading the speech model…", None, ""))
            t0 = time.time()
            t = Transcriber(model_path(root), self.settings.num_threads)
            self.last_result["model_load_seconds"] = round(time.time() - t0, 2)
            self.post("ready", t)
        except Exception as e:  # noqa: BLE001
            log.exception("model setup failed")
            self.post("fatal", f"Scribe could not set up the speech model:\n\n{e}")

    def _tray(self):
        QtCore, QtGui, QtWidgets = _qt()
        self.tray = None
        if not QtWidgets.QSystemTrayIcon.isSystemTrayAvailable():
            log.info("no system tray available")
            return
        t = QtWidgets.QSystemTrayIcon(app_icon())
        m = QtWidgets.QMenu()
        self._tray_hint = m.addAction(f"Hold {self.settings.hotkey} to dictate")
        self._tray_hint.setEnabled(False)
        m.addAction("Open Scribe", lambda: self.show_window("home"))
        self._tray_meet = m.addAction("Start a meeting recording", self._toggle_meeting)
        m.addAction("Settings…", lambda: self.show_window("settings"))
        m.addSeparator()
        m.addAction("Quit Scribe", self.quit)
        t.setContextMenu(m)
        t.setToolTip("Scribe (starting…)")
        t.activated.connect(lambda r: self.show_window(None) if r == QtWidgets.QSystemTrayIcon.ActivationReason.Trigger else None)
        t.show()
        self.tray = t
        self._tray_menu = m

    def show_window(self, page: str | None):
        if page:
            self.window.go(page)
        self.window.show()
        self.window.raise_()
        self.window.activateWindow()

    def show_credits(self):
        self.window.go("credits")

    # ---- settings helpers ----------------------------------------------------------------------

    def save_settings(self):
        self.settings.save()
        if hasattr(self, "_tray_hint") and self._tray_hint:
            self._tray_hint.setText(f"Hold {self.settings.hotkey} to dictate")

    def apply_theme_setting(self, refresh=True):
        from .ui import theme

        mode = self.settings.theme
        theme.set_dark(theme.system_prefers_dark() if mode == "system" else mode == "dark")
        if refresh:
            self.window.apply_theme()

    def set_theme(self, mode: str):
        self.settings.theme = mode
        self.save_settings()
        self.apply_theme_setting()

    def request_packaged_startup(self, on: bool | None = None):
        if self.startup_pending:
            return
        self.startup_pending = True

        def work():
            try:
                state = packaged.startup_state() if on is None else packaged.startup_set(on)
            except Exception:  # noqa: BLE001
                log.exception("packaged startup request failed")
                state = "unavailable:request"
            self.post("startup_task", state)

        threading.Thread(target=work, name="worker-startuptask", daemon=True).start()

    def apply_start_at_login(self, on: bool):
        if packaged.is_packaged():
            self.request_packaged_startup(on)
            return
        ok = win32.run_at_login_set(on, win32.exe_command("--background"))
        log.info("start at login %s: %s", "on" if on else "off", "ok" if ok else "failed")

    def apply_lid_setting(self, at_launch: bool = False):
        """Settings > Keep listening with the lid closed (see scribe/power.py)."""
        on = bool(self.settings.keep_listening_lid_closed)

        def work():
            try:
                ok = self.lid.at_launch(on) if at_launch else (self.lid.apply() if on else self.lid.restore())
                self.post("lid", "" if ok else self.lid.message or "Couldn't change the lid setting.")
            except Exception:  # noqa: BLE001
                log.exception("lid setting failed")

        threading.Thread(target=work, name="worker-lid", daemon=True).start()

    def _update_awake(self):
        from .power import stay_awake

        want = bool(self.recorder.active or self.meeting_state == "recording")
        if want != getattr(self, "_awake", False):
            self._awake = want
            try:
                stay_awake(want)
            except Exception:  # noqa: BLE001
                log.exception("SetThreadExecutionState failed")

    def apply_hotkey(self):
        from .hotkey import DictationKey

        if self.key is None:
            self.key = DictationKey(self.settings.hotkey_vk, self.settings.hotkey_mode,
                                    lambda ev: self.post("key", ev),
                                    accept_injected=bool(self.test.get("accept_injected")))
            try:
                self.key.start()
                self.events.append("hook")
            except Exception:  # noqa: BLE001
                log.exception("keyboard hook failed")
        else:
            self.key.configure(self.settings.hotkey_vk, self.settings.hotkey_mode)
            log.info("Hotkey now %s (%s)", self.settings.hotkey, self.settings.hotkey_mode)

    def saw_altgr(self) -> bool:
        return bool(self.key and self.key.saw_altgr)

    def apply_microphone(self):
        if not self.test.get("fake_mic"):
            self.recorder.device_name = self.settings.microphone

    def list_mics(self):
        from .recorder import list_microphones

        return list_microphones()

    def mic_test_start(self):
        from .recorder import Recorder

        self.mic_test_stop()
        self._mic_test = Recorder(self.settings.microphone)
        self._mic_test.start()

    def mic_test_stop(self):
        if self._mic_test is not None:
            try:
                self._mic_test.stop()
            except Exception:  # noqa: BLE001
                pass
            self._mic_test = None

    def mic_test_level(self) -> float:
        return self._mic_test.level if self._mic_test else 0.0

    def _on_tick(self):
        if self.key is not None:
            self.key.tick()

    # ---- dictation ----------------------------------------------------------------------------

    def _key_event(self, ev: str):
        self.events.append("key:" + ev)
        if ev == "start":
            self._begin_recording()
        elif ev == "stop":
            self._end_recording()
        elif ev == "cancel":
            if self.recorder.active:
                self.recorder.stop()
                self._update_awake()
            if self.capsule.state == "listening":
                self.capsule.hide_now()
        elif ev == "handsfree":
            if not self.recorder.active:
                self._begin_recording()
            self.capsule.show_state("listening", "Hands-free", level_fn=lambda: self.recorder.level)

    def _begin_recording(self):
        if self.busy or self.recorder.active:
            return
        if self.transcriber is None:
            self.capsule.show_state("problem", "Still loading the speech model", hide_after_ms=2000)
            return
        if self._mic_test is not None:
            self.mic_test_stop()
        try:
            self.recorder.start()
        except Exception:  # noqa: BLE001
            log.exception("microphone failed")
            self.capsule.show_state("problem", "No microphone", hide_after_ms=3500, fix=True)
            return
        self._target = win32.foreground_app()
        self._update_awake()
        self.capsule.show_state("listening", "Listening", level_fn=lambda: self.recorder.level)

    def _end_recording(self):
        if not self.recorder.active:
            return
        audio = self.recorder.stop()
        self._update_awake()
        sr = self.recorder.sample_rate
        if audio.size < sr * 0.25:
            self.capsule.hide_now()
            return
        self.busy = True
        self.capsule.show_state("thinking", "Thinking")
        threading.Thread(target=self._transcribe, args=(audio, sr), name="worker-asr", daemon=True).start()

    def _transcribe(self, audio, sr):
        from .textpipe import finish, word_count

        t0 = time.time()
        try:
            raw = self.transcriber.transcribe(audio, sr)  # type: ignore[union-attr]
            dt_ = time.time() - t0
            text = finish(raw, self.settings.text_settings())
            log.info("Transcribed %.1fs of audio in %.2fs (%d chars)", audio.size / sr, dt_, len(text))
            self.post("result", {"text": text, "raw": raw, "seconds": audio.size / sr, "decode": dt_,
                                 "words": word_count(text)})
        except Exception as e:  # noqa: BLE001
            log.exception("transcription failed")
            self.post("result", {"error": str(e)})

    def _deliver(self, r: dict):
        self.busy = False
        self.last_result.update({k: v for k, v in r.items() if k != "raw"})
        if r.get("error"):
            self.capsule.show_state("problem", "Something went wrong", hide_after_ms=3000)
            return
        text = r["text"]
        if not text:
            self.capsule.show_state("problem", "Didn't catch that", hide_after_ms=1800)
            return
        app_name, pid = getattr(self, "_target", ("", 0))
        try:
            self.history.add(text, r["raw"], app_name, r["words"], r["seconds"], self.settings.style,
                             keep_text=self.settings.keep_history)
        except Exception:  # noqa: BLE001
            log.exception("history write failed")
        out = text + (" " if self.settings.add_trailing_space else "")
        self._ins = {"app": app_name or "?", "words": r["words"], "chars": len(out),
                     "audio_s": round(r["seconds"], 1), "decode_ms": int(r.get("decode", 0) * 1000), "t0": time.time()}
        if pid and pid != os.getpid() and win32.focused_is_password():
            # never type dictation into a password box; it's kept in History only
            self._log_insert("none", "not typed (password field)")
            self.capsule.show_state("problem", "Not typed into a password box", hide_after_ms=2500)
            self.events.append("paste:password-skip")
            return
        blocked = win32.paste_blocked_for(pid) if pid and pid != os.getpid() else False
        if blocked:
            # Windows won't let a normal app type into an elevated one. Leave it on the clipboard.
            win32.clipboard_set_text(out)
            self._log_insert("clipboard", "copied only (target app runs as admin)")
            self.capsule.show_state("problem", f"Copied. {app_name or 'That app'} runs as admin: press Ctrl+V",
                                    hide_after_ms=5000)
            self.events.append("paste:clipboard-only")
            return
        if self.settings.paste_method == "type":
            win32.send_unicode_text(out)
            self._log_insert("type", "typed")
            self._done(app_name)
            return
        snapshot = win32.clipboard_snapshot() if self.settings.restore_clipboard else None
        if not win32.clipboard_set_text(out):
            n = win32.send_unicode_text(out)  # clipboard locked by another app: type it instead
            self._log_insert("type", "typed (clipboard busy)" if n else "failed (clipboard busy)")
            if n:
                self._done(app_name)
            else:
                self.capsule.show_state("problem", "Clipboard busy, couldn't paste", hide_after_ms=3000)
            return
        QtCore, _, _ = _qt()
        QtCore.QTimer.singleShot(40, lambda: self._paste_then_restore(snapshot, app_name))

    def learn_from_edit(self, old: str, new: str):
        """Learned fix-ups: 2 sightings, or your OK for a fix that would change an everyday word."""
        from .learning import FixLearner

        _, _, QtWidgets = _qt()
        fl = FixLearner(self.settings)
        now, ask = fl.observe(old or "", new or "")
        for h in ask[:2]:
            q = QtWidgets.QMessageBox.question(
                self.window, "Learn this fix?",
                f"When Scribe hears \u201c{h.old}\u201d, type \u201c{h.new}\u201d from now on?\n\n"
                "It's an everyday word, so Scribe asks first. You can remove it in Dictionary.")
            if q == QtWidgets.QMessageBox.StandardButton.Yes:
                fl.learn(h)
                now.append(h)
        self.save_settings()
        if now:
            self.capsule.show_state("done", "Learned: " + ", ".join(f"{h.old} \u2192 {h.new}" for h in now[:2]),
                                    hide_after_ms=2500)
            log.info("learned %d fix-up(s) from an edit", len(now))

    def _log_insert(self, method: str, outcome: str, extra: str = ""):
        """One scribe.log line per insertion, never the text (Mac 0.8.7 PasteLog)."""
        i = getattr(self, "_ins", {}) or {}
        log.info("insert: app=%s method=%s outcome=%s words=%s chars=%s audio=%ss decode=%sms total=%dms%s",
                 i.get("app"), method, outcome, i.get("words"), i.get("chars"), i.get("audio_s"), i.get("decode_ms"),
                 int(1000 * (time.time() - i.get("t0", time.time()))), (" " + extra) if extra else "")

    def _paste_then_restore(self, snapshot, app_name):
        QtCore, _, _ = _qt()
        seq0 = win32.clipboard_sequence()
        win32.send_ctrl_v()
        self._done(app_name)
        if snapshot is None:
            self._log_insert("paste", "pasted", "restore=off")
            return
        # Put the old clipboard back only after the target app has read it: wait until it has had the clipboard
        # open (the sequence number doesn't change on a read, so give it at least 450 ms and up to 1.5 s while
        # the clipboard is still busy), and never if something else replaced our text meanwhile.
        t0 = time.time()

        def try_restore():
            busy = win32.clipboard_busy()
            if busy and time.time() - t0 < 1.5:
                QtCore.QTimer.singleShot(100, try_restore)
                return
            if win32.clipboard_sequence() != seq0:
                self._log_insert("paste", "pasted", "restore=skipped (clipboard changed by another app)")
                return
            win32.clipboard_restore(snapshot)
            self._log_insert("paste", "pasted", f"restore={int(1000 * (time.time() - t0))}ms")

        QtCore.QTimer.singleShot(450, try_restore)

    def _done(self, app_name):
        self._last_dictation = time.time()
        self.events.append("pasted")
        self.capsule.show_state("done", f"Pasted into {app_name}" if app_name else "Done", hide_after_ms=1400)
        if self.window.isVisible() and self.window.current in ("home", "history"):
            self.window.refresh_current()

    # ---- meetings ------------------------------------------------------------------------------

    def _toggle_meeting(self):
        if self.meeting_state == "recording":
            self.stop_meeting()
        else:
            self.start_meeting()
            self.show_window("meetings")

    def start_meeting(self):
        from .capture import MeetingCapture

        if self.meeting_state == "recording":
            return  # (a meeting that is still being processed keeps going in the background)
        mid = self.meetings.new_id()
        self._meeting_id = mid
        self._meeting_started = time.time()
        try:
            self.capture = MeetingCapture(self.meetings.folder(mid), self.settings.microphone,
                                          self.settings.meeting_system_audio)
            self.capture.start()
        except Exception as e:  # noqa: BLE001
            _, _, QtWidgets = _qt()
            log.exception("meeting capture failed")
            QtWidgets.QMessageBox.warning(self.window, "Scribe", f"Couldn't start recording:\n{e}")
            self.capture = None
            return
        self.meeting_state = "recording"
        self._update_awake()
        self.window.set_recording(True)
        if hasattr(self, "_tray_meet"):
            self._tray_meet.setText("Stop the meeting recording")
        self.window.refresh_current() if self.window.current == "meetings" else None

    def stop_meeting(self):
        if self.meeting_state != "recording" or self.capture is None:
            return
        cap, self.capture = self.capture, None
        self.meeting_state = "processing"
        self._update_awake()
        self.meeting_progress = ("Saving the recording", None)
        if hasattr(self, "_tray_meet"):
            self._tray_meet.setText("Start a meeting recording")
        self.window.set_recording(False)
        self.window.refresh_current() if self.window.current == "meetings" else None
        title = "Meeting " + time.strftime("%a %d %b, %H:%M", time.localtime(self._meeting_started))

        mid, started = self._meeting_id, self._meeting_started

        stopped: dict = {}
        evt = threading.Event()

        def stop_now():  # the mic and loopback stop at once, even when another meeting is still processing
            try:
                stopped["r"] = cap.stop()
            except Exception as e:  # noqa: BLE001
                stopped["e"] = e
            evt.set()

        threading.Thread(target=stop_now, name="worker-stopcapture", daemon=True).start()

        def work():
            evt.wait()
            if "e" in stopped:
                raise stopped["e"]
            audio, sources = stopped["r"]
            if cap.problems:
                log.warning("capture problems: %s", cap.problems)
            self._process(title, started, audio, 16000, sources, mid)

        self._enqueue(work, title)

    # ---- background queue (Mac 0.8.7: meetings are processed one at a time while you keep working) ----

    def _enqueue(self, fn, label: str):
        with self._jobs_lock:
            self.jobs_pending += 1
        self._jobs.put((fn, label))
        if self._job_worker is None:
            self._job_worker = threading.Thread(target=self._job_loop, name="worker-meetings", daemon=True)
            self._job_worker.start()
        log.info("meeting queue: %s added (%d waiting or running)", label, self.jobs_pending)

    def _job_loop(self):
        while True:
            fn, label = self._jobs.get()
            ok, err = True, ""
            try:
                fn()
            except Exception as e:  # noqa: BLE001
                log.exception("meeting job %s failed", label)
                ok, err = False, str(e)
            with self._jobs_lock:
                self.jobs_pending -= 1
            if not ok:
                self.post("meeting_failed", err)

    def _settle_meeting_state(self):
        if self.capture is not None:
            self.meeting_state = "recording"
        else:
            self.meeting_state = "processing" if self.jobs_pending > 0 else "idle"
            self.window.set_recording(False)

    def recover_meetings(self):
        """Crash recovery: a meeting whose recording or processing was cut off comes back as "Recovered meeting"."""
        from .capture import mix_tracks, recoverable
        from .meetings import read_wav_any

        for folder in recoverable(self.meetings.root, skip=getattr(self, "_meeting_id", None)):
            mid = folder.name
            tries = folder / "recover-tries"
            try:
                n = int(tries.read_text()) if tries.exists() else 0
            except ValueError:
                n = 0
            tries.write_text(str(n + 1))
            try:
                created = time.mktime(time.strptime(mid[:15], "%Y%m%d-%H%M%S"))
            except ValueError:
                created = folder.stat().st_mtime
            title = "Recovered meeting " + time.strftime("%a %d %b, %H:%M", time.localtime(created))
            log.info("recovering meeting %s", mid)

            def work(folder=folder, mid=mid, created=created, title=title):
                if (folder / "audio.wav").exists():
                    audio, sr = read_wav_any(folder / "audio.wav")
                    sources = "recovered"
                else:
                    paths = [folder / "mic.wav", folder / "system.wav"]
                    sources = " + ".join(n for n, p in (("microphone", paths[0]), ("system audio", paths[1])) if p.exists())
                    audio, sr = mix_tracks(paths), 16000
                if audio.size < sr:
                    raise RuntimeError("too little audio to recover")
                self._process(title, created, audio, sr, sources + " (recovered)", mid)
                for n_ in ("mic.wav", "system.wav", "recover-tries"):
                    (folder / n_).unlink(missing_ok=True)

            self.meeting_state = "processing" if self.meeting_state == "idle" else self.meeting_state
            self._enqueue(work, title)

    def _process(self, title, created, audio, sr, sources, mid=None, num_speakers=0):
        from .meetings import build_meeting

        while self.transcriber is None:
            self.post("meeting_progress", ("Waiting for the speech model", None))
            time.sleep(0.5)
        m = build_meeting(self.meetings, title, created, audio, sr, self.transcriber, speaker_models_dir(),
                          self.settings.meeting_speaker_labels, sources, self.settings.meeting_keep_audio,
                          progress=lambda st, fr: self.post("meeting_progress", (st, fr)),
                          num_threads=self.settings.num_threads, mid=mid, num_speakers=num_speakers,
                          words_first=self.settings.meeting_words_first)
        self.post("meeting_done", m.id)

    def import_meeting(self, path: str):
        from .meetings import read_wav_any

        if self.meeting_state == "idle":
            self.meeting_state = "processing"
            self.meeting_progress = ("Reading the file", None)
        self.window.refresh_current()

        def work():
            audio, sr = read_wav_any(Path(path))
            self._process(Path(path).stem, time.time(), audio, sr, "imported file")

        self._enqueue(work, Path(path).name)

    def rerun_meeting(self, mid: str, num_speakers: int):
        from .meetings import read_wav_any

        m = self.meetings.load(mid)
        wav = self.meetings.root / mid / "audio.wav"
        if m is None or not wav.exists():
            _, _, QtWidgets = _qt()
            QtWidgets.QMessageBox.information(self.window, "Scribe", "This meeting's audio wasn't kept, so it can't be re-run.")
            return
        if self.meeting_state == "idle":
            self.meeting_state = "processing"
        self.window.refresh_current()

        def work():
            audio, sr = read_wav_any(wav)
            self._process(m.title, m.created, audio, sr, m.sources, mid, num_speakers)

        self._enqueue(work, m.title)

    # ---- updates -------------------------------------------------------------------------------

    def check_updates(self, manual: bool):
        from . import updater

        off = updates_off_reason()  # MSIX: the Store updates it; source install: the update command
        if off:
            self.update_status = off
            return
        from . import ota

        if not manual:
            stamp = app_dir() / "last-update-check"
            try:
                if time.time() - stamp.stat().st_mtime < (ota.CHECK_EVERY - 60 if ota.is_terminal_install() else 86400):
                    return
            except FileNotFoundError:
                pass
            stamp.write_text(str(time.time()), encoding="utf-8")
        if ota.is_terminal_install():
            self.post("update_status", "Checking…")

            def ota_work():
                try:
                    u = ota.check(__version__)
                    if u is None:
                        self.post("update_status", f"You're up to date ({__version__}).")
                    else:
                        self._ota = u
                        self.post("update_ready", u.version)
                except Exception as e:  # noqa: BLE001
                    log.info("update check failed: %s", e)
                    self.post("update_status", f"Couldn't check for updates ({e.__class__.__name__}).")

            threading.Thread(target=ota_work, name="worker-ota", daemon=True).start()
            return
        p = updater.pending(updates_dir())
        if p:
            self._update_pending = p
            self.post("update_ready", p["version"])
            return
        self.post("update_status", "Checking…")

        def work():
            try:
                info = updater.check(__version__)
                if info is None:
                    self.post("update_status", f"You're up to date ({__version__}).")
                    return
                self.post("update_status", f"Downloading version {info.version}…")
                folder = updater.download(info, updates_dir())
                self._update_pending = {"version": info.version, "folder": str(folder)}
                self.post("update_ready", info.version)
            except Exception as e:  # noqa: BLE001
                log.info("update check failed: %s", e)
                self.post("update_status", f"Couldn't check for updates ({e.__class__.__name__}).")

        threading.Thread(target=work, name="worker-update", daemon=True).start()

    def is_idle(self) -> bool:
        """Nothing is being recorded or processed (updates never interrupt a dictation or a meeting)."""
        return (not self.busy and not self.recorder.active and self.meeting_state == "idle" and self.capture is None
                and time.time() - getattr(self, "_last_dictation", 0) > 60)

    def _auto_install(self):
        QtCore, _, _ = _qt()
        if not getattr(self, "_ota", None) or not self.settings.auto_install_updates:
            return
        if not self.is_idle():
            QtCore.QTimer.singleShot(60_000, self._auto_install)  # try again in a minute
            return
        log.info("ota: installing %s by itself (Settings > Updates > Install updates automatically)", self._ota.version)
        self.restart_to_update()

    def restart_to_update(self):
        from . import ota, updater

        _, _, QtWidgets = _qt()
        if getattr(self, "_ota", None):
            if not self.is_idle() and self.meeting_state != "idle":
                QtWidgets.QMessageBox.information(self.window, "Scribe", "Scribe will update after the meeting is done.")
                return
            try:
                ota.install(self._ota, updates_dir(), relaunch=True, background=not self.window.isVisible())
            except Exception as e:  # noqa: BLE001
                log.exception("ota install failed to start")
                self.update_status = f"Couldn't start the update ({e.__class__.__name__})."
                return
            self.quit()
            return
        p = self._update_pending or updater.pending(updates_dir())
        target = updater.app_folder()
        if packaged.is_packaged() or not p or target is None:
            QtWidgets.QMessageBox.information(self.window, "Scribe", "No update is waiting (or Scribe is running from source).")
            return
        if not updater.folder_writable(target):
            QtWidgets.QMessageBox.information(
                self.window, "Scribe",
                f"Scribe's folder ({target}) isn't writable by your account, so it can't update itself there "
                "without admin rights. Move the Scribe folder somewhere of your own (like Documents) and try again. "
                f"The new version is unpacked in {p['folder']}.")
            os.startfile(p["folder"])  # type: ignore[attr-defined]
            return
        script = updater.write_apply_script(Path(p["folder"]), target, os.getpid(), updates_dir())
        updater.launch_apply(script)
        self.quit()

    # ---- quit ---------------------------------------------------------------------------------

    def quit(self):
        try:
            if not self.test:
                try:
                    self.lid.restore()  # put the lid-close action back the way it was
                except Exception:  # noqa: BLE001
                    log.exception("lid restore failed")
            if self.capture is not None:
                self.capture.stop()
            if self.key:
                self.key.stop()
            if self.tray:
                self.tray.hide()
        finally:
            self.qapp.quit()
            os._exit(0)


# ---------------------------------------------------------------------------------------------
# command line
# ---------------------------------------------------------------------------------------------


def selftest(wav: str, model_root: str | None, out: str | None) -> int:
    """Headless check used by CI: transcribe a wav and write the text (works in the windowed .exe)."""
    lines = []
    code = 1
    try:
        root = Path(model_root) if model_root else models_dir()
        d = ensure_model(root, progress=lambda st, fr, de: None)
        t0 = time.time()
        tr = Transcriber(d, Settings().num_threads)
        lines.append(f"load_seconds={time.time() - t0:.2f}")
        audio, sr = read_wav(Path(wav))
        t0 = time.time()
        text = tr.transcribe(audio, sr)
        lines.append(f"audio_seconds={audio.size / sr:.2f}")
        lines.append(f"decode_seconds={time.time() - t0:.2f}")
        lines.append(f"text={text}")
        code = 0 if text else 2
    except Exception:  # noqa: BLE001
        lines.append("error=" + traceback.format_exc().replace("\n", " | "))
    report = "\n".join(lines) + "\n"
    if out:
        Path(out).write_text(report, encoding="utf-8")
    if sys.stdout is not None:
        sys.stdout.write(report)
    return code


def privileges() -> dict:
    il = win32.integrity_level()
    names = {0x1000: "low", 0x2000: "medium", 0x2100: "medium-plus", 0x3000: "high", 0x4000: "system"}
    return {"is_admin": win32.is_user_admin(), "elevated": win32.is_elevated(),
            "integrity": names.get(il, str(il)), "integrity_rid": il}


def privcheck(out: str | None) -> int:
    """Everything Scribe does that touches the system, as the current (non-admin) user."""
    res: dict = {"version": __version__, **privileges(), **packaged.info()}
    ok = True
    try:
        p = app_dir() / "privcheck.tmp"
        p.write_text("ok", encoding="utf-8")
        p.unlink()
        res["localappdata_write"] = True
    except Exception as e:  # noqa: BLE001
        res["localappdata_write"] = f"failed: {e}"
        ok = False
    if packaged.is_packaged():
        res["data_dir"] = str(app_dir())
        res["data_dir_outside_view"] = str(packaged.visible_dir(app_dir()))
        t0 = time.monotonic()
        before = packaged.startup_state(refresh=True)
        t1 = time.monotonic()
        # Only probe the transition when initially off; preserve the user's prior setting.
        on_st = packaged.startup_set(True) if before == "disabled" else "not_attempted"
        t2 = time.monotonic()
        off_st = packaged.startup_set(False) if on_st == "enabled" else "not_attempted"
        res["startup_task"] = {"before": before, "after_enable": on_st, "after_disable": off_st,
                               "seconds": [round(t1 - t0, 2), round(t2 - t1, 2), round(time.monotonic() - t2, 2)]}
        # reported, not part of pass: Windows may want the user's OK to enable it
        res["updater"] = "off (Microsoft Store updates the package)"
    else:
        name = "ScribePrivcheck"
        cmd = win32.exe_command("--background")
        on = win32.run_at_login_set(True, cmd, name)
        got = win32.run_at_login_get(name)
        off = win32.run_at_login_set(False, cmd, name)
        res["hkcu_run_set"] = bool(on and got == cmd)
        res["hkcu_run_removed"] = bool(off and win32.run_at_login_get(name) is None)
        ok &= res["hkcu_run_set"] and res["hkcu_run_removed"]
    try:
        from pynput import keyboard

        seen = []
        lis = keyboard.Listener(win32_event_filter=lambda m, d: seen.append(1) or True)
        lis.start()
        lis.wait()
        time.sleep(0.5)
        res["keyboard_hook"] = lis.running
        lis.stop()
        ok &= bool(res["keyboard_hook"])
    except Exception as e:  # noqa: BLE001
        res["keyboard_hook"] = f"failed: {e}"
        ok = False
    try:
        from . import updater

        res["app_folder_writable"] = updater.folder_writable(updater.app_folder() or Path.cwd())
    except Exception as e:  # noqa: BLE001
        res["app_folder_writable"] = f"failed: {e}"
    try:
        import sounddevice as sd

        res["audio_devices"] = len(sd.query_devices())
    except Exception as e:  # noqa: BLE001
        res["audio_devices"] = f"unavailable: {e.__class__.__name__}"
    res["pass"] = bool(ok)
    text = json.dumps(res, indent=1)
    if out:
        Path(out).write_text(text, encoding="utf-8")
    if sys.stdout is not None:
        print(text)
    return 0 if ok else 1


def _crash_report(where: str) -> None:
    """Log an uncaught error (windowed builds have no console) and keep a copy in error.txt."""
    text = traceback.format_exc()
    try:
        log.error("%s stopped with an error:\n%s", where, text)
    except Exception:  # noqa: BLE001
        pass
    try:
        (app_dir() / "error.txt").write_text(text, encoding="utf-8")
    except Exception:  # noqa: BLE001
        pass


def _hard_exit(code: int) -> None:
    """Test modes: flush the log and leave without interpreter/Qt teardown (it can hang on Windows)."""
    try:
        logging.shutdown()
    except Exception:  # noqa: BLE001
        pass
    try:
        sys.stdout and sys.stdout.flush()
        sys.stderr and sys.stderr.flush()
    except Exception:  # noqa: BLE001
        pass
    os._exit(int(code) if isinstance(code, int) else 1)


def main(argv=None) -> int:
    argv = list(sys.argv[1:] if argv is None else argv)
    test_mode = any(a in ("--screenshots", "--smoke", "--privcheck") for a in argv)
    try:
        code = _main(argv)
    except SystemExit:
        raise
    except BaseException:  # noqa: BLE001
        # Uncaught: a windowed PyInstaller exe would show a modal traceback box and sit there (that
        # was the CI "hang" in --screenshots). Log it instead; in test modes, exit at once.
        _crash_report("Scribe")
        if test_mode:
            _hard_exit(70)
        raise
    if test_mode:
        _hard_exit(code)
    return code


def _main(argv) -> int:
    p = argparse.ArgumentParser(prog="Scribe", allow_abbrev=False)
    p.add_argument("--version", action="store_true")
    p.add_argument("--background", action="store_true", help="start in the tray without opening the window")
    p.add_argument("--selftest", metavar="WAV", help="transcribe a wav file and exit")
    p.add_argument("--selftest-suite", action="store_true", help="run the WER + meeting self-tests (see scribe/selftest.py)")
    p.add_argument("--privcheck", action="store_true", help="check every per-user system action works without admin")
    p.add_argument("--smoke", action="store_true", help="start the full app, dictate a test file, then quit")
    p.add_argument("--screenshots", metavar="DIR", help="save UI screenshots (synthetic demo data) and quit")
    p.add_argument("--meeting-json", help="meeting.json to show in --screenshots")
    p.add_argument("--fake-mic", help="(tests) use this wav instead of the microphone")
    p.add_argument("--seconds", type=float, default=120)
    p.add_argument("--model-dir", help="folder that holds (or will hold) the speech model")
    p.add_argument("--out", help="write test results to this file")
    p.add_argument("--download-model", action="store_true", help="download the speech model and exit")
    p.add_argument("--make-shortcut", action="store_true",
                   help="(from-source install) create Start menu > Scribe for pythonw -m scribe_win and exit")
    p.add_argument("--update-now", action="store_true",
                   help="(terminal install) check GitHub for a newer version; if there is one, install it and exit")
    p.add_argument("--no-relaunch", action="store_true", help="with --update-now: don't start Scribe afterwards")
    p.add_argument("--updated", action="store_true", help=argparse.SUPPRESS)
    p.add_argument("--lid-test", action="store_true",
                   help="(CI) save, set and restore the power plan's lid-close action, then exit")
    p.add_argument("--fetch-speaker-models", action="store_true",
                   help="download the two small speaker models (meetings) into %%LOCALAPPDATA%%\\Scribe\\models and exit")
    args, rest = p.parse_known_args(argv)

    if args.version:
        if args.out:
            Path(args.out).write_text(__version__, encoding="utf-8")
        if sys.stdout is not None:
            print(__version__)
        return 0
    setup_logging()
    log.info("Scribe %s (%s)", __version__, json.dumps({**privileges(), **packaged.info()}))
    if args.download_model:
        ensure_model(Path(args.model_dir) if args.model_dir else models_dir(),
                     progress=lambda st, fr, de: print(f"\r{st} {de}      ", end="", flush=True) if sys.stdout else None)
        return 0
    if args.make_shortcut:
        from .shortcut import start_menu_shortcut

        lnk = start_menu_shortcut()
        log.info("shortcut written: %s", lnk)
        if sys.stdout is not None:
            print(lnk)
        return 0
    if args.update_now:
        from . import ota

        return ota.update_now(__version__, updates_dir(), not args.no_relaunch, Path(args.out) if args.out else None)
    if args.lid_test:
        from .power import selftest as lid_selftest

        return lid_selftest(app_dir() / "lid-original.json", Path(args.out) if args.out else None)
    if args.fetch_speaker_models:
        from .speaker_fetch import fetch

        return fetch(models_dir())
    if args.selftest:
        return selftest(args.selftest, args.model_dir, args.out)
    if args.selftest_suite:
        from .selftest import main as suite

        return suite(rest + (["--out", args.out] if args.out else []))
    if args.privcheck:
        return privcheck(args.out)

    win32.enable_dpi_awareness()
    QtCore, QtGui, QtWidgets = _qt()
    QtWidgets.QApplication.setHighDpiScaleFactorRoundingPolicy(QtCore.Qt.HighDpiScaleFactorRoundingPolicy.PassThrough)
    qapp = QtWidgets.QApplication([sys.argv[0]])
    qapp.setApplicationName(APP_NAME)
    qapp.setQuitOnLastWindowClosed(False)
    qapp.setWindowIcon(app_icon())
    load_fonts()

    if args.screenshots:
        from .shots import take_screenshots

        try:
            return take_screenshots(qapp, Path(args.screenshots), args.meeting_json)
        except Exception:  # noqa: BLE001
            _crash_report("screenshots")
            return 70

    if not args.smoke and not win32.single_instance():
        QtWidgets.QMessageBox.information(None, "Scribe", "Scribe is already running. Look for its icon in the system tray.")
        return 0
    if args.smoke:
        from .shots import run_smoke

        return run_smoke(qapp, Controller, args)
    background = args.background or packaged.launched_at_login()
    ctl = Controller(qapp)
    ctl.start(show_window=not background)
    return qapp.exec()
