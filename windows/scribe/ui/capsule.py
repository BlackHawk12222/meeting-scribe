"""The dictation capsule (DESIGN.md section 6), never takes focus.

Always black #141416 with a 1 px white @ 12 % edge, 34 px thick, radius 17, in both themes.
    listening  red dot, white waveform, timer
    thinking   three dots
    done       green check + "Pasted into <App>"
    problem    red cross + message (+ "Open Settings" when there is a fix)
"""

from __future__ import annotations

import time

from PySide6.QtCore import QPointF, QRectF, Qt, QTimer, Signal
from PySide6.QtGui import QColor, QCursor, QFont, QFontMetrics, QGuiApplication, QPainter, QPainterPath, QPen
from PySide6.QtWidgets import QWidget

from .. import win32
from .theme import CAPSULE_BG, FONT, POSTER

RED = "#E5484D"
H = 34


class Capsule(QWidget):
    open_settings = Signal()

    def __init__(self):
        super().__init__(None, Qt.WindowType.Tool | Qt.WindowType.FramelessWindowHint
                         | Qt.WindowType.WindowStaysOnTopHint | Qt.WindowType.WindowDoesNotAcceptFocus)
        self.setAttribute(Qt.WidgetAttribute.WA_TranslucentBackground)
        self.setAttribute(Qt.WidgetAttribute.WA_ShowWithoutActivating)
        self.setFocusPolicy(Qt.FocusPolicy.NoFocus)
        self.state = "hidden"
        self.message = ""
        self.fix = False
        self.level_fn = None
        self.t0 = 0.0
        self.levels = [0.0] * 14
        self.phase = 0
        self._styled = False
        self._timer = QTimer(self)
        self._timer.timeout.connect(self._tick)
        self._hide = QTimer(self)
        self._hide.setSingleShot(True)
        self._hide.timeout.connect(self.hide_now)
        self.font_ = QFont(FONT)
        self.font_.setPixelSize(13)
        self.font_.setWeight(QFont.Weight.Medium)
        self.setAccessibleName("Scribe dictation status")

    # ---- public --------------------------------------------------------------------------

    def show_state(self, state: str, message: str = "", hide_after_ms: int | None = None, level_fn=None,
                   fix: bool = False):
        self.state, self.message, self.level_fn, self.fix = state, message, level_fn, fix
        if state == "listening":
            self.t0 = time.monotonic()
            self.levels = [0.0] * 14
        self._hide.stop()
        self._resize_place()
        if not self.isVisible():
            self.show()
            if not self._styled:
                win32.make_no_activate(int(self.winId()))
                self._styled = True
        self.raise_()
        if state in ("listening", "thinking"):
            self._timer.start(50)
        else:
            self._timer.stop()
        if hide_after_ms:
            self._hide.start(hide_after_ms)
        self.update()

    def hide_now(self):
        self.state = "hidden"
        self._timer.stop()
        self.hide()

    # ---- layout ----------------------------------------------------------------------------

    def _content_width(self) -> int:
        fm = QFontMetrics(self.font_)
        if self.state == "listening":
            return 12 + 10 + 10 + 14 * 4 + 10 + fm.horizontalAdvance("0:00") + 14
        if self.state == "thinking":
            return 14 + 30 + 10 + fm.horizontalAdvance(self.message or "Thinking") + 16
        w = 14 + 18 + 10 + fm.horizontalAdvance(self.message) + 16
        if self.fix:
            w += fm.horizontalAdvance("Open Settings") + 16
        return min(w, 520)

    def _resize_place(self):
        w = self._content_width()
        self.resize(w + 2, H + 2)
        screen = QGuiApplication.screenAt(QCursor.pos()) or QGuiApplication.primaryScreen()
        g = screen.availableGeometry()
        self.move(g.x() + (g.width() - self.width()) // 2, g.y() + g.height() - self.height() - 28)

    # ---- animation -------------------------------------------------------------------------

    def _tick(self):
        self.phase += 1
        if self.state == "listening" and self.level_fn:
            try:
                v = float(self.level_fn())
            except Exception:  # noqa: BLE001
                v = 0.0
            self.levels = self.levels[1:] + [v]
        self.update()

    # ---- paint -------------------------------------------------------------------------------

    def paintEvent(self, _e):
        p = QPainter(self)
        p.setRenderHint(QPainter.RenderHint.Antialiasing)
        r = QRectF(0.5, 0.5, self.width() - 1, H)
        p.setPen(QPen(QColor(255, 255, 255, 31), 1))
        p.setBrush(QColor(CAPSULE_BG))
        p.drawRoundedRect(r, 17, 17)
        p.setFont(self.font_)
        mid = r.center().y()
        white = QColor("#FFFFFF")
        if self.state == "listening":
            p.setPen(Qt.PenStyle.NoPen)
            p.setBrush(QColor(RED))
            p.drawEllipse(QPointF(18, mid), 5, 5)
            x = 32
            for v in self.levels:
                h = 3 + 18 * min(1.0, v)
                p.setBrush(white)
                p.drawRoundedRect(QRectF(x, mid - h / 2, 2.5, h), 1.2, 1.2)
                x += 4
            secs = int(time.monotonic() - self.t0)
            p.setPen(QColor(255, 255, 255, 210))
            p.drawText(QRectF(x + 8, 0, 60, H), Qt.AlignmentFlag.AlignVCenter | Qt.AlignmentFlag.AlignLeft,
                       f"{secs // 60}:{secs % 60:02d}")
        elif self.state == "thinking":
            for i in range(3):
                a = 255 if (self.phase // 4) % 3 == i else 110
                p.setPen(Qt.PenStyle.NoPen)
                p.setBrush(QColor(255, 255, 255, a))
                p.drawEllipse(QPointF(20 + i * 10, mid), 3, 3)
            p.setPen(white)
            p.drawText(QRectF(54, 0, self.width() - 60, H), Qt.AlignmentFlag.AlignVCenter, self.message or "Thinking")
        elif self.state in ("done", "problem"):
            x = 14
            # filled 18 px badge (green check / red cross), white mark on it
            p.setPen(Qt.PenStyle.NoPen)
            p.setBrush(QColor(POSTER["green"] if self.state == "done" else RED))
            c = QPointF(x + 9, mid)
            p.drawEllipse(c, 9, 9)
            pen = QPen(white, 1.8)
            pen.setCapStyle(Qt.PenCapStyle.RoundCap)
            pen.setJoinStyle(Qt.PenJoinStyle.RoundJoin)
            p.setPen(pen)
            p.setBrush(Qt.BrushStyle.NoBrush)
            if self.state == "done":
                path = QPainterPath(QPointF(c.x() - 4, c.y() + 0.2))
                path.lineTo(QPointF(c.x() - 1.2, c.y() + 3))
                path.lineTo(QPointF(c.x() + 4.2, c.y() - 3))
                p.drawPath(path)
            else:
                p.drawLine(QPointF(c.x() - 3.2, c.y() - 3.2), QPointF(c.x() + 3.2, c.y() + 3.2))
                p.drawLine(QPointF(c.x() + 3.2, c.y() - 3.2), QPointF(c.x() - 3.2, c.y() + 3.2))
            p.setPen(white)
            fm = p.fontMetrics()
            avail = self.width() - (x + 28) - 16 - (fm.horizontalAdvance("Open Settings") + 16 if self.fix else 0)
            p.drawText(QRectF(x + 28, 0, avail, H), Qt.AlignmentFlag.AlignVCenter,
                       fm.elidedText(self.message, Qt.TextElideMode.ElideRight, int(avail)))
            if self.fix:
                p.setPen(QColor(255, 255, 255, 150))
                p.drawText(QRectF(self.width() - fm.horizontalAdvance("Open Settings") - 16, 0, 200, H),
                           Qt.AlignmentFlag.AlignVCenter, "Open Settings")
        p.end()

    def mousePressEvent(self, e):
        if self.fix:
            self.open_settings.emit()
            self.hide_now()
        super().mousePressEvent(e)
