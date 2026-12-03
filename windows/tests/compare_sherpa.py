"""Developer check (not run in CI; needs `pip install sherpa-onnx` in a scratch venv): compare
scribe.engine against the sherpa-onnx runtime it replaced, on the same model files.

    python tests/compare_sherpa.py --models DIR --clips ../Tests/librispeech [--n 40]

Prints, per clip, any transcript that differs; the cosine between TitaNet embeddings; and whether
the diarization of the synthetic two-voice mix gives the same segments.
"""
from __future__ import annotations

import argparse
import sys
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from scribe import engine, selftest  # noqa: E402
from scribe.meetings import EMB_FILE, SEG_DIR  # noqa: E402
from scribe.model import MODEL_NAME, read_wav  # noqa: E402


def main() -> int:
    import sherpa_onnx

    p = argparse.ArgumentParser()
    p.add_argument("--models", required=True)
    p.add_argument("--clips", required=True)
    p.add_argument("--n", type=int, default=40)
    a = p.parse_args()
    root, clips = Path(a.models), Path(a.clips)
    d = root / MODEL_NAME
    eng = engine.ParakeetTDT(d, 2)
    rec = sherpa_onnx.OfflineRecognizer.from_transducer(
        encoder=str(d / "encoder.int8.onnx"), decoder=str(d / "decoder.int8.onnx"), joiner=str(d / "joiner.int8.onnx"),
        tokens=str(d / "tokens.txt"), num_threads=2, model_type="nemo_transducer", decoding_method="greedy_search")
    same = 0
    files = sorted(clips.glob("*.wav"))[: a.n]
    for f in files:
        x, sr = read_wav(f)
        x = np.concatenate([x, np.zeros(int(sr * 0.4), np.float32)])
        mine = eng.transcribe16k(x)
        s = rec.create_stream()
        s.accept_waveform(sr, x)
        rec.decode_stream(s)
        ref = s.result.text.strip()
        same += mine == ref
        if mine != ref:
            print(f"{f.name}\n  engine: {mine}\n  sherpa: {ref}")
    print(f"ASR: identical text on {same} of {len(files)} clips")

    emb_path = root / EMB_FILE
    ex = sherpa_onnx.SpeakerEmbeddingExtractor(sherpa_onnx.SpeakerEmbeddingExtractorConfig(model=str(emb_path), num_threads=2))
    me = engine.SpeakerEmbedder(emb_path, 2)
    cos = []
    for f in files[:10]:
        x, sr = read_wav(f)
        s = ex.create_stream()
        s.accept_waveform(sr, x)
        s.input_finished()
        r = np.array(ex.compute(s))
        e = me.embed(x)
        cos.append(float(e @ r / np.linalg.norm(e) / np.linalg.norm(r)))
    print(f"TitaNet: min cosine to sherpa embeddings {min(cos):.5f}")

    mix, _truth, _ = selftest.synthetic_mix(clips)
    cfg = sherpa_onnx.OfflineSpeakerDiarizationConfig(
        segmentation=sherpa_onnx.OfflineSpeakerSegmentationModelConfig(
            pyannote=sherpa_onnx.OfflineSpeakerSegmentationPyannoteModelConfig(model=str(root / SEG_DIR / "model.int8.onnx")),
            num_threads=2),
        embedding=sherpa_onnx.SpeakerEmbeddingExtractorConfig(model=str(emb_path), num_threads=2),
        clustering=sherpa_onnx.FastClusteringConfig(num_clusters=-1, threshold=0.75),
        min_duration_on=0.3, min_duration_off=0.5)
    ref = [(round(s.start, 2), round(s.end, 2), s.speaker) for s in sherpa_onnx.OfflineSpeakerDiarization(cfg).process(mix).sort_by_start_time()]
    mine = [(round(s, 2), round(e, 2), k) for s, e, k in engine.Diarizer(root / SEG_DIR / "model.int8.onnx", emb_path, 2).run(mix)]
    close = len(ref) == len(mine) and all(r[2] == m[2] and abs(r[0] - m[0]) <= 0.02 and abs(r[1] - m[1]) <= 0.02
                                          for r, m in zip(ref, mine))
    print("Diarization:", "same segments (within 0.02 s)" if close else f"DIFFERENT\n  sherpa {ref}\n  engine {mine}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
