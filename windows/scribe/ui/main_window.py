"""Main window: 68 px icon rail, 52 px top bar (title, search with Ctrl+K, Record pill), pages."""

from __future__ import annotations

from PySide6.QtCore import QSize, Qt
from PySide6.QtGui import QColor, QIcon, QKeySequence, QPainter, QPixmap, QShortcut
from PySide6.QtWidgets import (QHBoxLayout, QLabel, QLineEdit, QMainWindow, QPushButton, QStackedWidget,
                               QToolButton, QVBoxLayout, QWidget)

from ..config import resource_path
from .pages import CreditsPage, DictionaryPage, HistoryPage, HomePage, MeetingsPage, SettingsPage
from .theme import T, stylesheet
from .widgets import label, make_icon

NAV = [("home", "Home"), ("history", "History"), ("meetings", "Meetings"), ("dictionary", "Dictionary")]


def record_icon(color: str) -> QIcon:
    pm = QPixmap(24, 24)
    pm.fill(Qt.GlobalColor.transparent)
    p = QPainter(pm)
    p.setRenderHint(QPainter.RenderHint.Antialiasing)
    p.setPen(Qt.PenStyle.NoPen)
    p.setBrush(QColor(color))
    p.drawEllipse(6, 6, 12, 12)
    p.end()
    pm.setDevicePixelRatio(2)
    return QIcon(pm)


class MainWindow(QMainWindow):
    def __init__(self, app):
        super().__init__()
        self.app = app
        self.setWindowTitle("Scribe")
        self.resize(1180, 800)
        self.setMinimumSize(900, 600)
        icon = resource_path("Scribe.ico")
        if icon.exists():
            self.setWindowIcon(QIcon(str(icon)))
        root = QWidget()
        root.setObjectName("Content")
        h = QHBoxLayout(root)
        h.setContentsMargins(0, 0, 0, 0)
        h.setSpacing(0)
        # rail
        self.rail = QWidget()
        self.rail.setObjectName("Rail")
        self.rail.setFixedWidth(68)
        rv = QVBoxLayout(self.rail)
        rv.setContentsMargins(12, 14, 12, 14)
        rv.setSpacing(6)
        self.logo = QLabel()
        self.logo.setFixedSize(44, 40)
        self.logo.setAlignment(Qt.AlignmentFlag.AlignCenter)
        rv.addWidget(self.logo)
        rv.addSpacing(10)
        self.rail_buttons: dict[str, QToolButton] = {}
        for key, name in NAV:
            rv.addWidget(self._rail_button(key, name))
        rv.addStretch(1)
        rv.addWidget(self._rail_button("settings", "Settings"))
        h.addWidget(self.rail)
        # content
        col = QWidget()
        col.setObjectName("Content")
        cv = QVBoxLayout(col)
        cv.setContentsMargins(0, 0, 0, 0)
        cv.setSpacing(0)
        top = QWidget()
        top.setObjectName("TopBar")
        top.setFixedHeight(52)
        th = QHBoxLayout(top)
        th.setContentsMargins(24, 0, 16, 0)
        th.setSpacing(10)
        self.title = label("Home", "TopTitle")
        th.addWidget(self.title)
        th.addStretch(1)
        self.search = QLineEdit()
        self.search.setPlaceholderText("Search  (Ctrl+K)")
        self.search.setFixedWidth(210)
        self.search.setClearButtonEnabled(True)
        self.search.textChanged.connect(self._search)
        self.search.setAccessibleName("Search dictations and meetings")
        th.addWidget(self.search)
        self.record = QPushButton("Record")
        self.record.setObjectName("Record")
        self.record.setFixedHeight(28)
        self.record.setIconSize(QSize(12, 12))
        self.record.clicked.connect(self._record_clicked)
        th.addWidget(self.record)
        cv.addWidget(top)
        self.stack = QStackedWidget()
        self.pages = {
            "home": HomePage(app), "history": HistoryPage(app), "meetings": MeetingsPage(app),
            "dictionary": DictionaryPage(app), "settings": SettingsPage(app), "credits": CreditsPage(app),
        }
        for p in self.pages.values():
            self.stack.addWidget(p)
        cv.addWidget(self.stack, 1)
        h.addWidget(col, 1)
        self.setCentralWidget(root)
        QShortcut(QKeySequence("Ctrl+K"), self, activated=lambda: (self.search.setFocus(), self.search.selectAll()))
        self.current = "home"
        self.apply_theme()
        self.go("home")

    def _rail_button(self, key: str, name: str) -> QToolButton:
        b = QToolButton()
        b.setObjectName("RailButton")
        b.setCheckable(True)
        b.setFixedSize(44, 44)
        b.setIconSize(QSize(20, 20))
        b.setToolTip(name)
        b.setAccessibleName(name)
        b.clicked.connect(lambda: self.go(key))
        self.rail_buttons[key] = b
        return b

    def apply_theme(self):
        self.setStyleSheet(stylesheet())
        for key, b in self.rail_buttons.items():
            b.setIcon(make_icon(key, T["text"] if key == self.current else T["text2"], 20))
        self.record.setIcon(record_icon(T["live"]))
        name = "rail-logo-dark@2x.png" if T.dark else "rail-logo-light@2x.png"
        pm = QPixmap(str(resource_path("brand/" + name)))
        if not pm.isNull():
            pm = pm.scaledToHeight(34 * 2, Qt.TransformationMode.SmoothTransformation)
            pm.setDevicePixelRatio(2)
            self.logo.setPixmap(pm)
        else:
            self.logo.setText("S")
        if hasattr(self, "current"):
            self.pages[self.current].refresh()

    def go(self, key: str):
        self.current = key
        for k, b in self.rail_buttons.items():
            b.setChecked(k == key or (key == "credits" and k == "settings"))
            b.setIcon(make_icon(k, T["text"] if b.isChecked() else T["text2"], 20))
        page = self.pages[key]
        self.title.setText(page.title)
        self.stack.setCurrentWidget(page)
        page.refresh()

    def refresh_current(self):
        self.pages[self.current].refresh()

    def _search(self, text):
        if self.current not in ("history", "meetings"):
            if not text:
                return
            self.go("history")
        self.pages[self.current].search(text)

    def _record_clicked(self):
        if self.app.meeting_state == "recording":
            self.app.stop_meeting()
        elif self.app.meeting_state == "idle":
            self.app.start_meeting()
        self.go("meetings")

    def set_recording(self, recording: bool):
        self.record.setText("Stop" if recording else "Record")

    def closeEvent(self, e):
        # Closing the window keeps Scribe running in the tray (dictation keeps working).
        e.ignore()
        self.hide()
