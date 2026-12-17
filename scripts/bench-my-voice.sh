#!/bin/bash
# bench-my-voice.sh — try "Skip other voices" (0.9.4) on one of YOUR recordings, on YOUR Mac.
# Prints the text with the check Off, Auto and Always, using the My voice voiceprint saved by Scribe.
# Local only: the clip is read in place, nothing is uploaded or copied, nothing is saved.
#
#   scripts/bench-my-voice.sh ~/Desktop/noisy-clip.m4a [/Applications/Scribe.app]
set -euo pipefail
CLIP="${1:-}"
APP="${2:-/Applications/Scribe.app}"
if [ -z "$CLIP" ] || [ ! -f "$CLIP" ]; then
  echo "usage: $0 <audio file> [path to Scribe.app]"; exit 2
fi
BIN="$APP/Contents/MacOS/Scribe"
[ -x "$BIN" ] || { echo "Scribe not found at $APP"; exit 2; }
case "$CLIP" in /*) ;; *) CLIP="$PWD/$CLIP" ;; esac
echo "Running locally with $APP (no network upload; models download only if missing)."
exec "$BIN" --bench-my-voice "$CLIP"
