"""Learned fix-ups (Mac 0.8.7 FixLearner + Learning "FixUps"), rules only, nothing retrains the model.

When you edit a dictation in History (or a meeting line), the old and new words are compared (a word diff):
  * the same wrong -> right fix seen twice becomes a Dictionary fix-up by itself;
  * a fix that would change an everyday English word is never learned by itself: Scribe asks you first
    ("approval"); the same for any fix you'd like learned at once;
  * removing a learned fix-up blocks that same fix from being learned again.
State lives in Settings.extra (config.json): fix_counts, fix_learned, fix_blocked.
"""

from __future__ import annotations

import difflib
import re
from dataclasses import dataclass

REPEATS_NEEDED = 2
_PUNCT = re.compile(r"^[^\w']+|[^\w']+$")


@dataclass(frozen=True)
class Hunk:
    old: str
    new: str


def words(s: str) -> list[str]:
    return [w for w in (_PUNCT.sub("", t) for t in (s or "").split()) if w]


def hunks(old: str, new: str) -> list[Hunk]:
    """Replaced runs of words (pure insertions/deletions and case/punctuation-only changes aren't fixes)."""
    a, b = words(old), words(new)
    out = []
    for tag, i1, i2, j1, j2 in difflib.SequenceMatcher(a=[w.lower() for w in a], b=[w.lower() for w in b],
                                                        autojunk=False).get_opcodes():
        if tag != "replace":
            continue
        f, t = " ".join(a[i1:i2]), " ".join(b[j1:j2])
        if f and t and f != t and (i2 - i1) <= 4 and (j2 - j1) <= 4:
            out.append(Hunk(f, t))
    return out


def key(h: Hunk) -> str:
    return h.old.lower() + "\u241f" + h.new


def changes_common_word(h: Hunk, english=None) -> bool:
    from .textpipe import english_words, is_english_word

    d = english if english is not None else english_words()
    return any(is_english_word(w, d) for w in h.old.split())


class FixLearner:
    def __init__(self, settings):
        self.s = settings
        ex = self.s.extra
        ex.setdefault("fix_counts", {})
        ex.setdefault("fix_learned", [])
        ex.setdefault("fix_blocked", [])

    @property
    def learned(self) -> list[list[str]]:
        return self.s.extra["fix_learned"]

    def observe(self, old: str, new: str, english=None) -> tuple[list[Hunk], list[Hunk]]:
        """Count the fixes in one edit. Returns (learned now, waiting for your approval)."""
        now, ask = [], []
        counts = self.s.extra["fix_counts"]
        for h in hunks(old, new):
            k = key(h)
            if k in self.s.extra["fix_blocked"] or self._has(h):
                continue
            counts[k] = counts.get(k, 0) + 1
            if changes_common_word(h, english):
                ask.append(h)
            elif counts[k] >= REPEATS_NEEDED:
                self.learn(h)
                now.append(h)
        return now, ask

    def _has(self, h: Hunk) -> bool:
        return any(p[0].lower() == h.old.lower() and p[1] == h.new for p in self.s.dictionary)

    def learn(self, h: Hunk) -> None:
        if not self._has(h):
            self.s.dictionary.append([h.old, h.new])
        if [h.old, h.new] not in self.learned:
            self.learned.append([h.old, h.new])
        self.s.extra["fix_counts"].pop(key(h), None)

    def forget(self, old: str, new: str) -> None:
        """Remove a learned fix-up and never learn it again."""
        self.s.dictionary[:] = [p for p in self.s.dictionary if not (p[0].lower() == old.lower() and p[1] == new)]
        self.learned[:] = [p for p in self.learned if p != [old, new]]
        k = key(Hunk(old, new))
        if k not in self.s.extra["fix_blocked"]:
            self.s.extra["fix_blocked"].append(k)
