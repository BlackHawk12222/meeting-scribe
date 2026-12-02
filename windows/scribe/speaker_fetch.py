"""Download the two small speaker models (SHA-256 checked). Used by the build (bundled into the exe/MSIX)
and by a from-source install (`python -m scribe_win --fetch-speaker-models`, into %LOCALAPPDATA%\\Scribe\\models).

    pyannote segmentation 3.0 (MIT)       sherpa-onnx-pyannote-segmentation-3-0/model.int8.onnx  ~1.5 MB
    NVIDIA NeMo TitaNet small (CC BY 4.0) nemo_en_titanet_small.onnx                             ~40 MB
"""
import hashlib
import io
import sys
import tarfile
import urllib.request
from pathlib import Path

BASE = "https://github.com/k2-fsa/sherpa-onnx/releases/download/"
SEG = (BASE + "speaker-segmentation-models/sherpa-onnx-pyannote-segmentation-3-0.tar.bz2",
       "24615ee884c897d9d2ba09bb4d30da6bb1b15e685065962db5b02e76e4996488")
EMB = (BASE + "speaker-recongition-models/nemo_en_titanet_small.onnx",
       "ad4a1802485d8b34c722d2a9d04249662f2ece5d28a7a039063ca22f515a789e")


def get(url: str, sha: str) -> bytes:
    for attempt in range(4):
        try:
            data = urllib.request.urlopen(urllib.request.Request(url, headers={"User-Agent": "scribe-build"}), timeout=120).read()
            break
        except Exception as e:  # noqa: BLE001
            print("retry", attempt, e)
    else:
        raise SystemExit(f"download failed: {url}")
    got = hashlib.sha256(data).hexdigest()
    if got != sha:
        raise SystemExit(f"checksum mismatch for {url}: {got}")
    return data


def fetch(out: Path) -> int:
    out = Path(out)
    seg_dir = out / "sherpa-onnx-pyannote-segmentation-3-0"
    if not (seg_dir / "model.int8.onnx").is_file():
        seg_dir.mkdir(parents=True, exist_ok=True)
        with tarfile.open(fileobj=io.BytesIO(get(*SEG)), mode="r:bz2") as tf:
            for m in tf.getmembers():
                name = Path(m.name).name
                if name in ("model.int8.onnx", "LICENSE", "README.md") and m.isfile():
                    (seg_dir / name).write_bytes(tf.extractfile(m).read())
    emb = out / "nemo_en_titanet_small.onnx"
    if not emb.is_file():
        emb.write_bytes(get(*EMB))
    for p in sorted(out.rglob("*")):
        if p.is_file():
            print(p, p.stat().st_size)
    return 0


def main() -> int:
    return fetch(Path(sys.argv[1] if len(sys.argv) > 1 else "speaker-models"))


if __name__ == "__main__":
    sys.exit(main())
