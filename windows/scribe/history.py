"""Dictation history and stats (SQLite in %LOCALAPPDATA%\\Scribe\\scribe.db).

Every number shown in the app comes from this table:
    words this week  = sum of words in the current calendar week (Monday first)
    streak           = days in a row with a dictation, ending today (or yesterday until today has one)
    words per minute = words / minutes of speech over the last 30 days
    "about N x typing" compares with an assumed 40 wpm typist
When "Keep dictation text" is off, a row keeps only the counts (no text).
"""

from __future__ import annotations

import datetime as dt
import sqlite3
import threading
import time
from dataclasses import dataclass
from pathlib import Path

TYPING_WPM = 40.0

SCHEMA = """
CREATE TABLE IF NOT EXISTS dictations (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    ts REAL NOT NULL,
    text TEXT NOT NULL DEFAULT '',
    raw TEXT NOT NULL DEFAULT '',
    app TEXT NOT NULL DEFAULT '',
    words INTEGER NOT NULL DEFAULT 0,
    seconds REAL NOT NULL DEFAULT 0,
    style TEXT NOT NULL DEFAULT ''
);
CREATE INDEX IF NOT EXISTS dictations_ts ON dictations(ts);
"""


@dataclass
class Dictation:
    id: int
    ts: float
    text: str
    raw: str
    app: str
    words: int
    seconds: float
    style: str

    @property
    def when(self) -> dt.datetime:
        return dt.datetime.fromtimestamp(self.ts)


class History:
    def __init__(self, path: Path):
        self.path = Path(path)
        self._lock = threading.Lock()
        self._db = sqlite3.connect(str(self.path), check_same_thread=False)
        self._db.executescript(SCHEMA)
        self._db.commit()

    def close(self):
        with self._lock:
            self._db.close()

    # ---- writing --------------------------------------------------------------------------

    def add(self, text: str, raw: str, app: str, words: int, seconds: float, style: str,
            keep_text: bool = True, ts: float | None = None) -> int:
        with self._lock:
            cur = self._db.execute(
                "INSERT INTO dictations (ts, text, raw, app, words, seconds, style) VALUES (?,?,?,?,?,?,?)",
                (ts or time.time(), text if keep_text else "", raw if keep_text else "", app or "",
                 int(words), float(seconds), style),
            )
            self._db.commit()
            return int(cur.lastrowid)

    def update_text(self, row_id: int, text: str) -> None:
        from .textpipe import word_count

        with self._lock:
            self._db.execute("UPDATE dictations SET text=?, words=? WHERE id=?", (text, word_count(text), row_id))
            self._db.commit()

    def delete(self, row_id: int) -> None:
        with self._lock:
            self._db.execute("DELETE FROM dictations WHERE id=?", (row_id,))
            self._db.commit()

    def delete_all(self) -> None:
        with self._lock:
            self._db.execute("DELETE FROM dictations")
            self._db.commit()

    # ---- reading --------------------------------------------------------------------------

    def _rows(self, sql: str, args=()) -> list[Dictation]:
        with self._lock:
            rows = self._db.execute(sql, args).fetchall()
        return [Dictation(*r) for r in rows]

    def recent(self, limit: int = 200, app: str | None = None, query: str | None = None) -> list[Dictation]:
        sql = "SELECT id, ts, text, raw, app, words, seconds, style FROM dictations WHERE 1=1"
        args: list = []
        if app:
            sql += " AND app=?"
            args.append(app)
        if query:
            sql += " AND text LIKE ?"
            args.append(f"%{query}%")
        sql += " ORDER BY ts DESC LIMIT ?"
        args.append(limit)
        return self._rows(sql, args)

    def count(self) -> int:
        with self._lock:
            return int(self._db.execute("SELECT COUNT(*) FROM dictations").fetchone()[0])

    def daily_words(self, since: dt.date) -> dict[dt.date, int]:
        t0 = time.mktime(since.timetuple())
        with self._lock:
            rows = self._db.execute("SELECT ts, words FROM dictations WHERE ts >= ?", (t0,)).fetchall()
        out: dict[dt.date, int] = {}
        for ts, w in rows:
            d = dt.date.fromtimestamp(ts)
            out[d] = out.get(d, 0) + int(w)
        return out

    def stats(self, today: dt.date | None = None) -> dict:
        today = today or dt.date.today()
        with self._lock:
            rows = self._db.execute("SELECT ts, words, seconds, app FROM dictations").fetchall()
        days: dict[dt.date, int] = {}
        apps: dict[str, int] = {}
        total_words = 0
        w30 = s30 = 0.0
        cutoff30 = time.mktime((today - dt.timedelta(days=29)).timetuple())
        for ts, w, sec, app in rows:
            d = dt.date.fromtimestamp(ts)
            days[d] = days.get(d, 0) + int(w)
            apps[app or "Other"] = apps.get(app or "Other", 0) + int(w)
            total_words += int(w)
            if ts >= cutoff30:
                w30 += w
                s30 += sec
        week_start = today - dt.timedelta(days=today.weekday())
        week = [days.get(week_start + dt.timedelta(days=i), 0) for i in range(7)]
        last7 = [(today - dt.timedelta(days=6 - i), days.get(today - dt.timedelta(days=6 - i), 0)) for i in range(7)]
        # streak
        streak = 0
        d = today if days.get(today) else today - dt.timedelta(days=1)
        while days.get(d):
            streak += 1
            d -= dt.timedelta(days=1)
        wpm = (w30 / (s30 / 60.0)) if s30 >= 5 else 0.0
        heat_start = week_start - dt.timedelta(weeks=25)
        heat = [[days.get(heat_start + dt.timedelta(weeks=c, days=r), 0) for r in range(7)] for c in range(26)]
        return {
            "words_this_week": sum(week),
            "week_days": week,
            "streak": streak,
            "last7": last7,
            "wpm": wpm,
            "x_typing": (wpm / TYPING_WPM) if wpm else 0.0,
            "total_words": total_words,
            "count": len(rows),
            "apps": sorted(apps.items(), key=lambda kv: -kv[1]),
            "heatmap": heat,
            "heat_start": heat_start,
            "today_words": days.get(today, 0),
        }
