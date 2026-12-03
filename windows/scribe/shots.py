"""Test helpers built into the app: UI screenshots and the full-app smoke test.

--screenshots DIR   Seeds a SYNTHETIC demo history (sentences from LibriSpeech references, spread
                    over recent days, apps chosen round-robin) into the current %LOCALAPPDATA%\\Scribe
                    if it's empty, plus a meeting (the real self-test meeting.json if given), then saves
                    each page in light and dark and the capsule states. CI points LOCALAPPDATA at a
                    temp folder first, so a real user's data is never touched. The numbers on these
                    screenshots are demo data, not measurements.
--smoke             Starts the whole app (tray, main window, keyboard hook, model), dictates a test
                    wav through the same path as a real key press, pastes into a test text box and
                    writes a JSON report.
"""

from __future__ import annotations

import json
import logging
import random
import time
from pathlib import Path

log = logging.getLogger("scribe")

DEMO_TEXTS = [
    "The scene is absolutely Arcadian.",
    "Can we move the review to Thursday afternoon?",
    "When I was a young man I thought Paul was making too much of his call.",
    "Push the new build to GitHub and send the link to the team.",
    "All the morning they trudged up the mountain path.",
    "Remember to export the slides as a PDF before the meeting.",
    "Thanks for the notes, I'll go through them tonight.",
    "Ye may not see his worship now.",
]
DEMO_APPS = ["Chrome", "Word", "Slack", "Notepad", "Outlook", "VS Code"]


def seed_demo(ctl, meeting_json: str | None) -> None:
    from . import meetings as mt

    if ctl.history.count() == 0:
        rnd = random.Random(7)
        now = time.time()
        for day in range(0, 120):
            if rnd.random() < (0.35 if day > 14 else 0.85):
                for _ in range(rnd.randint(1, 6)):
                    t = DEMO_TEXTS[rnd.randrange(len(DEMO_TEXTS))]
                    w = len(t.split())
                    ctl.history.add(t, t, DEMO_APPS[min(len(DEMO_APPS) - 1, int(rnd.expovariate(0.7)))], w,
                                    w / rnd.uniform(2.2, 3.0), "natural",
                                    ts=now - day * 86400 - rnd.randint(0, 30000))
    if not ctl.meetings.all():
        if meeting_json and Path(meeting_json).exists():
            d = json.loads(Path(meeting_json).read_text(encoding="utf-8"))
            m = mt.Meeting(**{k: v for k, v in d.items() if k in mt.Meeting.__dataclass_fields__})
            m.title = "Synthetic two-voice test (self-test output)"
        else:
            lines = [mt.Line(0, 5, "S1", "Okay, let's go through the launch checklist."),
                     mt.Line(5.5, 12, "S2", "I'll update the release notes by Friday."),
                     mt.Line(12.5, 20, "S1", "We decided to ship the preview to testers first."),
                     mt.Line(20.5, 27, "S2", "Can you send the download link to everyone?")]
            m = mt.Meeting(id=ctl.meetings.new_id(), title="Demo meeting (synthetic)", created=time.time() - 3600,
                           duration=27, lines=lines, diarized=True, sources="demo data")
            mt.refresh_notes(m)
        m.speakers = {"S1": "Alex", "S2": "Sam"} if not m.speakers else m.speakers
        mt.refresh_notes(m)
        ctl.meetings.save(m)


def _pump(qapp, ms: int = 250):
    end = time.time() + ms / 1000
    while time.time() < end:
        qapp.processEvents()
        time.sleep(0.01)


def take_screenshots(qapp, out: Path, meeting_json: str | None) -> int:
    from PySide6.QtCore import QPoint, QRect
    from PySide6.QtGui import QColor, QPainter, QPixmap

    from .app import Controller

    out.mkdir(parents=True, exist_ok=True)
    ctl = Controller(qapp, {"screenshots": True})
    seed_demo(ctl, meeting_json)
    w = ctl.window
    w.resize(1240, 820)
    w.show()
    _pump(qapp, 600)
    saved = []
    for theme in ("light", "dark"):
        ctl.settings.theme = theme
        ctl.apply_theme_setting()
        shots = [("home", None), ("history", None), ("meetings", None), ("dictionary", None), ("profile", None)]
        shots += [("settings", sec) for sec in w.pages["settings"].SECTIONS] + [("credits", None)]
        for page, sec in shots:
            w.go(page)
            if sec:
                w.pages["settings"].open(sec)
            t0 = time.time()
            _pump(qapp, 900)
            tag = page + ("-" + sec.lower().replace(" ", "-") if sec else "")
            name = out / f"{tag}-{theme}.png"
            w.grab().save(str(name))
            log.info("screenshot %s (%.1fs)", name.name, time.time() - t0)
            saved.append(name.name)
    # capsule states on a plain backdrop
    states = [("listening", "Listening"), ("thinking", "Thinking"), ("done", "Pasted into Notepad"),
              ("problem", "No microphone")]
    pics = []
    for st, msg in states:
        ctl.capsule.show_state(st, msg, level_fn=(lambda: random.random() * 0.8) if st == "listening" else None,
                               fix=(st == "problem"))
        _pump(qapp, 500)
        pics.append(ctl.capsule.grab())
    ctl.capsule.hide_now()
    width = max(p.width() for p in pics) + 48
    height = sum(p.height() + 16 for p in pics) + 32
    for tag, bg in (("light", "#EDEDF0"), ("dark", "#1C1C1F")):
        canvas = QPixmap(width, height)
        canvas.fill(QColor(bg))
        painter = QPainter(canvas)
        y = 16
        for pm in pics:
            painter.drawPixmap(QPoint(24, y), pm)
            y += pm.height() + 16
        painter.end()
        name = "capsule-states.png" if tag == "light" else "capsule-states-dark.png"
        canvas.save(str(out / name))
        saved.append(name)
    (out / "screenshots.json").write_text(json.dumps({"files": saved, "data": "synthetic demo data"}, indent=1),
                                          encoding="utf-8")
    _ = QRect
    return 0


def run_smoke(qapp, Controller, args) -> int:
    """Full app start as the current user, one dictation through the real pipeline, then quit."""
    from PySide6.QtCore import QTimer
    from PySide6.QtWidgets import QLineEdit

    from . import win32
    from .app import privileges

    report: dict = {"privileges": privileges(), "steps": []}
    opts = {"fake_mic": args.fake_mic, "model_dir": args.model_dir, "smoke": True}
    t_start = time.time()
    ctl = Controller(qapp, opts)
    ctl.start(show_window=True)
    box = QLineEdit()
    box.setWindowTitle("Scribe smoke test target")
    box.resize(700, 40)
    state = {"phase": "wait_ready", "t": time.time()}

    def finish(code: int):
        report["seconds"] = round(time.time() - t_start, 1)
        report["events"] = ctl.events
        report["result"] = ctl.last_result
        report["pasted_text"] = box.text()
        report["tray"] = ctl.tray is not None
        report["window_visible_pages"] = list(ctl.window.pages)
        report["exit_code"] = code
        if args.out:
            Path(args.out).write_text(json.dumps(report, indent=1, default=str), encoding="utf-8")
        log.info("smoke finished: %s", code)
        qapp.exit(code)

    def step():
        ph = state["phase"]
        if time.time() - t_start > args.seconds:
            report["steps"].append(f"timeout in {ph}")
            finish(3)
            return
        if any(e.startswith("fatal") for e in ctl.events):
            finish(4)
            return
        if ph == "wait_ready" and "ready" in ctl.events:
            report["steps"].append("ready")
            report["ready_seconds"] = round(time.time() - t_start, 1)
            for page in ("history", "meetings", "dictionary", "settings", "credits", "home"):
                ctl.window.go(page)
                qapp.processEvents()
            report["steps"].append("pages ok")
            ctl.window.hide()
            box.show()
            box.raise_()
            box.activateWindow()
            try:
                win32.user32.SetForegroundWindow(int(box.winId()))
            except Exception:  # noqa: BLE001
                pass
            state.update(phase="focus", t=time.time())
        elif ph == "focus" and time.time() - state["t"] > 1.0:
            report["target_has_focus"] = box.hasFocus() or box.isActiveWindow()
            ctl._key_event("start")
            state.update(phase="recording", t=time.time())
        elif ph == "recording" and time.time() - state["t"] > 0.6:
            ctl._key_event("stop")
            state.update(phase="transcribing", t=time.time())
        elif ph == "transcribing" and ("pasted" in ctl.events or "paste:clipboard-only" in ctl.events
                                       or ctl.last_result.get("error") or "text" in ctl.last_result):
            state.update(phase="pasting", t=time.time())
        elif ph == "pasting" and time.time() - state["t"] > 2.0:
            text = ctl.last_result.get("text", "")
            report["steps"].append("transcribed")
            report["history_rows"] = ctl.history.count()
            ok = bool(text) and "hook" in ctl.events and report["history_rows"] >= 1
            finish(0 if ok else 5)
            return
        QTimer.singleShot(100, step)

    QTimer.singleShot(100, step)
    code = qapp.exec()
    try:
        if ctl.key:
            ctl.key.stop()
    except Exception:  # noqa: BLE001
        pass
    return code
