"""The main window's pages: Home, History, Meetings, Dictionary, Settings, Credits & licenses."""

from __future__ import annotations

import datetime as dt
import json
import os
from pathlib import Path

from PySide6.QtCore import QSize, Qt, QTimer, QUrl
from PySide6.QtGui import QDesktopServices, QGuiApplication
from PySide6.QtWidgets import (QButtonGroup, QCheckBox, QComboBox, QDialog, QFileDialog, QFormLayout, QFrame,
                               QGridLayout, QHBoxLayout, QInputDialog, QLabel, QLineEdit, QListWidget,
                               QListWidgetItem, QMessageBox, QPlainTextEdit, QProgressBar, QPushButton,
                               QRadioButton, QScrollArea, QSpinBox, QStackedWidget, QVBoxLayout, QWidget)

from .. import __version__, meetings as mt, packaged, textpipe, win32
from ..config import HOTKEYS, PASTE_METHODS, app_dir, resource_path
from .theme import APP_COLORS, POSTER, SPEAKER_COLORS, T
from .widgets import (Avatar, BarList, Card, Dot, Heatmap, LevelMeter, PosterTile, chip, dot_icon, fmt_int, hbox,
                      icon_button, label, section)


def scroll_page(inner: QWidget) -> QScrollArea:
    sa = QScrollArea()
    sa.setWidgetResizable(True)
    sa.setHorizontalScrollBarPolicy(Qt.ScrollBarPolicy.ScrollBarAlwaysOff)
    sa.setFrameShape(QScrollArea.Shape.NoFrame)
    sa.setWidget(inner)
    return sa


def clear_layout(lay):
    while lay.count():
        it = lay.takeAt(0)
        w = it.widget()
        if w is not None:
            w.hide()
            w.setParent(None)
            w.deleteLater()
        elif it.layout() is not None:
            clear_layout(it.layout())


def ago(ts: float) -> str:
    d = dt.datetime.fromtimestamp(ts)
    now = dt.datetime.now()
    if d.date() == now.date():
        return d.strftime("%H:%M")
    if d.date() == (now - dt.timedelta(days=1)).date():
        return "Yesterday " + d.strftime("%H:%M")
    return d.strftime("%d %b %H:%M")


class Page(QWidget):
    title = ""

    def __init__(self, app):
        super().__init__()
        self.app = app
        self.setObjectName("Page")

    def refresh(self):
        pass

    def search(self, text: str):
        pass


# ---------------------------------------------------------------------------------------------
# Home
# ---------------------------------------------------------------------------------------------


class HomePage(Page):
    title = "Home"

    def __init__(self, app):
        super().__init__(app)
        inner = QWidget()
        inner.setObjectName("Page")
        v = QVBoxLayout(inner)
        v.setContentsMargins(28, 24, 28, 28)
        v.setSpacing(18)
        self.hint = label("", "Secondary", wrap=True)
        v.addWidget(self.hint)
        tiles = QHBoxLayout()
        tiles.setSpacing(14)
        self.t_week = PosterTile(POSTER["indigo"], "Words this week", "0")
        self.t_streak = PosterTile(POSTER["coral"], "Day streak", "0")
        self.t_wpm = PosterTile(POSTER["green"], "Words per minute", "0")
        for t in (self.t_week, self.t_streak, self.t_wpm):
            tiles.addWidget(t)
        v.addLayout(tiles)
        self.heat_card = Card("Last 26 weeks")
        self.heat = Heatmap()
        self.heat_card.add(self.heat)
        v.addWidget(self.heat_card)
        row = QHBoxLayout()
        row.setSpacing(14)
        self.where = Card("Where you talk")
        self.where_bars = BarList()
        self.where.add(self.where_bars)
        self.where.lay.addStretch(1)
        self.latest = Card("Latest")
        self.latest_box = QVBoxLayout()
        self.latest_box.setSpacing(10)
        self.latest.add(self.latest_box)
        self.latest.lay.addStretch(1)
        row.addWidget(self.where, 1)
        row.addWidget(self.latest, 1)
        v.addLayout(row)
        v.addStretch(1)
        lay = QVBoxLayout(self)
        lay.setContentsMargins(0, 0, 0, 0)
        lay.addWidget(scroll_page(inner))

    def refresh(self):
        st = self.app.history.stats()
        key = self.app.settings.hotkey
        if st["count"] == 0:
            self.hint.setText(f"Click into any text box, hold {key}, speak, and let go. Your words appear where "
                              "your cursor is. Everything runs on this PC.")
            self.hint.show()
        else:
            self.hint.hide()
        days = "MTWTFSS"
        self.t_week.set(fmt_int(st["words_this_week"]), "Mon to Sun", "bars", st["week_days"])
        self.t_streak.set(str(st["streak"]), "day in a row" if st["streak"] == 1 else "days in a row", "dots",
                          [1 if w else 0 for _d, w in st["last7"]])
        wpm = st["wpm"]
        self.t_wpm.set(fmt_int(wpm), f"about {st['x_typing']:.1f}x typing" if wpm else "last 30 days", "ring",
                       [min(1.0, wpm / 200.0)])
        self.heat.set(st["heatmap"], st["heat_start"])
        apps = st["apps"][:6]
        self.where_bars.set([(a, w, f"{fmt_int(w)} words") for a, w in apps])
        if not apps:
            self.where_bars.set([])
        clear_layout(self.latest_box)
        rows = self.app.history.recent(5)
        if not rows:
            self.latest_box.addWidget(label("Your dictations show up here.", "Secondary"))
        for d in rows:
            box = QVBoxLayout()
            box.setSpacing(2)
            box.addWidget(label(f"{ago(d.ts)} · {d.app or 'Other'}", "Meta"))
            box.addWidget(label(d.text or f"({d.words} words, text not kept)", "Reading", wrap=True))
            self.latest_box.addLayout(box)
        _ = days


# ---------------------------------------------------------------------------------------------
# History
# ---------------------------------------------------------------------------------------------


class HistoryPage(Page):
    title = "History"

    def __init__(self, app):
        super().__init__(app)
        self.filter_app = None
        self.query = ""
        inner = QWidget()
        inner.setObjectName("Page")
        v = QVBoxLayout(inner)
        v.setContentsMargins(28, 24, 28, 28)
        v.setSpacing(16)
        tiles = QHBoxLayout()
        tiles.setSpacing(14)
        self.t_today = PosterTile(POSTER["indigo"], "Today", "0", "words dictated", height=150)
        self.t_speed = PosterTile(POSTER["coral"], "Average speed", "0", "words per minute", height=150)
        self.t_app = PosterTile(POSTER["black"], "Top app", "-", "", height=150)
        for t in (self.t_today, self.t_speed, self.t_app):
            tiles.addWidget(t)
        v.addLayout(tiles)
        self.chips = QHBoxLayout()
        self.chips.setSpacing(6)
        v.addLayout(self.chips)
        self.list_box = QVBoxLayout()
        self.list_box.setSpacing(0)
        v.addLayout(self.list_box)
        v.addStretch(1)
        lay = QVBoxLayout(self)
        lay.setContentsMargins(0, 0, 0, 0)
        lay.addWidget(scroll_page(inner))

    def search(self, text):
        self.query = text
        self.refresh()

    def refresh(self):
        st = self.app.history.stats()
        self.t_today.set(fmt_int(st["today_words"]), "words dictated", "bars", st["week_days"])
        self.t_speed.set(fmt_int(st["wpm"]), f"words per minute · about {st['x_typing']:.0f}x typing" if st["wpm"] else
                         "words per minute", "ring", [min(1.0, st["wpm"] / 200.0)])
        top = st["apps"][0][0] if st["apps"] else "-"
        total = sum(w for _a, w in st["apps"]) or 1
        share = round(100 * st["apps"][0][1] / total) if st["apps"] else 0
        if st["apps"]:
            self.t_app.set(f"{share}%", f"of your words go to {top}", "dots",
                           [1 if i < round(share / 100 * 7) else 0 for i in range(7)])
        else:
            self.t_app.set("-", "no dictations yet")
        clear_layout(self.chips)
        group = QButtonGroup(self)
        group.setExclusive(True)
        colors = {a: APP_COLORS[i] for i, (a, _w) in enumerate(st["apps"][:6]) if a != "Other"}
        for i, name in enumerate([None] + [a for a, _w in st["apps"][:8]]):
            b = QPushButton(name or "All")
            b.setObjectName("ChipButton")
            if name:
                b.setIcon(dot_icon(colors.get(name, "#9A9AA3")))
                b.setIconSize(QSize(8, 8))
            b.setCheckable(True)
            b.setChecked(name == self.filter_app)
            b.clicked.connect(lambda _c=False, n=name: self._set_filter(n))
            group.addButton(b)
            self.chips.addWidget(b)
        self.chips.addStretch(1)
        clear_layout(self.list_box)
        rows = self.app.history.recent(120, self.filter_app, self.query or None)
        if not rows:
            self.list_box.addWidget(label("  No dictations yet." if not self.query else "  Nothing matches.", "Secondary"))
        for d in rows:
            self.list_box.addWidget(self._row(d, colors.get(d.app or "Other", "#9A9AA3")))

    def _set_filter(self, name):
        self.filter_app = name
        self.refresh()

    def _row(self, d, color):
        # Poster A history row: time | app | text | words, hairline under each row
        w = QFrame()
        w.setObjectName("Row")
        h = QHBoxLayout(w)
        h.setContentsMargins(0, 12, 0, 12)
        h.setSpacing(14)
        t = label(ago(d.ts), "Meta")
        t.setFixedWidth(118)
        h.addWidget(t, 0, Qt.AlignmentFlag.AlignTop)
        appw = QWidget()
        appw.setLayout(hbox(Dot(color), label(d.app or "Other", "Secondary"), "stretch", spacing=7))
        appw.setFixedWidth(130)
        h.addWidget(appw, 0, Qt.AlignmentFlag.AlignTop)
        txt = label(d.text or f"({d.words} words; text not kept)", "Reading", wrap=True, selectable=True)
        h.addWidget(txt, 1)
        h.addWidget(label(f"{d.words} words", "Meta"), 0, Qt.AlignmentFlag.AlignTop)
        tools = hbox(icon_button("copy", "Copy", lambda: QGuiApplication.clipboard().setText(d.text), 14),
                     icon_button("edit", "Edit", lambda: self._edit(d), 14),
                     icon_button("trash", "Delete", lambda: self._delete(d), 14), spacing=0)
        tw = QWidget()
        tw.setLayout(tools)
        h.addWidget(tw, 0, Qt.AlignmentFlag.AlignTop)
        return w

    def _edit(self, d):
        text, ok = QInputDialog.getMultiLineText(self, "Edit dictation", "Text", d.text)
        if ok:
            self.app.history.update_text(d.id, text)
            self.app.learn_from_edit(d.text, text)
            self.refresh()

    def _delete(self, d):
        self.app.history.delete(d.id)
        self.refresh()


# ---------------------------------------------------------------------------------------------
# Meetings
# ---------------------------------------------------------------------------------------------


class MeetingsPage(Page):
    title = "Meetings"

    def __init__(self, app):
        super().__init__(app)
        self.current_id = None
        self.query = ""
        h = QHBoxLayout(self)
        h.setContentsMargins(0, 0, 0, 0)
        h.setSpacing(0)
        side = QWidget()
        side.setObjectName("SideList")
        side.setFixedWidth(264)
        sv = QVBoxLayout(side)
        sv.setContentsMargins(12, 14, 12, 12)
        sv.setSpacing(8)
        b = QPushButton("Import audio file…")
        b.clicked.connect(self._import)
        sv.addWidget(b)
        self.list = QListWidget()
        self.list.setWordWrap(True)
        self.list.setTextElideMode(Qt.TextElideMode.ElideRight)
        self.list.setHorizontalScrollBarPolicy(Qt.ScrollBarPolicy.ScrollBarAlwaysOff)
        self.list.itemSelectionChanged.connect(self._picked)
        sv.addWidget(self.list, 1)
        h.addWidget(side)
        self.detail_inner = QWidget()
        self.detail_inner.setObjectName("Page")
        self.dv = QVBoxLayout(self.detail_inner)
        self.dv.setContentsMargins(28, 22, 28, 28)
        self.dv.setSpacing(14)
        h.addWidget(scroll_page(self.detail_inner), 1)
        self._live_timer = QTimer(self)
        self._live_timer.timeout.connect(self._live_tick)

    def search(self, text):
        self.query = text
        self.refresh()

    def refresh(self):
        self.list.blockSignals(True)
        self.list.clear()
        if self.query:
            items = [(m, hits) for m, hits in self.app.meetings.search(self.query)]
        else:
            items = [(m, None) for m in self.app.meetings.all()]
        week_start = dt.date.today() - dt.timedelta(days=dt.date.today().weekday())
        last_head = None
        for m, hits in items:
            head = "This week" if dt.date.fromtimestamp(m.created) >= week_start else "Earlier"
            if self.query:
                head = "Search results"
            if head != last_head:
                hi = QListWidgetItem(head)
                hi.setFlags(Qt.ItemFlag.NoItemFlags)
                f = hi.font()
                f.setBold(True)
                f.setPixelSize(12)
                hi.setFont(f)
                self.list.addItem(hi)
                last_head = head
            sub = f"{dt.datetime.fromtimestamp(m.created).strftime('%a %d %b, %H:%M')} · {mt.fmt_time(m.duration)}"
            if hits:
                sub += f" · {len(hits)} match{'es' if len(hits) != 1 else ''}"
            it = QListWidgetItem(f"{m.title}\n{sub}")
            it.setData(Qt.ItemDataRole.UserRole, m.id)
            self.list.addItem(it)
            if m.id == self.current_id:
                it.setSelected(True)
        self.list.blockSignals(False)
        self.show_detail()

    def _picked(self):
        its = self.list.selectedItems()
        if its and its[0].data(Qt.ItemDataRole.UserRole):
            self.current_id = its[0].data(Qt.ItemDataRole.UserRole)
            self.show_detail()

    def _import(self):
        path, _ = QFileDialog.getOpenFileName(self, "Import a recording", str(Path.home()), "WAV audio (*.wav)")
        if path:
            self.app.import_meeting(path)

    # ---- detail ----------------------------------------------------------------------------

    def show_detail(self):
        clear_layout(self.dv)
        state = self.app.meeting_state
        if state in ("recording", "processing"):
            self._show_live(state)
            return
        self._live_timer.stop()
        m = self.app.meetings.load(self.current_id) if self.current_id else None
        if m is None:
            ms = self.app.meetings.all()
            m = ms[0] if ms else None
            self.current_id = m.id if m else None
        if m is None:
            self.dv.addWidget(label("Meetings", "PageTitle"))
            self.dv.addWidget(label("Press Record to capture a meeting: your microphone plus what this PC plays "
                                    "(a video call, for example). Scribe writes the transcript, labels who spoke, "
                                    "and picks out action items and decisions. Everything stays on this PC.",
                                    "Secondary", wrap=True))
            self.dv.addStretch(1)
            return
        self._render(m)

    def _show_live(self, state):
        if state == "recording" and not self.app.settings.consent_hidden:
            self.dv.addWidget(self._consent_card())
        self.dv.addWidget(label("Recording" if state == "recording" else "Writing your notes", "PageTitle"))
        self.live_label = label("", "Secondary")
        self.dv.addWidget(self.live_label)
        if state == "recording":
            self.meter = LevelMeter()
            self.dv.addWidget(self.meter)
            from ..power import LID_NOTE

            self.silence = label("Scribe hasn't heard anything from the microphone for a while. " + LID_NOTE,
                                 "Secondary", wrap=True)
            self.silence_card = Card(None, padding=14)
            self.silence_card.setObjectName("Notice")
            self.silence_card.add(self.silence)
            self.silence_card.hide()
            self._quiet_since = None
            self.dv.addWidget(self.silence_card)
            stop = QPushButton("Stop recording")
            stop.setObjectName("Primary")
            stop.clicked.connect(self.app.stop_meeting)
            self.dv.addLayout(hbox(stop, "stretch"))
        else:
            self.bar = QProgressBar()
            self.bar.setRange(0, 1000)
            self.dv.addWidget(self.bar)
        self.dv.addStretch(1)
        self._live_timer.start(200)
        self._live_tick()

    def _consent_card(self):
        c = Card(None, padding=14)
        c.setObjectName("Notice")
        row = QHBoxLayout()
        row.setSpacing(12)
        tile = Avatar("", 0, 32)
        tile.text = ""
        row.addWidget(tile)
        row.addWidget(label("Let everyone know you're recording. Some places require everyone's OK.", "Reading", wrap=True), 1)
        dont = QPushButton("Don't show again")
        dont.setObjectName("Link")
        dont.clicked.connect(lambda: (setattr(self.app.settings, "consent_hidden", True), self.app.save_settings(), c.hide()))
        row.addWidget(dont)
        row.addWidget(icon_button("close", "Close", c.hide))
        c.add(row)
        return c

    def _live_tick(self):
        st = self.app.meeting_state
        if st == "recording" and self.app.capture is not None:
            s = int(self.app.capture.seconds)
            self.live_label.setText(f"{s // 60}:{s % 60:02d} · {self.app.capture.sources()}")
            self.meter.set(self.app.capture.level)
            mic = self.app.capture.mic
            if hasattr(self, "silence_card") and mic is not None:
                import time as _t

                quiet = mic.level < 0.002 or _t.monotonic() - mic.last > 3
                if not quiet:
                    self._quiet_since = None
                elif self._quiet_since is None:
                    self._quiet_since = _t.monotonic()
                self.silence_card.setVisible(bool(self._quiet_since and _t.monotonic() - self._quiet_since > 12))
        elif st == "processing":
            stage, frac = self.app.meeting_progress
            self.live_label.setText(stage)
            if frac is not None and hasattr(self, "bar"):
                self.bar.setValue(int(frac * 1000))
        else:
            self._live_timer.stop()

    def _render(self, m):
        n = mt.Notes(**m.notes) if m.notes else mt.Notes()
        lines = m.line_objs()
        labels = sorted({l.speaker for l in lines}, key=lambda x: int(x[1:]) if x[1:].isdigit() else 99)
        tl = label(m.title, "PageTitle", wrap=True)
        tl.setMinimumWidth(120)
        title_row = hbox(tl,
                         icon_button("edit", "Rename meeting", lambda: self._rename(m)),
                         icon_button("people", "Name speakers", lambda: self._name_speakers(m, labels)),
                         icon_button("export", "Export", lambda: self._export_menu(m)),
                         icon_button("trash", "Delete meeting", lambda: self._delete(m)))
        title_row.setStretchFactor(tl, 1)  # the title takes the free width; icons stay right
        self.dv.addLayout(title_row)
        when = dt.datetime.fromtimestamp(m.created).strftime("%A %d %B %Y, %H:%M")
        self.dv.addWidget(label(f"{when} · {m.sources or 'recording'}", "Meta"))
        tiles = QHBoxLayout()
        tiles.setSpacing(14)
        tiles.addWidget(PosterTile(POSTER["indigo"], "Duration", mt.fmt_time(m.duration), "", height=120))
        tiles.addWidget(PosterTile(POSTER["coral"], "Speakers", str(len(labels)),
                                   "labeled by voice" if m.diarized else "one track", height=120))
        tiles.addWidget(PosterTile(POSTER["green"], "Action items", str(len(n.actions)),
                                   f"{len(n.decisions)} decision" + ("" if len(n.decisions) == 1 else "s"), height=120))
        self.dv.addLayout(tiles)
        unnamed = [l for l in labels if l not in m.speakers]
        if m.diarized and unnamed:
            c = Card(None, padding=12)
            c.setObjectName("Notice")
            b = QPushButton("Name speakers")
            b.clicked.connect(lambda: self._name_speakers(m, labels))
            c.add(hbox(label(f"{len(unnamed)} speaker{'s' if len(unnamed) != 1 else ''} need{'s' if len(unnamed) == 1 else ''} a name.", "Reading"), "stretch", b))
            self.dv.addWidget(c)
        sc = Card("Summary")
        sc.add(label(n.summary or "No notes yet.", "Reading", wrap=True))
        self.dv.addWidget(sc)
        if n.outline:
            oc = Card("Outline")
            for sec in n.outline:
                oc.add(label(sec["title"], "Headline"))
                for ptxt in sec["points"]:
                    oc.add(label("•  " + ptxt, "Reading", wrap=True))
            self.dv.addWidget(oc)
        ac = Card("Action items")
        if not n.actions:
            ac.add(label("None found.", "Secondary"))
        for a in n.actions:
            row = hbox(label(a["task"], "Reading", wrap=True), chip(a["owner"]), spacing=10)
            row.setStretch(0, 1)
            ac.add(row)
        self.dv.addWidget(ac)
        dc = Card("Decisions")
        if not n.decisions:
            dc.add(label("None found.", "Secondary"))
        for d in n.decisions:
            dc.add(label("•  " + d, "Reading", wrap=True))
        self.dv.addWidget(dc)
        talk = {}
        for l in lines:
            talk[l.speaker] = talk.get(l.speaker, 0) + len(textpipe.words(l.text))
        if talk:
            wc = Card("Who talked")
            bars = BarList(SPEAKER_COLORS)
            total = max(sum(talk.values()), 1)
            bars.set([(m.name(k), v, f"{round(v / total * 100)}%") for k, v in sorted(talk.items(), key=lambda kv: labels.index(kv[0]))])
            wc.add(bars)
            self.dv.addWidget(wc)
        tc = Card("Transcript")
        for l in lines:
            idx = labels.index(l.speaker) if l.speaker in labels else 0
            row = QHBoxLayout()
            row.setSpacing(10)
            row.addWidget(Avatar(m.name(l.speaker), idx, 26, named=l.speaker in m.speakers or True), 0, Qt.AlignmentFlag.AlignTop)
            col = QVBoxLayout()
            col.setSpacing(2)
            col.addLayout(hbox(label(m.name(l.speaker), "Headline"), label(mt.fmt_time(l.start), "Meta"), "stretch"))
            col.addWidget(label(l.text, "Reading", wrap=True, selectable=True))
            row.addLayout(col, 1)
            tc.add(row)
        if not lines:
            tc.add(label("No speech was found in this recording.", "Secondary"))
        self.dv.addWidget(tc)
        rer = QPushButton("Re-run speaker labels…")
        rer.clicked.connect(lambda: self._rerun(m))
        md = QPushButton("Export Markdown")
        md.clicked.connect(lambda: self._export(m, "md"))
        pdf = QPushButton("Export PDF")
        pdf.clicked.connect(lambda: self._export(m, "pdf"))
        self.dv.addLayout(hbox(md, pdf, rer, "stretch"))
        self.dv.addWidget(label(f"Processed on this PC in {m.process_seconds:.1f} s. Notes are picked from the "
                                "transcript by rules (no AI, no cloud).", "Meta", wrap=True))
        self.dv.addStretch(1)

    def _rename(self, m):
        t, ok = QInputDialog.getText(self, "Rename meeting", "Title", text=m.title)
        if ok and t.strip():
            m.title = t.strip()
            self.app.meetings.save(m)
            self.refresh()

    def _name_speakers(self, m, labels):
        dlg = QDialog(self)
        dlg.setWindowTitle("Name speakers")
        form = QFormLayout(dlg)
        edits = {}
        for lab in labels:
            e = QLineEdit(m.speakers.get(lab, ""))
            e.setPlaceholderText(lab.replace("S", "Speaker ", 1))
            sample = next((l.text for l in m.line_objs() if l.speaker == lab), "")
            e.setToolTip(sample[:200])
            form.addRow(lab.replace("S", "Speaker ", 1), e)
            edits[lab] = e
        ok = QPushButton("Save")
        ok.setObjectName("Primary")
        ok.clicked.connect(dlg.accept)
        form.addRow(ok)
        if dlg.exec():
            m.speakers = {k: e.text().strip() for k, e in edits.items() if e.text().strip()}
            mt.refresh_notes(m)
            self.app.meetings.save(m)
            self.refresh()

    def _rerun(self, m):
        n, ok = QInputDialog.getInt(self, "Re-run speaker labels", "How many people spoke? (0 = let Scribe decide)",
                                    0, 0, 12)
        if ok:
            self.app.rerun_meeting(m.id, n)

    def _export_menu(self, m):
        self._export(m, "md")

    def _export(self, m, kind):
        safe = "".join(c for c in m.title if c.isalnum() or c in " -_").strip() or "meeting"
        if kind == "md":
            path, _ = QFileDialog.getSaveFileName(self, "Export Markdown", str(Path.home() / f"{safe}.md"), "Markdown (*.md)")
            if path:
                Path(path).write_text(mt.to_markdown(m), encoding="utf-8")
        else:
            path, _ = QFileDialog.getSaveFileName(self, "Export PDF", str(Path.home() / f"{safe}.pdf"), "PDF (*.pdf)")
            if path:
                mt.export_pdf(m, Path(path))

    def _delete(self, m):
        if QMessageBox.question(self, "Delete meeting", f"Delete “{m.title}” and its audio?") == QMessageBox.StandardButton.Yes:
            self.app.meetings.delete(m.id)
            self.current_id = None
            self.refresh()


# ---------------------------------------------------------------------------------------------
# Dictionary (Boost my words + fix-ups)
# ---------------------------------------------------------------------------------------------


class DictionaryPage(Page):
    title = "Dictionary"

    def __init__(self, app):
        super().__init__(app)
        inner = QWidget()
        inner.setObjectName("Page")
        v = QVBoxLayout(inner)
        v.setContentsMargins(28, 24, 28, 28)
        v.setSpacing(16)
        self.boost = Card("Boost my words")
        self.boost.add(label("Names and terms the speech model doesn't spell your way. Scribe respells what it hears "
                             "(\"git hub\" becomes \"GitHub\"). It never changes an everyday English word, and a term "
                             "that is also an everyday word only changes after words like \"in\", \"open\" or \"use\".",
                             "Secondary", wrap=True))
        self.term_grid = QGridLayout()
        self.term_grid.setHorizontalSpacing(6)
        self.term_grid.setVerticalSpacing(6)
        self.term_grid.setColumnStretch(6, 1)
        self.boost.add(self.term_grid)
        self.term_edit = QLineEdit()
        self.term_edit.setPlaceholderText("Add a word or name")
        self.term_edit.returnPressed.connect(self._add_term)
        add = QPushButton("Add")
        add.clicked.connect(self._add_term)
        self.boost.add(hbox(self.term_edit, add))
        v.addWidget(self.boost)
        self.fix = Card("Fix-ups")
        self.fix.add(label("When Scribe hears the words on the left, it types the words on the right. Whole words, any "
                           "case, after everything else.", "Secondary", wrap=True))
        self.fix_box = QVBoxLayout()
        self.fix_box.setSpacing(4)
        self.fix.add(self.fix_box)
        self.f_from = QLineEdit()
        self.f_from.setPlaceholderText("When I say")
        self.f_to = QLineEdit()
        self.f_to.setPlaceholderText("Type this")
        self.f_to.returnPressed.connect(self._add_fix)
        addf = QPushButton("Add")
        addf.clicked.connect(self._add_fix)
        self.fix.add(hbox(self.f_from, label("→"), self.f_to, addf))
        v.addWidget(self.fix)
        tryc = Card("Try it")
        self.try_in = QLineEdit()
        self.try_in.setPlaceholderText("Type a sentence as the speech model might hear it")
        self.try_in.textChanged.connect(self._try)
        self.try_out = label("", "Reading", wrap=True, selectable=True)
        tryc.add(self.try_in)
        tryc.add(self.try_out)
        v.addWidget(tryc)
        v.addStretch(1)
        lay = QVBoxLayout(self)
        lay.setContentsMargins(0, 0, 0, 0)
        lay.addWidget(scroll_page(inner))

    def refresh(self):
        clear_layout(self.term_grid)
        for i, t in enumerate(self.app.settings.vocabulary):
            w = QWidget()
            hl = QHBoxLayout(w)
            hl.setContentsMargins(0, 0, 0, 0)
            hl.setSpacing(0)
            hl.addWidget(chip(t))
            hl.addWidget(icon_button("close", f"Remove {t}", lambda _c=False, x=t: self._remove_term(x), size=12))
            self.term_grid.addWidget(w, i // 6, i % 6)
        clear_layout(self.fix_box)
        if not self.app.settings.dictionary:
            self.fix_box.addWidget(label("No fix-ups yet. Example: “sweet you eye” → “SwiftUI”.", "Meta"))
        learned = [list(p) for p in self.app.settings.extra.get("fix_learned", [])]
        for pair in self.app.settings.dictionary:
            tag = label("Learned from your fixes", "Meta") if list(pair) in learned else label("", "Meta")
            self.fix_box.addLayout(hbox(label(pair[0], "Reading"), label("→", "Secondary"), label(pair[1], "Headline"),
                                        tag, "stretch",
                                        icon_button("trash", "Remove", lambda _c=False, p=pair: self._remove_fix(p))))
        self._try()

    def _add_term(self):
        t = self.term_edit.text().strip()
        if t and t.lower() not in [x.lower() for x in self.app.settings.vocabulary]:
            self.app.settings.vocabulary.append(t)
            self.app.save_settings()
        self.term_edit.clear()
        self.refresh()

    def _remove_term(self, t):
        self.app.settings.vocabulary = [x for x in self.app.settings.vocabulary if x != t]
        self.app.save_settings()
        self.refresh()

    def _add_fix(self):
        a, b = self.f_from.text().strip(), self.f_to.text().strip()
        if a:
            self.app.settings.dictionary = [p for p in self.app.settings.dictionary if p[0].lower() != a.lower()] + [[a, b]]
            self.app.save_settings()
        self.f_from.clear()
        self.f_to.clear()
        self.refresh()

    def _remove_fix(self, pair):
        from ..learning import FixLearner

        if list(pair) in [list(p) for p in self.app.settings.extra.get("fix_learned", [])]:
            FixLearner(self.app.settings).forget(pair[0], pair[1])  # and don't learn it again
        self.app.settings.dictionary = [p for p in self.app.settings.dictionary if p != pair]
        self.app.save_settings()
        self.refresh()

    def _try(self):
        t = self.try_in.text()
        if not t:
            self.try_out.setText("")
            return
        style = textpipe.STYLES[self.app.settings.style][0]
        self.try_out.setText(f"{style}: {textpipe.finish(t, self.app.settings.text_settings())}")


# ---------------------------------------------------------------------------------------------
# Profile (Mac 0.8.7 ProfileView, without accounts/sync: nothing here leaves this PC)
# ---------------------------------------------------------------------------------------------


class ProfilePage(Page):
    title = "Profile"

    def __init__(self, app):
        super().__init__(app)
        inner = QWidget()
        inner.setObjectName("Page")
        self.v = QVBoxLayout(inner)
        self.v.setContentsMargins(28, 26, 28, 28)
        self.v.setSpacing(18)
        lay = QVBoxLayout(self)
        lay.setContentsMargins(0, 0, 0, 0)
        lay.addWidget(scroll_page(inner))

    def _member_since(self) -> float:
        s = self.app.settings
        if not s.member_since:
            first = [d.ts for d in self.app.history.recent(100000)][-1:] if self.app.history.count() else []
            ms = [m.created for m in self.app.meetings.all()]
            s.member_since = min(first + ms) if (first or ms) else dt.datetime.now().timestamp()
            self.app.save_settings()
        return s.member_since

    def refresh(self):
        v = self.v
        clear_layout(v)
        s = self.app.settings
        name = s.profile_name.strip() or "You"
        head = QHBoxLayout()
        head.setSpacing(16)
        head.addWidget(Avatar(name[0].upper() if s.profile_name.strip() else "Y", 0, size=64))
        col = QVBoxLayout()
        col.setSpacing(2)
        col.addWidget(label(name, "PageTitle"))
        since = dt.datetime.fromtimestamp(self._member_since())
        col.addWidget(label(f"Using Scribe since {since.strftime('%B %Y')}", "Secondary"))
        head.addLayout(col)
        head.addStretch(1)
        edit = QPushButton("Edit name")
        edit.clicked.connect(self._rename)
        head.addWidget(edit, 0, Qt.AlignmentFlag.AlignVCenter)
        v.addLayout(head)
        st = self.app.history.stats()
        tiles = QHBoxLayout()
        tiles.setSpacing(14)
        total = st["total_words"]
        short = f"{total / 1000:.1f}k" if total >= 10000 else fmt_int(total)
        for color, cap, num, det in (
                (POSTER["indigo"], "Words dictated", short, "all time"),
                (POSTER["coral"], "Streak", str(st["streak"]), "day in a row" if st["streak"] == 1 else "days in a row"),
                (POSTER["green"], "Speed", fmt_int(st["wpm"]) if st["wpm"] else "-", "words per minute"),
                (POSTER["black"], "Meetings", str(len(self.app.meetings.all())), "recorded on this PC")):
            t = PosterTile(color, cap, num, det, height=150)
            t.set(num, det)
            tiles.addWidget(t)
        v.addLayout(tiles)
        v.addWidget(section("Settings"))
        theme = {"system": "Follows Windows", "light": "Light", "dark": "Dark"}[s.theme]
        rows = [("Shortcut & style", f"{s.hotkey} · {textpipe.STYLES[s.style][0]}", "Dictation"),
                ("Appearance", theme, "General"),
                ("Updates", "Installs updates by itself" if s.extra.get("auto_install_updates", True) else
                 "Asks before installing", "Updates"),
                ("Your data", "History, meetings and voices stay on this PC", "General")]
        for title, detail, target in rows:
            b = QPushButton()
            b.setObjectName("LinkRow")
            b.setCursor(Qt.CursorShape.PointingHandCursor)
            bl = QHBoxLayout(b)
            bl.setContentsMargins(14, 10, 14, 10)
            bl.addWidget(label(title, "Headline"))
            bl.addStretch(1)
            bl.addWidget(label(detail, "Meta"))
            b.setMinimumHeight(48)
            b.clicked.connect(lambda _c=False, t=target: (self.app.window.go("settings"),
                                                          self.app.window.pages["settings"].open(t)))
            v.addWidget(b)
        v.addWidget(label("Your name is stored only on this PC. Scribe has no account and sends nothing anywhere.",
                          "Meta", wrap=True))
        v.addStretch(1)

    def _rename(self):
        text, ok = QInputDialog.getText(self, "Your name", "What should Scribe call you?",
                                        text=self.app.settings.profile_name)
        if ok:
            self.app.settings.profile_name = text.strip()[:60]
            self.app.save_settings()
            self.refresh()


# ---------------------------------------------------------------------------------------------
# Settings
# ---------------------------------------------------------------------------------------------


class SettingsPage(Page):
    title = "Settings"
    SECTIONS = ["General", "Dictation", "Meetings", "Updates", "About"]

    def __init__(self, app):
        super().__init__(app)
        h = QHBoxLayout(self)
        h.setContentsMargins(0, 0, 0, 0)
        h.setSpacing(0)
        side = QWidget()
        side.setObjectName("SideList")
        side.setFixedWidth(196)
        sv = QVBoxLayout(side)
        sv.setContentsMargins(10, 14, 10, 10)
        self.nav = QListWidget()
        for s in self.SECTIONS:
            self.nav.addItem(s)
        self.nav.currentRowChanged.connect(self._go)
        sv.addWidget(self.nav)
        h.addWidget(side)
        self.stack = QStackedWidget()
        h.addWidget(self.stack, 1)
        self._mic_timer = QTimer(self)
        self._mic_timer.timeout.connect(self._mic_tick)
        self.panes = {}
        for s in self.SECTIONS:
            inner = QWidget()
            inner.setObjectName("Page")
            v = QVBoxLayout(inner)
            v.setContentsMargins(28, 22, 28, 28)
            v.setSpacing(14)
            self.panes[s] = v
            self.stack.addWidget(scroll_page(inner))
        self.nav.setCurrentRow(0)

    def open(self, name: str):
        if name in self.SECTIONS:
            self.nav.setCurrentRow(self.SECTIONS.index(name))

    def _go(self, i):
        self.stack.setCurrentIndex(i)
        self.refresh()

    def refresh(self):
        name = self.SECTIONS[max(0, self.nav.currentRow())]
        v = self.panes[name]
        clear_layout(v)
        if name != "Dictation":
            self._stop_mic_test()
        getattr(self, "_" + name.lower())(v)
        v.addStretch(1)

    def _check(self, text, attr, after=None, detail=None):
        cb = QCheckBox(text)
        cb.setChecked(bool(getattr(self.app.settings, attr)))

        def changed(on):
            setattr(self.app.settings, attr, bool(on))
            self.app.save_settings()
            if after:
                after(bool(on))

        cb.toggled.connect(changed)
        if detail:
            w = QWidget()
            l = QVBoxLayout(w)
            l.setContentsMargins(0, 0, 0, 0)
            l.setSpacing(2)
            l.addWidget(cb)
            d = label(detail, "Meta", wrap=True)
            d.setContentsMargins(24, 0, 0, 0)
            l.addWidget(d)
            return w
        return cb

    # ---- panes -----------------------------------------------------------------------------

    def _general(self, v):
        v.addWidget(label("General", "PageTitle"))
        c = Card("Appearance")
        row = QHBoxLayout()
        g = QButtonGroup(c)
        for key, txt in (("system", "Match Windows"), ("light", "Light"), ("dark", "Dark")):
            b = QPushButton(txt)
            b.setObjectName("ChipButton")
            b.setCheckable(True)
            b.setChecked(self.app.settings.theme == key)
            b.clicked.connect(lambda _c=False, k=key: self.app.set_theme(k))
            g.addButton(b)
            row.addWidget(b)
        row.addStretch(1)
        c.add(row)
        v.addWidget(c)
        c2 = Card("Startup")
        if packaged.is_packaged():
            st = packaged.startup_cached_state()
            pending = self.app.startup_pending or st is None
            if st is None:
                self.app.request_packaged_startup()
            if st != "unavailable:timeout":
                cb = QCheckBox("Start Scribe when I sign in to Windows")
                cb.setChecked(st in ("enabled", "enabled_by_policy"))
                cb.setEnabled(not pending and st in ("enabled", "disabled"))

                def changed(on):
                    cb.setEnabled(False)
                    self.app.apply_start_at_login(on)

                cb.toggled.connect(changed)
                c2.add(cb)
            if pending:
                c2.add(label("Checking the Windows startup setting…", "Meta", wrap=True))
            elif st not in ("enabled", "disabled"):
                detail = ("Windows did not answer in time. Manage this setting in Windows."
                          if st == "unavailable:timeout" else
                          "Scribe can’t change this setting here. Manage it in Windows.")
                c2.add(label(detail, "Meta", wrap=True))
            op = QPushButton("Open Startup apps")
            op.clicked.connect(lambda: QDesktopServices.openUrl(QUrl(packaged.STARTUP_SETTINGS_URL)))
            c2.add(hbox(op, "stretch"))
        else:
            c2.add(self._check("Start Scribe when I sign in to Windows", "start_at_login", self.app.apply_start_at_login,
                               "Adds Scribe to your own startup list (HKEY_CURRENT_USER\\…\\Run). No admin rights needed; "
                               "you can also turn it off in Task Manager › Startup apps."))
        v.addWidget(c2)
        c3 = Card("Your data")
        where = packaged.visible_dir(app_dir())
        extra = (" (Windows keeps this app's copy of %LOCALAPPDATA%\\Scribe there; it is removed when you "
                 "uninstall Scribe)") if packaged.is_packaged() else ""
        c3.add(label(f"Everything Scribe keeps is in {where}{extra}: settings, history, meetings, the speech model and "
                     "the log. Nothing is sent anywhere.", "Secondary", wrap=True))
        c3.add(self._check("Keep the text of my dictations in History", "keep_history", None,
                           "When off, History keeps only word counts for your stats."))
        op = QPushButton("Open the folder")
        op.clicked.connect(lambda: os.startfile(str(packaged.visible_dir(app_dir()))) if hasattr(os, "startfile") else None)
        lg = QPushButton("Open the log")
        lg.clicked.connect(lambda: os.startfile(str(packaged.visible_dir(app_dir()) / "scribe.log"))
                           if hasattr(os, "startfile") else None)
        dl = QPushButton("Delete all dictation history")
        dl.clicked.connect(self._delete_history)
        c3.add(hbox(op, lg, dl, "stretch"))
        v.addWidget(c3)

    def _delete_history(self):
        if QMessageBox.question(self, "Delete history", "Delete every dictation and its stats?") == QMessageBox.StandardButton.Yes:
            self.app.history.delete_all()

    def _dictation(self, v):
        s = self.app.settings
        v.addWidget(label("Dictation", "PageTitle"))
        c = Card("Shortcut")
        key = QComboBox()
        key.addItems(list(HOTKEYS))
        key.setCurrentText(s.hotkey)
        mode = QComboBox()
        mode.addItem("Hold to talk (double-tap = hands-free)", "hold")
        mode.addItem("Press to start, press to stop", "toggle")
        mode.setCurrentIndex(0 if s.hotkey_mode == "hold" else 1)

        def changed():
            s.hotkey = key.currentText()
            s.hotkey_mode = mode.currentData()
            self.app.save_settings()
            self.app.apply_hotkey()
            self.refresh()

        key.currentTextChanged.connect(lambda _t: changed())
        mode.currentIndexChanged.connect(lambda _i: changed())
        c.add(hbox(label("Key", "Headline"), key, label("Mode", "Headline"), mode, "stretch", spacing=10))
        msg = ("Hold the key, speak, let go. The text appears where your cursor is. Tap twice quickly to keep "
               "listening hands-free; press once more to finish." if s.hotkey_mode == "hold"
               else "Press once to start listening and again to finish.")
        c.add(label(msg, "Secondary", wrap=True))
        if s.hotkey == "Right Alt" and (win32.layout_has_altgr() or self.app.saw_altgr()):
            c.add(label("Your keyboard layout uses AltGr (Right Alt) for characters like @ or €. While Scribe uses "
                        "Right Alt, those can't be typed with it. Pick another key, such as Right Ctrl, to keep AltGr.",
                        "Secondary", wrap=True))
        v.addWidget(c)

        mc = Card("Microphone")
        self.mic = QComboBox()
        self.mic.addItem("Automatic (the Windows default microphone)", "")
        for name in self.app.list_mics():
            self.mic.addItem(name, name)
        i = self.mic.findData(s.microphone)
        self.mic.setCurrentIndex(max(0, i))
        self.mic.currentIndexChanged.connect(lambda _i: (setattr(s, "microphone", self.mic.currentData()),
                                                        self.app.save_settings(), self.app.apply_microphone()))
        self.mic_meter = LevelMeter()
        test = QPushButton("Test")
        test.setFixedWidth(90)
        test.setCheckable(True)
        test.toggled.connect(self._mic_test)
        mc.add(hbox(self.mic, test, spacing=8))
        mc.add(self.mic_meter)
        mc.add(label("If nothing moves, check Windows Settings › Privacy & security › Microphone › "
                     "“Let desktop apps access your microphone”.", "Meta", wrap=True))
        v.addWidget(mc)

        lc = Card("Lid closed")
        lc.add(self._check("Keep listening with the lid closed", "keep_listening_lid_closed",
                           lambda _on: self.app.apply_lid_setting(),
                           "While Scribe runs, closing the lid doesn't put the PC to sleep, so dictation and meeting "
                           "recordings keep going. Your usual lid setting comes back when you turn this off or quit "
                           "Scribe. No admin rights needed."))
        from ..power import LID_NOTE

        lc.add(label(LID_NOTE, "Meta", wrap=True))
        if getattr(self.app, "lid_message", ""):
            lc.add(label(self.app.lid_message, "Secondary", wrap=True))
        v.addWidget(lc)

        sc = Card("Style")
        row = QHBoxLayout()
        row.setSpacing(10)
        g = QButtonGroup(sc)
        g.setExclusive(True)
        for key_, (title, detail, example) in textpipe.STYLES.items():
            b = QPushButton()
            b.setObjectName("StyleCard")
            b.setCheckable(True)
            b.setChecked(s.style == key_)
            b.setMinimumHeight(78)
            b.setCursor(Qt.CursorShape.PointingHandCursor)
            bl = QVBoxLayout(b)
            bl.setContentsMargins(14, 10, 14, 10)
            bl.setSpacing(2)
            t = label(title, "Headline")
            t.setAttribute(Qt.WidgetAttribute.WA_TransparentForMouseEvents)
            d = label(detail, "Secondary", wrap=True)
            d.setAttribute(Qt.WidgetAttribute.WA_TransparentForMouseEvents)
            bl.addWidget(t)
            bl.addWidget(d)
            bl.addStretch(1)
            b.toggled.connect(lambda on, k=key_: on and (setattr(s, "style", k), self.app.save_settings(),
                                                          self.style_example.setText(textpipe.STYLES[k][2])))
            g.addButton(b)
            row.addWidget(b, 1)
        sc.add(row)
        self.style_example = label(textpipe.STYLES[s.style][2], "Quote", wrap=True)
        sc.add(self.style_example)
        sc.add(self._check("Remove um, uh and repeated words (Natural and Polished)", "remove_fillers"))
        v.addWidget(sc)

        ic = Card("Typing the text")
        pm = QComboBox()
        for k, t in PASTE_METHODS.items():
            pm.addItem(t, k)
        pm.setCurrentIndex(max(0, pm.findData(s.paste_method)))
        pm.currentIndexChanged.connect(lambda _i: (setattr(s, "paste_method", pm.currentData()), self.app.save_settings()))
        ic.add(pm)
        ic.add(self._check("Put my clipboard back after pasting", "restore_clipboard"))
        ic.add(self._check("Add a space after each dictation", "add_trailing_space"))
        ic.add(label("Apps running as administrator don't accept typing from normal apps (a Windows rule). For "
                     "those, Scribe leaves the text on the clipboard and tells you to press Ctrl+V.", "Meta", wrap=True))
        v.addWidget(ic)

    def _mic_test(self, on):
        if on:
            try:
                self.app.mic_test_start()
                self._mic_timer.start(60)
            except Exception as e:  # noqa: BLE001
                QMessageBox.warning(self, "Microphone", f"Couldn't open the microphone:\n{e}")
        else:
            self._stop_mic_test()

    def _stop_mic_test(self):
        self._mic_timer.stop()
        self.app.mic_test_stop()

    def _mic_tick(self):
        self.mic_meter.set(self.app.mic_test_level())

    def _meetings(self, v):
        v.addWidget(label("Meetings", "PageTitle"))
        c = Card("Recording")
        c.add(self._check("Also record what this PC plays (system audio)", "meeting_system_audio", None,
                          "Uses Windows' loopback capture of your speakers, so the other side of a call is included. "
                          "No driver, no admin."))
        c.add(self._check("Label who spoke (speaker diarization on this PC)", "meeting_speaker_labels"))
        c.add(self._check("Keep the meeting audio", "meeting_keep_audio"))
        c.add(self._consent_toggle())
        v.addWidget(c)
        n = Card("Noisy rooms")
        wf = QComboBox()
        for k, t in (("auto", "Auto (only when the recording is loud)"), ("on", "On"), ("off", "Off")):
            wf.addItem(t, k)
        wf.setCurrentIndex(max(0, wf.findData(self.app.settings.meeting_words_first)))
        wf.currentIndexChanged.connect(lambda _i: (setattr(self.app.settings, "meeting_words_first", wf.currentData()),
                                                  self.app.save_settings()))
        n.add(hbox(label("Catch more speech in noisy rooms (Words first)", "Headline"), "stretch", wf))
        n.add(label("In a loud room the speaker model can miss bits of speech. With this on, Scribe also writes down "
                    "speech no speaker was found for and gives it to the person who spoke nearest in time.",
                    "Meta", wrap=True))
        v.addWidget(n)

    def _consent_toggle(self):
        cb = QCheckBox("Remind me to tell people I'm recording")
        cb.setChecked(not self.app.settings.consent_hidden)
        cb.toggled.connect(lambda on: (setattr(self.app.settings, "consent_hidden", not on), self.app.save_settings()))
        return cb

    def _updates(self, v):
        v.addWidget(label("Updates", "PageTitle"))
        c = Card("Scribe for Windows")
        c.add(label(f"Version {__version__}", "Headline"))
        from ..app import updates_off_reason

        off = updates_off_reason()
        if off:  # MSIX (Store updates it) or a from-source install (update command)
            c.add(label(off, "Secondary", wrap=True))
            v.addWidget(c)
            return
        from .. import ota

        if ota.is_terminal_install():
            c.add(self._check("Check for updates", "check_updates", None,
                              "At start and every few hours, Scribe asks GitHub for the newest Windows version."))
            c.add(self._check("Install updates automatically", "auto_install_updates", None,
                              "Installs a new version by itself and restarts Scribe, never while you're dictating or "
                              "recording a meeting. When off, you get an \u201cUpdate ready\u201d button instead."))
        else:
            c.add(self._check("Check for updates once a day", "check_updates"))
        self.up_status = label(self.app.update_status, "Secondary", wrap=True)
        c.add(self.up_status)
        b = QPushButton("Check now")
        b.clicked.connect(lambda: self.app.check_updates(manual=True))
        row = hbox(b)
        if self.app.update_ready:
            r = QPushButton("Restart to update")
            r.setObjectName("Primary")
            r.clicked.connect(self.app.restart_to_update)
            row.addWidget(r)
        row.addStretch(1)
        c.add(row)
        c.add(label("Updates are pip-installed into Scribe's own Python environment from the exact GitHub commit that "
                    "was checked, then Scribe restarts. Per user, no admin rights needed. Your history, meetings, "
                    "dictionary and models are kept." if ota.is_terminal_install() else
                    "Updates come from this app's GitHub releases tagged windows-…, are checked with SHA-256, "
                    "download to your own folder and are swapped in when Scribe restarts. No admin rights needed.",
                    "Meta", wrap=True))
        v.addWidget(c)

    def _about(self, v):
        v.addWidget(label("About", "PageTitle"))
        c = Card("Scribe for Windows")
        c.add(label(f"Version {__version__} (preview)", "Headline"))
        c.add(label("Speech recognition, speaker labels and notes all run on this PC. No audio or text leaves it, "
                    "and Scribe never needs administrator rights.", "Secondary", wrap=True))
        b = QPushButton("Credits && licenses")
        b.clicked.connect(self.app.show_credits)
        c.add(hbox(b, "stretch"))
        v.addWidget(c)


# ---------------------------------------------------------------------------------------------
# Credits & licenses
# ---------------------------------------------------------------------------------------------


class CreditsPage(Page):
    title = "Credits & licenses"

    def __init__(self, app):
        super().__init__(app)
        inner = QWidget()
        inner.setObjectName("Page")
        self.v = QVBoxLayout(inner)
        self.v.setContentsMargins(28, 24, 28, 28)
        self.v.setSpacing(14)
        lay = QVBoxLayout(self)
        lay.setContentsMargins(0, 0, 0, 0)
        lay.addWidget(scroll_page(inner))

    def refresh(self):
        clear_layout(self.v)
        self.v.addWidget(label("Credits & licenses", "PageTitle"))
        try:
            data = json.loads(resource_path("licenses/licenses.json").read_text(encoding="utf-8"))
        except Exception:  # noqa: BLE001
            data = {"groups": []}
        legal = Card("Legal")
        legal.add(hbox(label("Privacy Policy", "Reading"), "stretch", chip("Coming soon")))
        legal.add(hbox(label("Terms of Use", "Reading"), "stretch", chip("Coming soon")))
        self.v.addWidget(legal)
        for grp in data.get("groups", []):
            c = Card(grp["title"])
            for it in grp["items"]:
                ver = it.get("version") or _dist_version(it.get("dist"))
                top = hbox(label(it["name"], "Headline"), label(ver, "Meta") if ver else label("", "Meta"),
                           "stretch", chip(it["license"]), spacing=8)
                c.add(top)
                if it.get("note"):
                    c.add(label(it["note"], "Secondary", wrap=True))
                links = QHBoxLayout()
                links.setSpacing(14)
                if it.get("url"):
                    b = QPushButton("Website")
                    b.setObjectName("Link")
                    b.clicked.connect(lambda _c=False, u=it["url"]: QDesktopServices.openUrl(QUrl(u)))
                    links.addWidget(b)
                if it.get("file"):
                    b = QPushButton("View license")
                    b.setObjectName("Link")
                    b.clicked.connect(lambda _c=False, f=it["file"], n=it["name"]: self._view(n, f))
                    links.addWidget(b)
                links.addStretch(1)
                c.add(links)
            self.v.addWidget(c)
        self.v.addStretch(1)

    def _view(self, name, file):
        dlg = QDialog(self)
        dlg.setWindowTitle(f"{name}: license")
        dlg.resize(640, 560)
        lay = QVBoxLayout(dlg)
        t = QPlainTextEdit()
        t.setReadOnly(True)
        try:
            t.setPlainText(resource_path("licenses/" + file).read_text(encoding="utf-8", errors="replace"))
        except Exception as e:  # noqa: BLE001
            t.setPlainText(f"License text missing: {e}")
        lay.addWidget(t)
        dlg.exec()


def _dist_version(dist: str | None) -> str:
    if not dist:
        return ""
    try:
        from importlib.metadata import version

        return version(dist)
    except Exception:  # noqa: BLE001
        return ""
