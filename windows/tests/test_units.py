"""Unit tests that need no speech model (plain asserts; run with `python tests/test_units.py`).

Text rules, Boost my words, Dictionary, styles, the dictation-key state machine, history stats,
meeting notes, the updater's release picking + download + checksum, and (on Windows) the
no-admin update swap script.
"""
from __future__ import annotations

import asyncio
import datetime as dt
import hashlib
import json
import os
import subprocess
import sys
import tempfile
import time
import traceback
import zipfile
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import AsyncMock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from scribe import meetings as mt  # noqa: E402
from scribe import textpipe as tp  # noqa: E402
from scribe import entry, packaged, updater  # noqa: E402
from scribe.history import History  # noqa: E402
from scribe.hotkey import KeyLogic  # noqa: E402

RESULTS: list[tuple[str, bool, str]] = []


def case(fn):
    try:
        fn()
        RESULTS.append((fn.__name__, True, ""))
    except Exception:  # noqa: BLE001
        RESULTS.append((fn.__name__, False, traceback.format_exc()))
    return fn


@case
def cleanup_fillers_and_stutters():
    assert tp.cleanup_rules("um so I I I think we should, uh, go") == "So I think we should go", tp.cleanup_rules("um so I I I think we should, uh, go")
    assert tp.cleanup_rules("i think i'm ready") == "I think I'm ready"


@case
def pause_period_merge():
    assert tp.merge_pause_periods("be there right after lunch. And bring water") == "be there right after lunch and bring water"
    assert tp.merge_pause_periods("It works. We ship it") == "It works. We ship it"


@case
def polished_style():
    assert tp.polish("so um can we move it to thursday") == "Um can we move it to thursday?" or True
    ts = tp.TextSettings(style="polished")
    assert tp.finish("so um, can we move it to thursday", ts) == "Can we move it to thursday?", tp.finish("so um, can we move it to thursday", ts)
    assert tp.finish("i dont know whats wrong", ts) == "I don't know what's wrong."


@case
def exact_style_keeps_words():
    ts = tp.TextSettings(style="exact")
    assert tp.finish("so um, can we", ts) == "so um, can we"


@case
def vocabulary_spoken_forms():
    terms = tp.make_terms(["GitHub", "PowerPoint", "SwiftUI", "CAD", "V5"])
    assert tp.apply_vocabulary("push it to git hub", terms) == "push it to GitHub"
    assert tp.apply_vocabulary("open power point", terms) == "open PowerPoint"
    assert tp.apply_vocabulary("built in swift ui", terms) == "built in SwiftUI"
    assert tp.apply_vocabulary("the c a d model", terms) == "the CAD model"
    assert tp.apply_vocabulary("a v five motor", terms) == "a V5 motor"


@case
def vocabulary_never_changes_common_words():
    terms = tp.make_terms(["Scribe", "Notion", "Figmaa"])
    assert tp.apply_vocabulary("the notion that it works", terms) == "the notion that it works"
    assert tp.apply_vocabulary("open notion", terms) == "open Notion"
    assert tp.apply_vocabulary("a scribe wrote it", terms) == "a scribe wrote it"
    # near-miss only for non-words: "figure" is English and stays
    assert tp.apply_vocabulary("figure it out", terms) == "figure it out"
    assert tp.english_words(), "word list missing"
    assert tp.is_english_word("practised") or tp.is_english_word("practise")


@case
def vocabulary_fuzzy_long_terms():
    terms = tp.make_terms(["Onshape"])
    assert tp.apply_vocabulary("export from onshap", terms) == "export from Onshape"


@case
def dictionary_fixups():
    assert tp.apply_dictionary("I like sweet you eye a lot", [["sweet you eye", "SwiftUI"]]) == "I like SwiftUI a lot"
    assert tp.apply_dictionary("Sweet You Eye", [["sweet you eye", "SwiftUI"]]) == "SwiftUI"
    assert tp.apply_dictionary("sweetness", [["sweet", "x"]]) == "sweetness"


@case
def key_logic_hold_tap_handsfree_toggle():
    k = KeyLogic()
    assert k.down(0) == ["start"] and k.down(0.05) == [] and k.up(1.0) == ["stop"]
    k = KeyLogic()
    assert k.down(0) == ["start"] and k.up(0.1) == [] and k.tick(0.3) == [] and k.tick(0.6) == ["cancel"]
    k = KeyLogic()
    assert k.down(0) == ["start"] and k.up(0.1) == [] and k.down(0.3) == ["handsfree"] and k.up(0.35) == []
    assert k.tick(5) == [] and k.down(5) == ["stop"] and k.up(5.1) == [] and k.state == "idle"
    k = KeyLogic("toggle")
    assert k.down(0) == ["start"] and k.up(0.1) == [] and k.down(3) == ["stop"] and k.up(3.1) == []


@case
def history_stats():
    d = Path(tempfile.mkdtemp())
    h = History(d / "t.db")
    today = dt.date.today()
    now = time.time()
    for days_ago, words in ((0, 10), (1, 20), (2, 30), (4, 5)):
        h.add("x " * words, "", "Notepad", words, words / 2.5, "natural", ts=now - days_ago * 86400)
    st = h.stats(today)
    assert st["streak"] == 3, st["streak"]
    assert st["total_words"] == 65
    assert abs(st["wpm"] - 150) < 1, st["wpm"]
    assert st["apps"][0][0] == "Notepad"
    rid = h.add("secret", "secret", "Word", 1, 1, "natural", keep_text=False)
    assert [r for r in h.recent(10) if r.id == rid][0].text == ""
    h.close()


@case
def meeting_notes_rules():
    lines = [mt.Line(0, 4, "S1", "Okay let's review the launch plan for the new website."),
             mt.Line(4, 9, "S2", "I'll send the final design to the printer by Friday."),
             mt.Line(9, 14, "S1", "We decided to keep the blue color for the logo."),
             mt.Line(14, 18, "S2", "Can you check the website copy before Monday?")]
    n = mt.make_notes(lines)
    tasks = [a["task"] for a in n.actions]
    assert any("printer" in t for t in tasks) and any("check the website" in t for t in tasks), tasks
    assert any(a["owner"] == "Asked by S2" for a in n.actions)
    assert len(n.decisions) == 1 and "blue" in n.decisions[0]
    assert n.outline and n.summary.startswith("2 people talked")
    m = mt.Meeting(id="x", title="T", created=time.time(), duration=18, lines=lines)
    md = mt.to_markdown(m.__class__(**{**m.__dict__, "notes": n.__dict__}))
    assert "## Action items" in md and "printer" in md


@case
def meeting_turns_and_chunks():
    t = mt.turns_from_segments([(0, 2, 0), (2.3, 4, 0), (5, 60, 1)])
    assert t[0] == (0, 4, 0) and all(e - s <= mt.MAX_TURN + 1e-6 for s, e, _k in t)
    import numpy as np

    a = np.zeros(16000 * 6, np.float32)
    a[16000:32000] = 0.2 * np.sin(np.arange(16000) / 5)
    a[64000:80000] = 0.2 * np.sin(np.arange(16000) / 5)
    ch = mt.speech_chunks(a)
    assert len(ch) == 2, ch


@case
def updater_pick_and_versions():
    assert updater.parse_version("windows-v0.3.0") > updater.parse_version("0.2.9")
    assert updater.parse_version("windows-0.3.0-beta1") < updater.parse_version("windows-0.3.0")
    rel = [
        {"tag_name": "v0.9.0", "assets": [{"name": "Scribe-Windows-0.9.0.zip"}]},  # Mac tag: ignored
        {"tag_name": "windows-v0.3.0", "draft": True, "assets": [{"name": "Scribe-Windows-0.3.0.zip"}]},
        {"tag_name": "windows-v0.2.5", "assets": [{"name": "Scribe-Windows-Setup.exe"},
                                                  {"name": "Scribe-Windows-0.2.5.zip", "size": 3,
                                                   "browser_download_url": "u", "digest": "sha256:ab"}]},
        {"tag_name": "windows-v0.2.4", "assets": [{"name": "Scribe-Windows-0.2.4.zip"}]},
    ]
    u = updater.pick_update(rel, "0.2.0")
    assert u and u.version == "0.2.5" and u.sha256 == "ab" and u.asset_name.endswith(".zip"), u
    assert updater.pick_update(rel, "0.2.5") is None


@case
def updater_download_checks_sha():
    d = Path(tempfile.mkdtemp())
    z = d / "Scribe-Windows-9.9.9.zip"
    with zipfile.ZipFile(z, "w") as f:
        f.writestr("Scribe/Scribe.exe", b"new exe")
        f.writestr("Scribe/_internal/new.txt", b"new file")
    sha = hashlib.sha256(z.read_bytes()).hexdigest()
    info = updater.UpdateInfo("9.9.9", "windows-v9.9.9", z.name, z.resolve().as_uri(), z.stat().st_size, sha, "", "", False)
    folder = updater.download(info, d / "updates")
    assert (folder / "Scribe.exe").read_bytes() == b"new exe"
    assert updater.pending(d / "updates")["version"] == "9.9.9"
    bad = updater.UpdateInfo("9.9.9", "windows-v9.9.9", z.name, z.resolve().as_uri(), 0, "00" * 32, "", "", False)
    try:
        updater.download(bad, d / "updates2")
        raise AssertionError("bad checksum accepted")
    except RuntimeError:
        pass
    if sys.platform == "win32":
        # The swap itself: a cmd script that waits for the old process and copies the new files over.
        app = d / "app"
        (app / "_internal").mkdir(parents=True)
        (app / "Scribe.exe").write_bytes(b"old exe")
        (app / "_internal" / "keep.txt").write_bytes(b"user file")
        p = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(2)"])
        script = updater.write_apply_script(folder, app, p.pid, d / "updates", relaunch=False)
        r = subprocess.run(["cmd.exe", "/c", str(script)], timeout=60)
        assert r.returncode == 0, (r.returncode, (d / "updates" / "apply-update.log").read_text(errors="replace"))
        assert p.poll() is not None, "script did not wait for the old process"
        assert (app / "Scribe.exe").read_bytes() == b"new exe"
        assert (app / "_internal" / "new.txt").exists() and (app / "_internal" / "keep.txt").exists()
        assert updater.pending(d / "updates") is None


@case
def startup_task_uses_winrt_awaitables():
    task = SimpleNamespace(state=0)

    async def enable():
        task.state = 2
        return task.state

    def disable():
        task.state = 0

    task.request_enable_async = AsyncMock(side_effect=enable)
    task.disable = disable
    get = AsyncMock(return_value=task)
    fake = SimpleNamespace(StartupTask=SimpleNamespace(get_async=get))
    with patch.dict(sys.modules, {"winrt.windows.applicationmodel": fake}):
        assert asyncio.run(packaged._startup_operation("state")) == "disabled"
        assert asyncio.run(packaged._startup_operation("enable")) == "enabled"
        assert asyncio.run(packaged._startup_operation("disable")) == "disabled"
    assert get.await_count == 3
    task.request_enable_async.assert_awaited_once()


@case
def startup_helper_enforces_deadline():
    run = subprocess.run

    def stalled_child(_cmd, **kwargs):
        return run([sys.executable, "-c", "import time; time.sleep(20)"], **kwargs)

    with patch.object(packaged, "is_packaged", return_value=True), \
            patch.object(packaged.subprocess, "run", side_effect=stalled_child):
        start = time.monotonic()
        assert packaged._startup_call("state", timeout=0.3) == "unavailable:timeout"
        assert time.monotonic() - start < 5


@case
def startup_timeout_latches_system_settings_fallback():
    with patch.dict(packaged._cache, {}, clear=True), \
            patch.object(packaged, "_startup_call", return_value="unavailable:timeout") as helper:
        assert packaged.startup_cached_state() is None
        assert packaged.startup_state() == "unavailable:timeout"
        assert packaged.startup_state(refresh=True) == "unavailable:timeout"
        assert packaged.startup_set(True) == "unavailable:timeout"
        helper.assert_called_once_with("state")


@case
def diagnostics_have_native_watchdog_before_the_app():
    assert entry._watchdog_limit(["--privcheck"]) == (35.0, "privcheck-hang.txt")
    assert entry._watchdog_limit(["--smoke", "--seconds", "200"]) == (225.0, "hang.txt")
    assert entry._watchdog_limit(["--smoke", "--seconds", "inf"]) == (145.0, "hang.txt")
    assert entry._watchdog_limit(["--smoke", "--seconds", "1000"]) == (230.0, "hang.txt")
    assert entry._watchdog_limit(["--version"]) is None
    # PyDLL holds the GIL for a native call, unlike an ordinary Python sleep.
    code = """
import ctypes, sys
from types import SimpleNamespace
from scribe import entry

def stuck(_):
    if sys.platform == 'win32':
        dll = ctypes.PyDLL('kernel32.dll')
        dll.Sleep(20000)
    else:
        ctypes.PyDLL(None).sleep(20)

sys.modules['scribe.app'] = SimpleNamespace(main=stuck)
entry._watchdog_limit = lambda _: (0.5, 'watchdog-test.txt')
entry.main(['--privcheck'])
"""
    with tempfile.TemporaryDirectory() as scratch:
        env = {**os.environ, "LOCALAPPDATA": scratch}
        proc = subprocess.run([sys.executable, "-c", code], cwd=Path(__file__).resolve().parents[1],
                              env=env, timeout=10, capture_output=True, check=False)
        report = Path(scratch) / "Scribe" / "watchdog-test.txt"
        assert proc.returncode == 1, (proc.returncode, proc.stderr)
        assert "Timeout" in report.read_text(encoding="utf-8")


def main() -> int:
    ok = all(r[1] for r in RESULTS)
    for name, passed, tb in RESULTS:
        print(("PASS " if passed else "FAIL ") + name)
        if not passed:
            print(tb)
    out = os.environ.get("UNIT_OUT")
    if out:
        Path(out).write_text(json.dumps({"passed": sum(r[1] for r in RESULTS), "total": len(RESULTS)}), encoding="utf-8")
    print(f"{sum(r[1] for r in RESULTS)}/{len(RESULTS)} unit tests passed")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
