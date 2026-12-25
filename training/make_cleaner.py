#!/usr/bin/env python3
"""Pack DPDFNet (noise removal, Apache 2.0, Ceva) so the app can feed it plain sound.

    python3 make_cleaner.py dpdfnet8.onnx cleaner.onnx     (then pack_net.py)

The published file wants the spectrum of each 20 ms piece and a starting state full of special
numbers. This adds both to the graph: 320 samples in, 320 samples out (overlap-add them every 160),
and a state that simply starts at zero. The sound comes out DELAY samples late.
Model: "dpdfnet8.onnx" in sherpa-onnx's speech-enhancement-models release. Needs: onnx, onnxruntime.
"""
import sys

import numpy as np
import onnx
import onnxruntime
from onnx import TensorProto as T, helper as h, numpy_helper as nh

N, HOP, DELAY = 320, 160, 640
src, out = sys.argv[1:3]
m = onnx.load(src)
meta = {p.key: p.value for p in m.metadata_props}
assert meta["n_fft"] == str(N) and meta["window_type"] == "vorbis", meta
size = int(meta["state_size"])
init = np.zeros(size, np.float32)
at = 0
for key in ("erb_norm_init", "spec_norm_init"):
    v = np.array([float(x) for x in meta[key].split(",")], np.float32)
    init[at:at + len(v)] = v
    at += len(v)

k, n = np.arange(N // 2 + 1), np.arange(N)
window = np.sin(np.pi / 2 * np.sin(np.pi * (n + 0.5) / N) ** 2)
angle = 2 * np.pi * np.outer(n, k) / N
forward = np.stack([np.cos(angle), -np.sin(angle)], -1) * window[:, None, None]          # 320 × 161 × 2
twice = np.where((k == 0) | (k == N // 2), 1, 2) / N
back = np.stack([np.cos(angle) * twice, -np.sin(angle) * twice], -1) * window[:, None, None]
g = m.graph
g.initializer.extend([nh.from_array(a, nm) for nm, a in (
    ("sc_init", init), ("sc_fwd", forward.reshape(N, -1).astype(np.float32)),
    ("sc_back", back.reshape(N, -1).T.astype(np.float32).copy()), ("sc_in", np.array([1, 1, N // 2 + 1, 2])),
    ("sc_flat", np.array([1, N + 2])), ("sc_row", np.array([1, N])), ("sc_out", np.array([N])))])
pre = [h.make_node("Reshape", ["sound", "sc_row"], ["sc_a"]), h.make_node("MatMul", ["sc_a", "sc_fwd"], ["sc_b"]),
       h.make_node("Reshape", ["sc_b", "sc_in"], ["spec"]), h.make_node("Add", ["state", "sc_init"], ["state_in"])]
post = [h.make_node("Reshape", ["spec_e", "sc_flat"], ["sc_c"]), h.make_node("MatMul", ["sc_c", "sc_back"], ["sc_d"]),
        h.make_node("Reshape", ["sc_d", "sc_out"], ["clean"]), h.make_node("Sub", ["state_out", "sc_init"], ["next"])]
nodes = pre + list(g.node) + post
del g.node[:], g.input[:], g.output[:]
g.node.extend(nodes)
f = lambda nm, d: h.make_tensor_value_info(nm, T.FLOAT, [d])
g.input.extend([f("sound", N), f("state", size)])
g.output.extend([f("clean", N), f("next", size)])
onnx.checker.check_model(m)
onnx.save(m, out)
s = onnxruntime.InferenceSession(out)
c, st = s.run(None, {"sound": np.zeros(N, np.float32), "state": np.zeros(size, np.float32)})
print(f"wrote {out}: state {size}, silence stays silent: {np.abs(c).max() < 1e-3}")
