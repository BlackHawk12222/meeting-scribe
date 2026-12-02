"""Dictation key: a low-level keyboard hook (pynput, user mode, no admin) that sees one key.

Modes
    hold    hold the key, speak, let go (default). Double-tap = hands-free: recording keeps going
            until you press the key once more.
    toggle  press once to start, again to stop.

The key itself is swallowed so other apps never see it. That matters for Alt: if the focused app
saw Alt pressed and released alone, it would open its menu bar and our Ctrl+V would land there.

AltGr: on layouts with AltGr (German, French, Polish, ...) Windows sends a fake Left Ctrl just
before Right Alt (scan code 0x21D). When Right Alt is the dictation key we swallow that fake
Ctrl too, so the app doesn't see a stray Ctrl press. Settings warns that AltGr characters can't be
typed with Right Alt while Scribe uses it.
"""

from __future__ import annotations

import logging
import time
from typing import Callable

log = logging.getLogger("scribe")

WM_KEYDOWN, WM_KEYUP, WM_SYSKEYDOWN, WM_SYSKEYUP = 0x100, 0x101, 0x104, 0x105
LLKHF_INJECTED = 0x10
VK_LCONTROL, VK_RMENU = 0xA2, 0xA5
ALTGR_FAKE_CTRL_SCAN = 0x21D

TAP_MAX = 0.28  # a press shorter than this is a tap
DOUBLE_TAP_GAP = 0.40  # second tap within this many seconds = hands-free


class KeyLogic:
    """Pure state machine (unit-tested). feed() returns events: start / stop / cancel / handsfree."""

    def __init__(self, mode: str = "hold"):
        self.mode = mode
        self.state = "idle"
        self.t_down = 0.0
        self.t_tap = 0.0

    def reset(self):
        self.state = "idle"

    def down(self, t: float) -> list[str]:
        if self.mode == "toggle":
            if self.state == "idle":
                self.state = "on"
                return ["start"]
            if self.state == "on":
                self.state = "wait_up"
                return ["stop"]
            return []
        if self.state == "idle":
            self.state, self.t_down = "holding", t
            return ["start"]
        if self.state == "tapped":
            if t - self.t_tap <= DOUBLE_TAP_GAP:
                self.state = "hf_down"
                return ["handsfree"]
            # too late: the first tap was a cancel; this is a new hold
            self.state, self.t_down = "holding", t
            return ["cancel", "start"]
        if self.state == "handsfree":
            self.state = "wait_up"
            return ["stop"]
        return []  # auto-repeat while held

    def up(self, t: float) -> list[str]:
        if self.mode == "toggle":
            if self.state == "wait_up":
                self.state = "idle"
            return []
        if self.state == "holding":
            if t - self.t_down < TAP_MAX:
                self.state, self.t_tap = "tapped", t
                return []
            self.state = "idle"
            return ["stop"]
        if self.state == "hf_down":
            self.state = "handsfree"
            return []
        if self.state == "wait_up":
            self.state = "idle"
        return []

    def tick(self, t: float) -> list[str]:
        """Call regularly: a single tap with no second tap is cancelled."""
        if self.state == "tapped" and t - self.t_tap > DOUBLE_TAP_GAP:
            self.state = "idle"
            return ["cancel"]
        return []


class DictationKey:
    def __init__(self, vk: int, mode: str, on_event: Callable[[str], None], accept_injected: bool = False):
        self.vk = vk
        self.logic = KeyLogic(mode)
        self._on_event = on_event
        self._listener = None
        self._accept_injected = accept_injected
        self.saw_altgr = False

    def start(self) -> None:
        from pynput import keyboard

        self._listener = keyboard.Listener(win32_event_filter=self._filter)
        self._listener.daemon = True
        self._listener.start()
        log.info("Hotkey hook started (vk=0x%02X, mode=%s)", self.vk, self.logic.mode)

    def stop(self) -> None:
        if self._listener is not None:
            self._listener.stop()

    def configure(self, vk: int, mode: str) -> None:
        self.vk = vk
        self.logic = KeyLogic(mode)

    def tick(self) -> None:
        for ev in self.logic.tick(time.monotonic()):
            self._emit(ev)

    def _emit(self, ev: str) -> None:
        try:
            self._on_event(ev)
        except Exception:  # noqa: BLE001
            log.exception("hotkey callback failed")

    def _filter(self, msg, data) -> bool:
        # Runs on the hook thread for every key on the system: keep it tiny.
        injected = bool(data.flags & LLKHF_INJECTED)
        if self.vk == VK_RMENU and data.vkCode == VK_LCONTROL and data.scanCode == ALTGR_FAKE_CTRL_SCAN:
            self.saw_altgr = True
            self._listener.suppress_event()
            return False
        if data.vkCode != self.vk or (injected and not self._accept_injected):
            return True
        now = time.monotonic()
        if msg in (WM_KEYDOWN, WM_SYSKEYDOWN):
            events = self.logic.down(now)
        elif msg in (WM_KEYUP, WM_SYSKEYUP):
            events = self.logic.up(now)
        else:
            events = []
        for ev in events:
            self._emit(ev)
        self._listener.suppress_event()  # raises inside pynput; the key never reaches other apps
        return False
