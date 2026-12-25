#!/usr/bin/env python3
"""Measure dictation speed on YOUR Mac, from the "TIMING dictation" lines in scribe.log.

  scripts/latency.py coach --app build/DD/Build/Products/Release/Scribe.app
      Tells you what to press and say, one try at a time, then prints the report. Relaunches
      Scribe itself for the cold tries. Options: --warm 20 --beat 20 --cold 20 --idle 20 (0 = skip).
  scripts/latency.py report [FILE ...] [--since 2026-12-23T10:00:00Z]
      P50/P95 of a saved run (build/latency/*.log) or of scribe.log.

Local only. The lines hold times and app ids, never audio or what you said.
"""
import argparse, os, re, subprocess, sys, time
from datetime import datetime, timezone

LOG = os.path.expanduser("~/Library/Logs/Scribe/scribe.log")
BUNDLE = "com.blackhawk12222.Scribe"
LINE = re.compile(r"^(\S+) TIMING dictation (\d+) ms \((.*)\) · (.+)$")
SHORT = ["Please move the meeting to Thursday afternoon.",
         "I will send you the draft before lunch.",
         "The blue folder is on the kitchen table.",
         "Can you check the numbers one more time?",
         "We should leave a little earlier tomorrow."]
LONG = ["I looked through the plan again last night, and I think we should order the parts first, "
        "then test everything together on Wednesday, so there is still time to fix what breaks.",
        "Thanks for the quick reply. The second option works better for me because the room is free "
        "all afternoon, and we can finish the poster there without packing everything up again."]


def parse(lines, since=""):
    rows = []
    for l in lines:
        m = LINE.match(l.rstrip("\n"))
        if not m or m[1] < since:
            continue
        r = dict(p.split("=", 1) for p in m[3].split(" ") if "=" in p)
        r["build"], r["raw"] = m[4], l.rstrip("\n")
        r["release_sent"] = m[2] if r.get("text_sent", "na") != "na" else "na"
        rows.append(r)
    return rows


def read_log(since):
    try:
        with open(LOG, encoding="utf-8", errors="replace") as f:
            return parse(f, since)
    except FileNotFoundError:
        return []


def nums(rows, key):
    return sorted(float(r[key]) for r in rows if r.get(key, "na") != "na")


def pct(v, p):
    """Linear interpolation between the two nearest tries."""
    k = (len(v) - 1) * p
    lo = int(k)
    hi = min(lo + 1, len(v) - 1)
    return v[lo] + (v[hi] - v[lo]) * (k - lo)


def cell(rows, key):
    v = nums(rows, key)
    if not v:
        return "-"
    note = "" if len(v) == len(rows) else f" (n={len(v)})"
    return f"{pct(v, .5):.0f} / {pct(v, .95):.0f}{note}"


def table(title, head, body):
    print(f"\n{title}")
    body = [head] + body
    w = [max(len(str(r[i])) for r in body) for i in range(len(head))]
    for i, r in enumerate(body):
        print("  " + "  ".join(str(c).ljust(w[j]) for j, c in enumerate(r)).rstrip())
        if i == 0:
            print("  " + "  ".join("-" * x for x in w))


def report(rows):
    if not rows:
        print("No 'TIMING dictation' lines found.")
        return
    print(f"\n{len(rows)} dictations, {', '.join(sorted({r['build'] for r in rows}))}")
    print("All times in ms, P50 / P95. With fewer than 20 tries P95 is little more than the slowest one.")
    kinds = [(n, [r for r in rows if r["kind"] == k]) for k, n in
             (("first", "first after launch"), ("idle", "after 80+ s idle"), ("mid", "20-80 s idle"), ("warm", "warm"))]
    kinds = [(n, g) for n, g in kinds if g]
    steps = [("press>first audio", "press_audio"), ("release>text", "release_text"), ("text>sent", "text_sent"),
             ("release>sent", "release_sent"), ("sent>inserted", "sent_inserted")]
    table("What you feel", ["", "n"] + [s for s, _ in steps],
          [[n, len(g)] + [cell(g, k) for _, k in steps] for n, g in kinds + [("all", rows)]])
    modes = [(m, [r for r in rows if r["tachys"] == m]) for m in ("hit", "miss", "full", "off")]
    table("Tachys (hit = early result reused; miss = redone; full = still talking at release)",
          ["", "n", "share", "release>text", "speech model"],
          [[m, len(g), f"{100 * len(g) / len(rows):.0f}%", cell(g, "release_text"), cell(g, "asr")] for m, g in modes if g])
    asked = [r for r in rows if r.get("ai") in ("clean", "used", "unused", "timeout")]       # logged since 0.9.4.2
    if asked:
        table("AI clean-up (clean = no sentence needed it; used = its text was kept; unused = failed or turned down; timeout = waited for nothing)",
              ["", "n", "share", "clean-up", "head start"],
              [[o, len(g), f"{100 * len(g) / len(asked):.0f}%", cell(g, "cleanup"), cell(g, "ai_head_start")]
               for o in ("clean", "used", "unused", "timeout") for g in [[r for r in asked if r["ai"] == o]] if g])
    stages = ["tail", "mic_stop", "feed", "models_wait", "pipeline", "vad", "asr", "voice_check", "vocab", "cleanup",
              "refocus", "direct", "clipboard", "modifiers"]
    table("Where it goes (vad..cleanup are inside pipeline; refocus..modifiers are inside text>sent)",
          ["stage"] + [n for n, _ in kinds], [[s] + [cell(g, s) for _, g in kinds] for s in stages if nums(rows, s)])
    apps = sorted({(r["app"], r["method"]) for r in rows})
    table("Paste, by app", ["app", "method", "n", "text>sent", "sent>inserted"],
          [[a, m, len(g), cell(g, "text_sent"), cell(g, "sent_inserted")] for a, m in apps
           for g in [[r for r in rows if (r["app"], r["method"]) == (a, m)]]])
    bad = [r for r in rows if r["via"] in ("never-read", "read-before-paste")]
    if bad:
        print(f"\n  {len(bad)} tries can't time the insertion (nothing read the clipboard, or a clipboard app read it first).")
    late = [r for r in rows if r["kind"] == "first" and r["models_at_press"] == "loading"]
    if late:
        print(f"  {len(late)} first presses came while the models were still loading.")


# ---- coach ----

def running():
    return subprocess.run(["pgrep", "-x", "Scribe"], capture_output=True).returncode == 0


def launch(app):
    subprocess.run(["open", "-g", app], check=True)          # -g: don't take the focus


def relaunch(app):
    if running():
        subprocess.run(["osascript", "-e", f'tell application id "{BUNDLE}" to quit'], capture_output=True)
        for _ in range(60):
            if not running():
                break
            time.sleep(0.25)
        else:
            sys.exit("Scribe didn't quit. Quit it from the menu bar, then run this again.")
    time.sleep(1)
    launch(app)


def attempt(start, want, tell):
    """Show the prompt, wait for one dictation. Returns it if it is the wanted kind, else None."""
    seen = {r["raw"] for r in read_log(start)}          # by line: Scribe trims its log now and then
    print(tell, flush=True)
    while True:
        time.sleep(0.3)
        new = [r for r in read_log(start) if r["raw"] not in seen]
        if new:
            r = new[-1]
            ok = r["kind"] == want
            print(f"     release>sent {r['release_sent']} ms, Tachys {r['tachys']}"
                  + ("" if ok else f"   ('{r['kind']}', not '{want}': not counted)"), flush=True)
            return r if ok else None


def coach(a):
    if sys.platform != "darwin":
        sys.exit("Run this on the Mac that runs Scribe.")
    app = os.path.abspath(a.app)
    if not os.path.isdir(app):
        sys.exit(f"No app at {app}")
    start = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    print("Put this window beside the app you dictate into, and click in that app's text box.\n"
          "Hold your dictation key, say the line, let go as told. Wait for the next line here.\n"
          "Ctrl-C stops early and still prints the report.")
    rows = []                                           # only the tries that count
    try:
        input("Press Return, then click back into the text box. ")
        time.sleep(3)
        plan = [("first", a.cold, "COLD"), ("warm", a.warm, "WARM, instant"), ("warm", a.beat, "WARM, one beat"),
                ("idle", a.idle, "IDLE")]
        for kind, count, name in plan:
            if not count:
                continue
            print(f"\n== {name}: {count} tries ==", flush=True)
            if kind != "first" and not running():
                launch(app)
                time.sleep(10)
            if kind == "warm":
                attempt(start, "warm", '  warm-up, not a try. Hold, say "testing one two three", let go')
            i = 0
            while i < count:
                line = LONG[(i // 5) % 2] if kind == "warm" and i % 5 == 4 else SHORT[i % 5]
                how = "wait one beat, then let go" if name.endswith("beat") else "let go the moment you finish"
                if kind == "first":
                    print("  relaunching Scribe...", flush=True)
                    relaunch(app)
                if kind == "idle":
                    print("  hands off the key for 95 s...", flush=True)
                    time.sleep(95)
                when = "when Scribe's menu bar icon shows" if kind == "first" else "NOW"
                got = attempt(start, kind, f'  {i + 1}/{count}  {when}: hold, say "{line}", {how}')
                if got:
                    rows.append(got)
                    i += 1
    except KeyboardInterrupt:
        print("\nStopped.")
    if rows:
        d = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "build", "latency")
        os.makedirs(d, exist_ok=True)
        out = os.path.join(d, start.replace(":", "") + ".log")
        with open(out, "w", encoding="utf-8") as f:
            f.write("\n".join(r["raw"] for r in rows) + "\n")
        print(f"\nSaved {out}")
    report(rows)


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    s = p.add_subparsers(dest="cmd", required=True)
    c = s.add_parser("coach")
    c.add_argument("--app", default="/Applications/Scribe.app")
    for k in ("warm", "beat", "cold", "idle"):
        c.add_argument(f"--{k}", type=int, default=20)
    r = s.add_parser("report")
    r.add_argument("files", nargs="*")
    r.add_argument("--since", default="")
    a = p.parse_args()
    if a.cmd == "coach":
        return coach(a)
    rows = []
    for f in a.files or [LOG]:
        with open(f, encoding="utf-8", errors="replace") as h:
            rows += parse(h, a.since)
    report(rows)


if __name__ == "__main__":
    main()
