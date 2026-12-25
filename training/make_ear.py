#!/usr/bin/env python3
"""Turn Google's YAMNet into the head model's ear: 0.975 s of sound in, 1,024 numbers out.

    python3 make_ear.py yamnet.tflite ear.onnx     (then pack_net.py)

YAMNet (Apache 2.0) was trained by Google on two million clips to tell 521 sounds apart. The head
only needs its last layer before the answers, so those 521 answers are left out. Download:
https://storage.googleapis.com/mediapipe-models/audio_classifier/yamnet/float32/1/yamnet.tflite
Needs: ai-edge-litert, onnx, onnxruntime, numpy.
"""
import sys

import numpy as np
import onnx
import onnxruntime
from ai_edge_litert.interpreter import Interpreter
from onnx import TensorProto as T, helper as h, numpy_helper as nh

src, out = sys.argv[1:3]
tf = Interpreter(src, num_threads=1, experimental_preserve_all_tensors=True)
tf.allocate_tensors()
info = {t["index"]: t for t in tf.get_tensor_details()}
nodes, consts = [], []


def const(name, a):
    consts.append(nh.from_array(a, name))
    return name


def weight(i, perm, axis):
    """An 8-bit weight stays 8-bit in the file; ONNX Runtime scales it back when it loads."""
    q = info[i]["quantization_parameters"]
    a = np.ascontiguousarray(tf.get_tensor(i).transpose(perm))
    s = np.broadcast_to(q["scales"].astype(np.float32), (a.shape[axis],)).copy()
    nodes.append(h.make_node("DequantizeLinear", [const(f"w{i}", a), const(f"s{i}", s)], [f"f{i}"], axis=axis))
    return f"f{i}"


def bias(i):
    return const(f"b{i}", tf.get_tensor(i).astype(np.float32) * info[i]["quantization_parameters"]["scales"].astype(np.float32))


ops = [o for o in tf._get_ops_details() if o["op_name"] != "DELEGATE"]
x = "sound"
for o in ops:
    n, i, y = o["op_name"], [int(k) for k in o["inputs"]], f"t{int(o['outputs'][0])}"
    if n == "GATHER":        # overlapping frames: 96 of 400 samples, 160 apart
        at = (np.arange(96)[:, None] * 160 + np.arange(400)[None]).astype(np.int64)
        nodes.append(h.make_node("Gather", [x, const("at", at)], [y]))
    elif n == "MUL":
        nodes.append(h.make_node("Mul", [x, const("window", tf.get_tensor(i[1]))], [y]))
    elif n == "RFFT2D":
        nodes += [h.make_node("Unsqueeze", [x, const("last", np.array([2], np.int64))], ["fr"]),
                  h.make_node("DFT", ["fr", const("n", np.array(512, np.int64))], ["ft"], axis=1, onesided=1),
                  h.make_node("ReduceL2", ["ft"], [y], axes=[2], keepdims=0)]
    elif n == "FULLY_CONNECTED" and info[i[1]]["dtype"] == np.float32:
        nodes += [h.make_node("MatMul", [x, const("mel", tf.get_tensor(i[1]).T.copy())], ["m"]),
                  h.make_node("Add", ["m", const("floor", tf.get_tensor(i[2]))], [y])]
    elif n == "LOG":
        nodes += [h.make_node("Log", [x], ["lg"]), h.make_node("Reshape", ["lg", const("shape", np.array([1, 1, 96, 64]))], [y])]
    elif n in ("CONV_2D", "DEPTHWISE_CONV_2D"):
        deep = n[0] == "D"
        a, b = info[int(o["inputs"][0])]["shape"], info[int(o["outputs"][0])]["shape"]
        k, stride = int(info[i[1]]["shape"][1]), int(round(a[1] / b[1]))
        pad = []                                   # TensorFlow's SAME: the odd pixel goes at the end
        for d in (1, 2):
            p = max((int(b[d]) - 1) * stride + k - int(a[d]), 0)
            pad.append((p // 2, p - p // 2))
        w = weight(i[1], (3, 0, 1, 2) if deep else (0, 3, 1, 2), 0)
        nodes += [h.make_node("Conv", [x, w, bias(i[2])], [y + "c"], strides=[stride] * 2, group=int(b[3]) if deep else 1,
                              pads=[pad[0][0], pad[1][0], pad[0][1], pad[1][1]]),
                  h.make_node("Clip", [y + "c", "lo", "hi"], [y])]
    elif n == "MEAN":
        nodes.append(h.make_node("ReduceMean", [x], ["ear"], axes=[2, 3], keepdims=0))
        mean_at = int(o["outputs"][0])
        break
    else:
        continue                                   # reshapes and 8-bit bookkeeping
    x = y
const("lo", np.array(0, np.float32))
const("hi", np.array(6, np.float32))
g = h.make_graph(nodes, "ear", [h.make_tensor_value_info("sound", T.FLOAT, [15600])],
                 [h.make_tensor_value_info("ear", T.FLOAT, [1, 1024])], consts)
m = h.make_model(g, opset_imports=[h.make_opsetid("", 17)], ir_version=8)
onnx.checker.check_model(m)
onnx.save(m, out)

# Same answers as Google's file? (Theirs also rounds between layers, so not bit for bit.)
s = onnxruntime.InferenceSession(out)
rng, q = np.random.default_rng(1), info[mean_at]["quantization_parameters"]
for name, snd in (("noise", 0.05 * rng.normal(size=15600)), ("tone", 0.2 * np.sin(np.arange(15600) * 0.17))):
    snd = snd.astype(np.float32)
    tf.set_tensor(0, snd)
    tf.invoke()
    a = (tf.get_tensor(mean_at).reshape(-1).astype(np.float32) - q["zero_points"][0]) * q["scales"][0]
    print(name, "matches Google's file:", round(float(np.corrcoef(a, s.run(None, {"sound": snd})[0][0])[0, 1]), 4))
