"""Shared widgets: line icons (drawn, no emoji, no icon fonts), cards, poster tiles, charts, chips."""

from __future__ import annotations

import datetime as dt
import math

from PySide6.QtCore import QPointF, QRectF, QSize, Qt
from PySide6.QtGui import QColor, QFont, QFontMetrics, QIcon, QPainter, QPainterPath, QPen, QPixmap
from PySide6.QtWidgets import (QFrame, QHBoxLayout, QLabel, QPushButton, QSizePolicy, QVBoxLayout, QWidget)

from .theme import APP_COLORS, FONT, NUMBER_FONTS, POSTER, R_TILE, SPEAKER_COLORS, T

# ---------------------------------------------------------------------------------------------
# Icons
# ---------------------------------------------------------------------------------------------


def _draw_icon(p: QPainter, name: str, s: float) -> None:
    def P(x, y):
        return QPointF(x * s / 20, y * s / 20)

    if name == "home":
        path = QPainterPath(P(3, 9))
        for pt in [(10, 3), (17, 9), (17, 17), (12, 17), (12, 12), (8, 12), (8, 17), (3, 17), (3, 9)]:
            path.lineTo(P(*pt))
        p.drawPath(path)
    elif name == "history":
        p.drawEllipse(QRectF(P(3, 3), P(17, 17)))
        p.drawLine(P(10, 6), P(10, 10.5))
        p.drawLine(P(10, 10.5), P(13, 12.5))
    elif name == "meetings":
        p.drawEllipse(QRectF(P(4, 3), P(10, 9)))
        p.drawArc(QRectF(P(1.5, 11), P(12.5, 21)), 0, 180 * 16)
        p.drawEllipse(QRectF(P(12, 4.5), P(16.5, 9)))
        p.drawArc(QRectF(P(11, 11.5), P(19, 19)), 0, 180 * 16)
    elif name == "dictionary":
        path = QPainterPath(P(4, 4))
        path.lineTo(P(14, 4))
        path.lineTo(P(16, 6))
        path.lineTo(P(16, 17))
        path.lineTo(P(6, 17))
        path.quadTo(P(4, 17), P(4, 15))
        path.closeSubpath()
        p.drawPath(path)
        p.drawLine(P(7, 8), P(13, 8))
        p.drawLine(P(7, 11), P(12, 11))
    elif name == "settings":
        p.drawEllipse(QRectF(P(7.5, 7.5), P(12.5, 12.5)))
        for i in range(8):
            a = i * math.pi / 4
            p.drawLine(QPointF(s / 2 + math.cos(a) * s * 0.27, s / 2 + math.sin(a) * s * 0.27),
                       QPointF(s / 2 + math.cos(a) * s * 0.4, s / 2 + math.sin(a) * s * 0.4))
        p.drawEllipse(QRectF(P(5.2, 5.2), P(14.8, 14.8)))
    elif name == "search":
        p.drawEllipse(QRectF(P(3.5, 3.5), P(12.5, 12.5)))
        p.drawLine(P(11.5, 11.5), P(16.5, 16.5))
    elif name == "copy":
        p.drawRoundedRect(QRectF(P(7, 7), P(16, 16)), 2, 2)
        p.drawLine(P(4, 13), P(4, 4))
        p.drawLine(P(4, 4), P(13, 4))
    elif name == "edit":
        p.drawLine(P(4, 16), P(5, 12))
        p.drawLine(P(5, 12), P(13, 4))
        p.drawLine(P(13, 4), P(16, 7))
        p.drawLine(P(16, 7), P(8, 15))
        p.drawLine(P(8, 15), P(4, 16))
    elif name == "trash":
        p.drawLine(P(4, 6), P(16, 6))
        p.drawLine(P(8, 6), P(8, 4))
        p.drawLine(P(8, 4), P(12, 4))
        p.drawLine(P(12, 4), P(12, 6))
        path = QPainterPath(P(5.5, 6))
        path.lineTo(P(6.5, 17))
        path.lineTo(P(13.5, 17))
        path.lineTo(P(14.5, 6))
        p.drawPath(path)
    elif name == "close":
        p.drawLine(P(5, 5), P(15, 15))
        p.drawLine(P(15, 5), P(5, 15))
    elif name == "people":
        _draw_icon(p, "meetings", s)
    elif name == "profile":
        p.drawEllipse(QRectF(P(6.5, 3), P(13.5, 10)))
        p.drawArc(QRectF(P(3.5, 12), P(16.5, 25)), 20 * 16, 140 * 16)
    elif name == "mic":
        p.drawRoundedRect(QRectF(P(7.5, 2.5), P(12.5, 12)), 2.5 * s / 20, 2.5 * s / 20)
        p.drawArc(QRectF(P(4.5, 6), P(15.5, 14.5)), 180 * 16, 180 * 16)
        p.drawLine(P(10, 14.5), P(10, 17.5))
    elif name == "lid":
        p.drawRoundedRect(QRectF(P(4, 4), P(16, 12)), 1.5, 1.5)
        p.drawLine(P(2, 15), P(18, 15))
    elif name == "plus":
        p.drawLine(P(10, 4), P(10, 16))
        p.drawLine(P(4, 10), P(16, 10))
    elif name == "export":
        p.drawLine(P(10, 3), P(10, 12))
        p.drawLine(P(6.5, 6.5), P(10, 3))
        p.drawLine(P(13.5, 6.5), P(10, 3))
        path = QPainterPath(P(4, 10))
        path.lineTo(P(4, 17))
        path.lineTo(P(16, 17))
        path.lineTo(P(16, 10))
        p.drawPath(path)


def make_icon(name: str, color: str | None = None, size: int = 20, width: float = 1.6) -> QIcon:
    dpr = 2
    pm = QPixmap(size * dpr, size * dpr)
    pm.fill(Qt.GlobalColor.transparent)
    p = QPainter(pm)
    p.setRenderHint(QPainter.RenderHint.Antialiasing)
    p.scale(dpr, dpr)
    pen = QPen(QColor(color or T["text2"]), width)
    pen.setCapStyle(Qt.PenCapStyle.RoundCap)
    pen.setJoinStyle(Qt.PenJoinStyle.RoundJoin)
    p.setPen(pen)
    p.setBrush(Qt.BrushStyle.NoBrush)
    _draw_icon(p, name, size)
    p.end()
    pm.setDevicePixelRatio(dpr)
    return QIcon(pm)


def dot_icon(color: str, d: int = 8) -> QIcon:
    """A small rounded square in an app's color (filter chips)."""
    pm = QPixmap(d * 2, d * 2)
    pm.fill(Qt.GlobalColor.transparent)
    p = QPainter(pm)
    p.setRenderHint(QPainter.RenderHint.Antialiasing)
    p.setPen(Qt.PenStyle.NoPen)
    p.setBrush(QColor(color))
    p.drawRoundedRect(QRectF(0, 0, d * 2, d * 2), 4, 4)
    p.end()
    pm.setDevicePixelRatio(2)
    return QIcon(pm)


def icon_button(name: str, tip: str, cb=None, size: int = 16) -> QPushButton:
    b = QPushButton()
    b.setObjectName("Flat")
    b.setIcon(make_icon(name, T["text2"], size))
    b.setIconSize(QSize(size, size))
    b.setToolTip(tip)
    b.setAccessibleName(tip)
    b.setCursor(Qt.CursorShape.PointingHandCursor)
    if cb:
        b.clicked.connect(cb)
    return b


# ---------------------------------------------------------------------------------------------
# Text helpers and containers
# ---------------------------------------------------------------------------------------------


def label(text: str, kind: str = "", wrap: bool = False, selectable: bool = False) -> QLabel:
    l = QLabel(text)
    if kind:
        l.setObjectName(kind)
    l.setWordWrap(wrap)
    if selectable:
        l.setTextInteractionFlags(Qt.TextInteractionFlag.TextSelectableByMouse)
    return l


def section(title: str) -> QLabel:
    return label(title, "Section")


class Card(QFrame):
    def __init__(self, title: str | None = None, padding: int = 20, spacing: int = 12):
        super().__init__()
        self.setObjectName("Card")
        self.lay = QVBoxLayout(self)
        self.lay.setContentsMargins(padding, padding - 2, padding, padding)
        self.lay.setSpacing(spacing)
        if title:
            t = label(title, "CardTitle")
            self.lay.addWidget(t)
            self.title_label = t

    def add(self, w):
        if isinstance(w, QWidget):
            self.lay.addWidget(w)
        else:
            self.lay.addLayout(w)
        return w


def hbox(*items, spacing: int = 8, margins=(0, 0, 0, 0)) -> QHBoxLayout:
    h = QHBoxLayout()
    h.setSpacing(spacing)
    h.setContentsMargins(*margins)
    for it in items:
        if it == "stretch":
            h.addStretch(1)
        elif isinstance(it, QWidget):
            h.addWidget(it)
        else:
            h.addLayout(it)
    return h


def chip(text: str) -> QLabel:
    c = label(text, "Chip")
    c.setSizePolicy(QSizePolicy.Policy.Maximum, QSizePolicy.Policy.Fixed)
    return c


# ---------------------------------------------------------------------------------------------
# Poster tiles
# ---------------------------------------------------------------------------------------------


def fmt_int(n: float) -> str:
    return f"{int(round(n)):,}"


class PosterTile(QWidget):
    """Colored tile with a huge bold number. kind: bars | dots | ring | none."""

    def __init__(self, color: str, caption: str, number: str, detail: str = "", height: int = 186):
        super().__init__()
        self.color, self.caption, self.number, self.detail = color, caption, number, detail
        self.kind = "none"
        self.values: list = []
        self.setMinimumHeight(height)
        self.setMaximumHeight(height)
        self.setMinimumWidth(130)
        self.setSizePolicy(QSizePolicy.Policy.Expanding, QSizePolicy.Policy.Fixed)
        self.setAccessibleName(f"{caption}: {number}. {detail}")

    def set(self, number: str, detail: str = "", kind: str = "none", values=None):
        self.number, self.detail, self.kind, self.values = number, detail, kind, values or []
        self.setAccessibleName(f"{self.caption}: {number}. {detail}")
        self.update()

    def paintEvent(self, _e):
        # Poster A: caption top left, little chart top right, a huge heavy number, detail at the bottom.
        p = QPainter(self)
        p.setRenderHint(QPainter.RenderHint.Antialiasing)
        p.setRenderHint(QPainter.RenderHint.TextAntialiasing)
        r = QRectF(self.rect()).adjusted(0.5, 0.5, -0.5, -0.5)
        p.setPen(QPen(QColor("#2E2E32"), 1) if (self.color == POSTER["black"] and T.dark) else Qt.PenStyle.NoPen)
        p.setBrush(QColor(self.color))
        p.drawRoundedRect(r, R_TILE, R_TILE)
        white = QColor("#FFFFFF")
        soft = QColor(255, 255, 255, 215)
        big = self.height() >= 140
        pad = 20 if big else 16
        f = QFont(FONT)
        f.setPixelSize(15 if big else 13)
        f.setWeight(QFont.Weight.Normal)
        p.setFont(f)
        p.setPen(soft)
        cw, ch = (min(120, r.width() * 0.34), 40) if big else (min(90, r.width() * 0.3), 26)
        x0, y0 = r.width() - pad - cw, pad
        cap_w = r.width() - 2 * pad - (cw + 12 if self.kind != "none" and self.values else 0)
        p.drawText(QRectF(pad, pad - 2, cap_w, 22), Qt.AlignmentFlag.AlignLeft | Qt.AlignmentFlag.AlignVCenter,
                   QFontMetrics(f).elidedText(self.caption, Qt.TextElideMode.ElideRight, int(cap_w)))
        nf = QFont()
        nf.setFamilies(NUMBER_FONTS)
        nf.setWeight(QFont.Weight.ExtraBold)
        nf.setLetterSpacing(QFont.SpacingType.PercentageSpacing, 100)
        px = (76 if self.height() >= 170 else 56) if big else 44
        avail = r.width() - 2 * pad
        nf.setPixelSize(px)
        while px > 28 and QFontMetrics(nf).horizontalAdvance(self.number) > avail:  # long text ("Chrome") shrinks
            px -= 4
            nf.setPixelSize(px)
        p.setFont(nf)
        p.setPen(white)
        num_top = (48 if self.height() >= 170 else 40) if big else 34
        num_h = (r.height() - pad - 26 - num_top) if big else 52
        p.drawText(QRectF(pad - 2, num_top, avail + 2, num_h), Qt.AlignmentFlag.AlignLeft | Qt.AlignmentFlag.AlignVCenter,
                   self.number)
        f.setPixelSize(14 if big else 12)
        p.setFont(f)
        p.setPen(soft)
        p.drawText(QRectF(pad, r.height() - pad - 20, avail, 20), Qt.AlignmentFlag.AlignLeft | Qt.AlignmentFlag.AlignVCenter,
                   QFontMetrics(f).elidedText(self.detail, Qt.TextElideMode.ElideRight, int(avail)))
        # little chart, top right
        if self.kind == "bars" and self.values:
            mx = max(max(self.values), 1)
            n = len(self.values)
            step = cw / n
            bw = max(4.0, step * 0.55)
            for i, v in enumerate(self.values):
                h = max(4, ch * v / mx)
                x = x0 + i * step
                p.setPen(Qt.PenStyle.NoPen)
                p.setBrush(QColor(255, 255, 255, 240 if i == n - 1 or v >= mx else 120 if v else 70))
                p.drawRoundedRect(QRectF(x, y0 + ch - h, bw, h), 1.5, 1.5)
        elif self.kind == "dots" and self.values:
            n = len(self.values)
            d = min(14.0, cw / n * 0.72)
            step = cw / n
            for i, on in enumerate(self.values):
                x = x0 + i * step
                p.setPen(Qt.PenStyle.NoPen)
                p.setBrush(QColor(255, 255, 255, 245) if on else QColor(255, 255, 255, 70))
                p.drawRoundedRect(QRectF(x, y0 + 4, d, d), 3, 3)
        elif self.kind == "ring" and self.values:
            frac = max(0.0, min(1.0, self.values[0]))
            d = ch + (8 if big else 4)
            rr = QRectF(r.width() - pad - d + 2, y0 - 2, d - 4, d - 4)
            p.setPen(QPen(QColor(255, 255, 255, 70), 5 if big else 4))
            p.setBrush(Qt.BrushStyle.NoBrush)
            p.drawEllipse(rr)
            pen = QPen(QColor("#FFFFFF"), 5 if big else 4)
            pen.setCapStyle(Qt.PenCapStyle.RoundCap)
            p.setPen(pen)
            p.drawArc(rr, 90 * 16, int(-360 * 16 * frac))
        p.end()


# ---------------------------------------------------------------------------------------------
# Heatmap (last 26 weeks) and horizontal bars
# ---------------------------------------------------------------------------------------------


class Heatmap(QWidget):
    CELL = 15

    def __init__(self):
        super().__init__()
        self.grid: list[list[int]] = [[0] * 7 for _ in range(26)]
        self.start = dt.date.today()
        # Fixed cell size: a height that depended on the width could fight the scroll bar
        # (taller -> scroll bar -> narrower -> shorter -> no scroll bar -> wider ...).
        self.setFixedHeight(18 + 7 * (self.CELL + 3))
        self.setSizePolicy(QSizePolicy.Policy.Expanding, QSizePolicy.Policy.Fixed)

    def set(self, grid, start):
        self.grid, self.start = grid, start
        self.update()

    def paintEvent(self, _e):
        p = QPainter(self)
        p.setRenderHint(QPainter.RenderHint.Antialiasing)
        cols = len(self.grid)
        left = 30
        gap = 3
        cell = max(4.0, min(float(self.CELL), (self.width() - left - gap * cols) / cols))
        vals = [v for c in self.grid for v in c if v]
        mx = max(vals) if vals else 1
        f = QFont(FONT)
        f.setPixelSize(11)
        p.setFont(f)
        p.setPen(QColor(T["text3"]))
        for r, name in ((0, "Mon"), (2, "Wed"), (4, "Fri")):
            p.drawText(QRectF(0, 18 + r * (cell + gap), left - 4, cell), Qt.AlignmentFlag.AlignVCenter, name)
        last_month = None
        today = dt.date.today()
        for c in range(cols):
            d0 = self.start + dt.timedelta(weeks=c)
            if d0.month != last_month:
                last_month = d0.month
                p.setPen(QColor(T["text3"]))
                p.drawText(QRectF(left + c * (cell + gap), 0, 40, 14), Qt.AlignmentFlag.AlignLeft, d0.strftime("%b"))
            for r in range(7):
                day = d0 + dt.timedelta(days=r)
                if day > today:
                    continue
                v = self.grid[c][r]
                lvl = 0 if not v else min(4, 1 + int(3 * v / mx))
                p.setPen(Qt.PenStyle.NoPen)
                p.setBrush(QColor(T.heat[lvl]))
                p.drawRoundedRect(QRectF(left + c * (cell + gap), 18 + r * (cell + gap), cell, cell), 2, 2)
        p.end()


class BarList(QWidget):
    """Rows of name + colored bar + value (Where you talk, Who talked)."""

    def __init__(self, colors=None):
        super().__init__()
        self.items: list[tuple[str, float, str]] = []
        self.colors = colors or APP_COLORS

    def set(self, items: list[tuple[str, float, str]]):
        self.items = items
        self.setMinimumHeight(max(30, 30 * len(items)))
        self.update()

    def paintEvent(self, _e):
        p = QPainter(self)
        p.setRenderHint(QPainter.RenderHint.Antialiasing)
        f = QFont(FONT)
        f.setPixelSize(13)
        p.setFont(f)
        mx = max([v for _n, v, _t in self.items] + [1])
        name_w = 120
        val_w = 90
        for i, (name, v, txt) in enumerate(self.items):
            y = i * 30
            col = QColor(self.colors[i] if i < len(self.colors) and name != "Other" else "#9A9AA3")
            p.setPen(QColor(T["text"]))
            p.drawText(QRectF(0, y, name_w - 8, 22), Qt.AlignmentFlag.AlignVCenter | Qt.AlignmentFlag.AlignLeft,
                       p.fontMetrics().elidedText(name, Qt.TextElideMode.ElideRight, name_w - 10))
            w = max(4, (self.width() - name_w - val_w) * v / mx)
            p.setPen(Qt.PenStyle.NoPen)
            p.setBrush(QColor(T["well"]))
            p.drawRoundedRect(QRectF(name_w, y + 7, self.width() - name_w - val_w, 8), 4, 4)
            p.setBrush(col)
            p.drawRoundedRect(QRectF(name_w, y + 7, w, 8), 4, 4)
            p.setPen(QColor(T["text2"]))
            p.drawText(QRectF(self.width() - val_w + 8, y, val_w - 8, 22),
                       Qt.AlignmentFlag.AlignVCenter | Qt.AlignmentFlag.AlignRight, txt)
        p.end()


class Avatar(QWidget):
    def __init__(self, text: str, index: int, size: int = 26, named: bool = True):
        super().__init__()
        self.text = (text or "?")[:1].upper()
        self.color = SPEAKER_COLORS[index % len(SPEAKER_COLORS)] if named else "#9A9AA3"
        self.setFixedSize(size, size)

    def paintEvent(self, _e):
        p = QPainter(self)
        p.setRenderHint(QPainter.RenderHint.Antialiasing)
        p.setPen(Qt.PenStyle.NoPen)
        p.setBrush(QColor(self.color))
        p.drawEllipse(self.rect())
        f = QFont(FONT)
        f.setPixelSize(int(self.height() * 0.48))
        f.setWeight(QFont.Weight.DemiBold)
        p.setFont(f)
        p.setPen(QColor("#FFFFFF"))
        p.drawText(self.rect(), Qt.AlignmentFlag.AlignCenter, self.text)
        p.end()


class Dot(QWidget):
    def __init__(self, color: str, size: int = 8):
        super().__init__()
        self.color = color
        self.setFixedSize(size, size)

    def paintEvent(self, _e):
        p = QPainter(self)
        p.setRenderHint(QPainter.RenderHint.Antialiasing)
        p.setPen(Qt.PenStyle.NoPen)
        p.setBrush(QColor(self.color))
        p.drawEllipse(self.rect())
        p.end()


class LevelMeter(QWidget):
    def __init__(self):
        super().__init__()
        self.level = 0.0
        self.setFixedHeight(8)
        self.setMinimumWidth(120)

    def set(self, v: float):
        self.level = max(0.0, min(1.0, v))
        self.update()

    def paintEvent(self, _e):
        p = QPainter(self)
        p.setRenderHint(QPainter.RenderHint.Antialiasing)
        p.setPen(Qt.PenStyle.NoPen)
        p.setBrush(QColor(T["well"]))
        p.drawRoundedRect(QRectF(self.rect()), 4, 4)
        p.setBrush(QColor(POSTER["green"]))
        p.drawRoundedRect(QRectF(0, 0, self.width() * self.level, self.height()), 4, 4)
        p.end()
