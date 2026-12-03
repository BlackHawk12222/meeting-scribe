"""Settings and file locations.

Everything Scribe writes lives under %LOCALAPPDATA%\\Scribe (per user; never Program Files,
never HKLM):
    config.json   settings
    scribe.log    log file (the app has no console window)
    scribe.db     dictation history and stats
    models\\       downloaded speech model
    meetings\\     one folder per meeting
    updates\\      downloaded updates waiting for a restart
"""

from __future__ import annotations

import json
import logging
import os
import sys
from dataclasses import asdict, dataclass, field
from pathlib import Path

from .textpipe import DEFAULT_VOCABULARY

log = logging.getLogger("scribe")

# Hotkeys the user can choose. Value = Windows virtual-key code.
HOTKEYS: dict[str, int] = {
    "Right Alt": 0xA5,
    "Right Ctrl": 0xA3,
    "Right Shift": 0xA1,
    "Right Windows key": 0x5C,
    "Menu key": 0x5D,
    "Caps Lock": 0x14,
    "Scroll Lock": 0x91,
    "Pause": 0x13,
    "Insert": 0x2D,
    "F8": 0x77,
    "F9": 0x78,
    "F10": 0x79,
    "F13": 0x7C,
    "F14": 0x7D,
    "F15": 0x7E,
}
DEFAULT_HOTKEY = "Right Alt"


def app_dir() -> Path:
    base = os.environ.get("LOCALAPPDATA")
    if not base:  # not on Windows (development / CI on another OS)
        base = os.path.join(Path.home(), ".local", "share")
    p = Path(base) / "Scribe"
    p.mkdir(parents=True, exist_ok=True)
    return p


def models_dir() -> Path:
    p = app_dir() / "models"
    p.mkdir(parents=True, exist_ok=True)
    return p


def meetings_dir() -> Path:
    p = app_dir() / "meetings"
    p.mkdir(parents=True, exist_ok=True)
    return p


def updates_dir() -> Path:
    p = app_dir() / "updates"
    p.mkdir(parents=True, exist_ok=True)
    return p


def speaker_models_dir() -> Path:
    """Speaker models ship inside the app folder; a copy in %LOCALAPPDATA%\\Scribe\\models also works."""
    bundled = resource_path("speaker-models")
    return bundled if bundled.is_dir() else models_dir()


def resource_path(name: str) -> Path:
    """A file shipped with the app. Looks in: the PyInstaller/MSIX folder, the source tree (windows/),
    scribe/data, and <venv>/share/scribe-win (a pip install from source puts licenses/brand there)."""
    here = Path(__file__).resolve().parent
    bases = []
    if getattr(sys, "_MEIPASS", None):
        bases.append(Path(sys._MEIPASS))  # type: ignore[attr-defined]
    bases += [here.parent, here / "data", Path(sys.prefix) / "share" / "scribe-win"]
    for b in bases:
        if (b / name).exists():
            return b / name
    return bases[0] / name


def installed_from_source() -> bool:
    """Running from a pip install / source tree (python -m scribe_win), not the frozen exe or MSIX."""
    return not getattr(sys, "frozen", False)


THEMES = ("system", "light", "dark")
PASTE_METHODS = {"paste": "Paste (Ctrl+V), then put my clipboard back", "type": "Type it (for apps that block paste)"}


@dataclass
class Settings:
    hotkey: str = DEFAULT_HOTKEY
    hotkey_mode: str = "hold"  # hold (double-tap = hands-free) | toggle
    microphone: str = ""  # "" = Windows default
    paste_method: str = "paste"
    restore_clipboard: bool = True
    add_trailing_space: bool = True
    style: str = "natural"
    remove_fillers: bool = True
    vocabulary: list = field(default_factory=lambda: list(DEFAULT_VOCABULARY))
    dictionary: list = field(default_factory=list)  # [[from, to], ...]
    keep_history: bool = True
    start_at_login: bool = False
    theme: str = "system"
    meeting_system_audio: bool = True
    meeting_speaker_labels: bool = True
    meeting_keep_audio: bool = True
    meeting_words_first: str = "auto"  # "Catch more speech in noisy rooms": auto | on | off
    consent_hidden: bool = False
    check_updates: bool = True
    auto_install_updates: bool = True  # terminal install: install a found update by itself (never mid-recording)
    keep_listening_lid_closed: bool = True  # lid close = do nothing while Scribe runs (restored on quit)
    threads: int = 0  # 0 = automatic
    profile_name: str = ""  # Profile page; stored only in config.json on this PC
    member_since: float = 0.0
    extra: dict = field(default_factory=dict)

    @property
    def hotkey_vk(self) -> int:
        return HOTKEYS.get(self.hotkey, HOTKEYS[DEFAULT_HOTKEY])

    @property
    def num_threads(self) -> int:
        if self.threads > 0:
            return self.threads
        return max(1, min(4, (os.cpu_count() or 2) - 1 or 1))

    def text_settings(self):
        from .textpipe import TextSettings

        return TextSettings(self.style, self.remove_fillers, list(self.vocabulary), [list(p) for p in self.dictionary])

    @classmethod
    def load(cls) -> "Settings":
        path = app_dir() / "config.json"
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
        except FileNotFoundError:
            return cls()
        except Exception:  # noqa: BLE001
            log.exception("config.json unreadable, using defaults")
            return cls()
        s = cls()
        for k, v in data.items():
            if hasattr(s, k) and not isinstance(getattr(type(s), k, None), property):
                setattr(s, k, v)
        if s.hotkey not in HOTKEYS:
            s.hotkey = DEFAULT_HOTKEY
        if s.hotkey_mode not in ("hold", "toggle"):
            s.hotkey_mode = "hold"
        if s.style not in ("natural", "polished", "exact"):
            s.style = "natural"
        if s.theme not in THEMES:
            s.theme = "system"
        if s.meeting_words_first not in ("auto", "on", "off"):
            s.meeting_words_first = "auto"
        if s.paste_method not in PASTE_METHODS:
            s.paste_method = "paste"
        return s

    def save(self) -> None:
        path = app_dir() / "config.json"
        tmp = path.with_suffix(".tmp")
        tmp.write_text(json.dumps(asdict(self), indent=2), encoding="utf-8")
        tmp.replace(path)


def setup_logging() -> None:
    handlers: list[logging.Handler] = []
    try:
        log_path = app_dir() / "scribe.log"
        if log_path.exists() and log_path.stat().st_size > 5_000_000:
            log_path.replace(log_path.with_suffix(".old.log"))
        handlers.append(logging.FileHandler(log_path, encoding="utf-8"))
    except Exception:  # noqa: BLE001
        pass
    if sys.stderr is not None:  # windowed builds have no stderr
        handlers.append(logging.StreamHandler())
    logging.basicConfig(
        level=logging.INFO,
        format="%(asctime)s %(levelname)s %(threadName)s: %(message)s",
        handlers=handlers,
    )
