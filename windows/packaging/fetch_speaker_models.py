"""Download the two small speaker models bundled into the build (SHA-256 checked) into speaker-models/.
The code lives in scribe/speaker_fetch.py (a from-source install uses it too)."""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from scribe.speaker_fetch import main  # noqa: E402

if __name__ == "__main__":
    sys.exit(main())
