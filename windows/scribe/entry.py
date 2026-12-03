"""Lightweight launcher for the GUI and bounded diagnostics."""

from __future__ import annotations

import argparse
import faulthandler
import math
import os
import sys

from . import packaged


def _watchdog_limit(argv: list[str]) -> tuple[float, str] | None:
    if "--privcheck" in argv:
        return 35.0, "privcheck-hang.txt"
    if "--smoke" in argv:
        parser = argparse.ArgumentParser(add_help=False, allow_abbrev=False)
        parser.add_argument("--seconds", type=float, default=120.0)
        args, _ = parser.parse_known_args(argv)
        seconds = args.seconds if math.isfinite(args.seconds) else 120.0
        return min(230.0, max(15.0, seconds + 25.0)), "hang.txt"
    if "--screenshots" in argv:
        return 200.0, "hang.txt"
    return None


def main(argv: list[str] | None = None) -> int:
    argv = list(sys.argv[1:] if argv is None else argv)
    if argv and argv[0] == packaged.STARTUP_WORKER_ARG:
        return packaged.startup_worker(argv[1], argv[2]) if len(argv) == 3 else 2

    budget = _watchdog_limit(argv)
    if budget is None:
        from .app import main as app_main

        return app_main(argv)

    # The native faulthandler watchdog does not need the GUI loop or Python's GIL.
    # Arm it before importing the app, before Qt, and leave it armed through teardown.
    seconds, filename = budget
    # A windowed PyInstaller executable may not have a usable stderr descriptor.
    with open(os.devnull, "w", encoding="utf-8") as fallback:
        faulthandler.dump_traceback_later(seconds, exit=True, file=fallback)
        report = None
        try:
            try:
                from .config import app_dir

                report = (app_dir() / filename).open("w", encoding="utf-8")
            except OSError:
                pass
            if report is not None:
                faulthandler.dump_traceback_later(seconds, exit=True, file=report)
            from .app import main as app_main

            return app_main(argv)
        finally:
            faulthandler.cancel_dump_traceback_later()
            if report is not None:
                report.close()
