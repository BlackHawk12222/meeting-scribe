"""Scribe design tokens for Windows, from docs/DESIGN.md (0.7.3 "Poster").

Flat white (or near-black) pages, hairline borders, one black Record pill, and color only in the
poster tiles with big bold numbers. No gradients, no glow, no shadows, no emoji.
Never type a color into a screen: use T (the current theme) or POSTER.
"""

from __future__ import annotations

from dataclasses import dataclass

LIGHT = {
    "canvas": "#FFFFFF", "surface": "#FFFFFF", "rail": "#F7F7F8", "raised": "#FFFFFF", "well": "#F7F7F8",
    "hover": "#F5F5F7", "selected": "#EDEDF0", "line": "#E8E8EB", "line2": "#DADADF",
    "text": "#111113", "text2": "#6B6B73", "text3": "#707078",
    "primary": "#111113", "onPrimary": "#FFFFFF", "accent": "#5B57D9", "live": "#E5484D",
}
DARK = {
    "canvas": "#111112", "surface": "#111112", "rail": "#0B0B0C", "raised": "#1A1A1C", "well": "#161618",
    "hover": "#19191B", "selected": "#232326", "line": "#232326", "line2": "#2E2E32",
    "text": "#EDEDF0", "text2": "#9A9AA3", "text3": "#86868E",
    "primary": "#EDEDF0", "onPrimary": "#111113", "accent": "#8E8BF5", "live": "#E5484D",
}
POSTER = {"indigo": "#5B57D9", "coral": "#F2685B", "green": "#1FA463", "black": "#141416"}
APP_COLORS = ["#F5B83D", "#34C77B", "#3D8BFD", "#36B5D9", "#5B57D9", "#F2685B"]
SPEAKER_COLORS = ["#5B57D9", "#F2685B", "#1FA463", "#F5B83D", "#3D8BFD", "#36B5D9"]
HEAT_LIGHT = ["#EEEEF3", "#D6D4FB", "#ABA7F5", "#7C77EB", "#5B57D9"]
HEAT_DARK = ["#1E1E22", "#2E2B5C", "#433E9A", "#625CD6", "#8E8BF5"]
CAPSULE_BG = "#141416"

R_CONTROL, R_CARD, R_TILE = 6, 8, 8
FONT = "Inter"  # bundled (scribe/data/fonts/*.ttf, SIL OFL); Segoe UI Variable / Segoe UI if it can't load
FONT_STACK = '"Inter", "Segoe UI Variable Text", "Segoe UI", sans-serif'
NUMBER_FONTS = ["Inter Display", "Inter", "Segoe UI Variable Display", "Segoe UI", "Arial"]  # heavy, tight tracking


@dataclass
class Theme:
    dark: bool
    c: dict

    def __getitem__(self, k: str) -> str:
        return self.c[k]

    @property
    def heat(self) -> list[str]:
        return HEAT_DARK if self.dark else HEAT_LIGHT


T = Theme(False, dict(LIGHT))


def set_dark(dark: bool) -> None:
    T.dark = dark
    T.c = dict(DARK if dark else LIGHT)


def system_prefers_dark() -> bool:
    try:
        import winreg

        with winreg.OpenKey(winreg.HKEY_CURRENT_USER,
                            r"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize") as k:
            return winreg.QueryValueEx(k, "AppsUseLightTheme")[0] == 0
    except Exception:  # noqa: BLE001
        return False


def stylesheet() -> str:
    c = T.c
    return f"""
* {{ font-family: {FONT_STACK}; font-size: 14px; color: {c['text']}; }}
QMainWindow, QWidget#Page, QWidget#Content, QScrollArea, QScrollArea > QWidget > QWidget {{ background: {c['canvas']}; }}
QWidget#Rail {{ background: {c['rail']}; border-right: 1px solid {c['line']}; }}
QWidget#TopBar {{ background: {c['canvas']}; border-bottom: 1px solid {c['line']}; }}
QWidget#SideList {{ background: {c['rail']}; border-right: 1px solid {c['line']}; }}
QFrame#Card {{ background: {c['surface']}; border: 1px solid {c['line']}; border-radius: {R_CARD}px; }}
QFrame#Row {{ background: transparent; border: none; border-bottom: 1px solid {c['line']}; }}
QFrame#Notice {{ background: {c['surface']}; border: 1px solid {c['line']}; border-radius: {R_CARD}px; }}
QLabel {{ background: transparent; }}
QLabel#PageTitle {{ font-size: 24px; font-weight: 600; }}
QLabel#TopTitle {{ font-size: 17px; font-weight: 600; }}
QLabel#CardTitle {{ font-size: 16px; font-weight: 600; }}
QLabel#SheetTitle {{ font-size: 17px; font-weight: 600; }}
QLabel#Headline {{ font-size: 14px; font-weight: 500; }}
QLabel#Reading {{ font-size: 15px; }}
QLabel#Secondary {{ font-size: 13px; color: {c['text2']}; }}
QLabel#Meta {{ font-size: 13px; color: {c['text3']}; }}
QLabel#Section {{ font-size: 14px; font-weight: 500; color: {c['text2']}; padding-bottom: 8px;
                  border-bottom: 1px solid {c['line']}; }}
QLabel#Chip {{ font-size: 13px; color: {c['text']}; background: {c['well']}; border: 1px solid {c['line']};
               border-radius: {R_CONTROL}px; padding: 4px 10px; }}
QLabel#Kbd {{ font-size: 13px; font-weight: 600; color: {c['text']}; background: {c['surface']}; border: 1px solid {c['line2']};
               border-bottom: 2px solid {c['line2']}; border-radius: {R_CONTROL}px; padding: 4px 10px; }}
QLabel#SearchHint {{ font-size: 11px; color: {c['text3']}; border: 1px solid {c['line2']}; border-radius: 4px; padding: 0px 4px; }}
QLineEdit, QPlainTextEdit, QTextEdit, QComboBox, QSpinBox {{
    background: {c['well']}; border: 1px solid {c['line2']}; border-radius: {R_CONTROL}px; padding: 5px 8px;
    selection-background-color: {c['accent']}; selection-color: #FFFFFF; }}
QLineEdit:focus, QPlainTextEdit:focus, QComboBox:focus {{ border: 1px solid {c['accent']}; }}
QComboBox::drop-down {{ border: none; width: 22px; }}
QComboBox QAbstractItemView {{ background: {c['raised']}; border: 1px solid {c['line2']};
    selection-background-color: {c['selected']}; selection-color: {c['text']}; }}
QPushButton {{ background: {c['surface']}; border: 1px solid {c['line2']}; border-radius: {R_CONTROL}px;
    padding: 5px 12px; }}
QPushButton:hover {{ background: {c['hover']}; }}
QPushButton:pressed {{ background: {c['selected']}; }}
QPushButton:disabled {{ color: {c['text3']}; }}
QPushButton#Primary {{ background: {c['primary']}; color: {c['onPrimary']}; border: 1px solid {c['primary']}; font-weight: 600; }}
QPushButton#Record {{ background: {c['primary']}; color: {c['onPrimary']}; border: none; border-radius: {R_CONTROL}px;
    padding: 4px 14px 4px 10px; font-size: 14px; font-weight: 600; }}
QPushButton#LinkRow {{ background: {c['surface']}; border: 1px solid {c['line']}; border-radius: {R_CARD}px; text-align: left; }}
QPushButton#LinkRow:hover {{ background: {c['hover']}; }}
QPushButton#UpdatePill {{ background: {c['surface']}; color: {c['accent']}; border: 1px solid {c['accent']};
    border-radius: {R_CONTROL}px; padding: 4px 12px; font-weight: 600; }}
QPushButton#UpdatePill:hover {{ background: {c['hover']}; }}
QPushButton#StyleCard {{ background: {c['surface']}; border: 1px solid {c['line2']}; border-radius: {R_CARD}px; text-align: left; }}
QPushButton#StyleCard:hover {{ background: {c['hover']}; }}
QPushButton#StyleCard:checked {{ border: 2px solid {c['text']}; }}
QLabel#Quote {{ font-size: 14px; color: {c['text2']}; border-left: 2px solid {c['line2']}; padding: 2px 0 2px 12px; }}
QPushButton#Link {{ background: transparent; border: none; color: {c['accent']}; padding: 0; }}
QPushButton#Flat {{ background: transparent; border: none; color: {c['text2']}; padding: 3px 6px; }}
QPushButton#Flat:hover {{ background: {c['hover']}; color: {c['text']}; }}
QPushButton#ChipButton {{ font-size: 13px; color: {c['text']}; background: {c['surface']};
    border: 1px solid {c['line2']}; border-radius: {R_CONTROL}px; padding: 5px 12px; }}
QPushButton#ChipButton:hover {{ background: {c['hover']}; }}
QPushButton#ChipButton:checked {{ background: {c['primary']}; color: {c['onPrimary']}; border-color: {c['primary']}; }}
QToolButton#RailButton {{ background: transparent; border: none; border-radius: 8px; }}
QToolButton#RailButton:hover {{ background: {c['hover']}; }}
QToolButton#RailButton:checked {{ background: {c['selected']}; }}
QListWidget {{ background: transparent; border: none; outline: none; }}
QListWidget::item {{ border-radius: {R_CONTROL}px; padding: 7px 8px; color: {c['text']}; }}
QListWidget::item:hover {{ background: {c['hover']}; }}
QListWidget::item:selected {{ background: {c['selected']}; color: {c['text']}; }}
QCheckBox {{ spacing: 8px; }}
QCheckBox::indicator, QRadioButton::indicator {{ width: 16px; height: 16px; }}
QCheckBox::indicator {{ border: 1px solid {c['line2']}; border-radius: 4px; background: {c['well']}; }}
QCheckBox::indicator:checked {{ background: {c['accent']}; border-color: {c['accent']}; image: none; }}
QRadioButton::indicator {{ border: 1px solid {c['line2']}; border-radius: 8px; background: {c['well']}; }}
QRadioButton::indicator:checked {{ background: {c['accent']}; border: 1px solid {c['accent']}; }}
QProgressBar {{ background: {c['well']}; border: 1px solid {c['line']}; border-radius: 4px; height: 8px;
    text-align: center; color: transparent; }}
QProgressBar::chunk {{ background: {c['accent']}; border-radius: 3px; }}
QScrollBar:vertical {{ background: transparent; width: 10px; margin: 2px; }}
QScrollBar::handle:vertical {{ background: {c['line2']}; border-radius: 3px; min-height: 30px; }}
QScrollBar::add-line, QScrollBar::sub-line {{ height: 0; }}
QScrollBar::add-page, QScrollBar::sub-page {{ background: transparent; }}
QToolTip {{ background: {c['raised']}; color: {c['text']}; border: 1px solid {c['line2']}; padding: 4px; }}
QMenu {{ background: {c['raised']}; border: 1px solid {c['line2']}; padding: 4px; }}
QMenu::item {{ padding: 5px 18px; border-radius: 4px; }}
QMenu::item:selected {{ background: {c['selected']}; }}
QDialog {{ background: {c['canvas']}; }}
"""
