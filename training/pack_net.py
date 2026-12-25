#!/usr/bin/env python3
"""Turn an ONNX file into the small format Scribe runs itself (Sources/Scribe/Family/SmallNet.swift).

    python3 pack_net.py ear.onnx ../Resources/Family/ear.net
    python3 pack_net.py cleaner.onnx ../Resources/Family/cleaner.net

The nets have fixed sizes, so everything that depends only on constants is worked out here, and what
is left becomes ten kinds of steps: strided copies, element-by-element sums, sums over axes, matrix
products, convolutions, GRUs and layer norms. A step it doesn't know stops with an error.
File: "SNET", length of the JSON (4 bytes, little endian), the JSON, then the numbers.
Needs numpy, onnx, onnxruntime.
"""
import json
import struct
import sys

import numpy as np
import onnx
import onnxruntime
from onnx import numpy_helper as nh

VIEW = {"Reshape", "Unsqueeze", "Squeeze", "Flatten", "Identity"}
BIN = {"Add": "add", "Sub": "sub", "Mul": "mul", "Div": "div"}
UN = {"Relu": "relu", "Sigmoid": "sigmoid", "Tanh": "tanh", "Log": "log", "Sqrt": "sqrt"}


def strides(shape):
    s, out = 1, []
    for d in reversed(shape):
        out.append(s)
        s *= d
    return out[::-1]


def merge(dims, *ss):
    """Drop axes of length 1 and join neighbours that are contiguous for everyone."""
    d, st = [], [[] for _ in ss]
    for i, n in enumerate(dims):
        if n == 1:
            continue
        if d and all(s[-1] == x[i] * n for s, x in zip(st, ss)):
            d[-1] *= n
            for s, x in zip(st, ss):
                s[-1] = x[i]
        else:
            d.append(n)
            for s, x in zip(st, ss):
                s.append(x[i])
    return (d or [1], *[s or [1] for s in st])


class Pack:
    def __init__(self, path):
        m = onnx.load(path)
        g = m.graph
        self.const, self.packed = {i.name: nh.to_array(i) for i in g.initializer}, {}
        self.inputs = [(i.name, [d.dim_value for d in i.type.tensor_type.shape.dim]) for i in g.input if i.name not in self.const]
        self.outputs = [o.name for o in g.output]
        # Every value once, for the shapes and for what depends only on constants.
        names = [o for n in g.node for o in n.output if o]
        have = set(self.outputs)
        g.output.extend(onnx.ValueInfoProto(name=n) for n in names if n not in have)
        opt = onnxruntime.SessionOptions()
        opt.graph_optimization_level = onnxruntime.GraphOptimizationLevel.ORT_DISABLE_ALL
        s = onnxruntime.InferenceSession(m.SerializeToString(), opt)
        rng = np.random.default_rng(0)
        out = [o.name for o in s.get_outputs()]
        self.val = dict(zip(out, s.run(out, {n: rng.normal(size=d).astype(np.float32) * 0.1 for n, d in self.inputs})))
        self.val.update(self.const)
        self.shape = {k: list(v.shape) for k, v in self.val.items()} | dict(self.inputs)
        self.ids, self.sizes, self.ops, self.consts, self.blob = {}, [], [], [], bytearray()
        for n, d in self.inputs:
            self.new(n)
        for n in g.node:
            self.node(n)
        self.head = {"inputs": [{"name": n, "id": self.ids[n]} for n, _ in self.inputs],
                     "outputs": [{"name": n, "id": self.ids[n]} for n in self.outputs],
                     "sizes": self.sizes, "consts": self.consts, "ops": self.ops}

    def new(self, name):
        self.ids[name] = len(self.sizes)
        self.sizes.append(int(np.prod(self.shape[name])) if self.shape[name] else 1)
        return self.ids[name]

    def store(self, x):
        while len(self.blob) % 4:
            self.blob.append(0)
        at = len(self.blob)
        self.blob += x.tobytes()
        return at

    def id(self, name):
        """The number of a value; a constant is stored the first time it is used."""
        if name in self.ids:
            return self.ids[name]
        if name in self.packed:     # int8 weights with one scale per output channel
            q, scale = self.packed[name]
            k = self.new(name)
            self.consts.append({"id": k, "at": self.store(q), "scale": self.store(scale.astype("<f4")), "rows": int(q.shape[0])})
            return k
        x = self.const[name]
        assert x.dtype == np.float32, (name, x.dtype)
        k = self.new(name)
        self.consts.append({"id": k, "at": self.store(x.astype("<f4"))})
        return k

    def made(self, x, name):
        self.const[name] = x.astype(np.float32)
        self.shape[name] = list(x.shape)
        return self.id(name)

    def copy(self, a, o, d, sa, so, oa=0, oo=0):
        d, sa, so = merge(d, sa, so)
        self.ops.append({"t": "copy", "a": a, "o": o, "d": d, "sa": sa, "so": so, "oa": oa, "oo": oo})

    def node(self, n):
        t, a = n.op_type, {x.name: onnx.helper.get_attribute_value(x) for x in n.attribute}
        ins, sh, out = list(n.input), self.shape, n.output[0]
        if t == "DequantizeLinear":
            q, scale = self.const[ins[0]], self.const[ins[1]]
            assert q.dtype == np.int8 and (len(ins) < 3 or not self.const[ins[2]].any()) and (scale.ndim == 0 or a.get("axis", 1) == 0)
            self.packed[out] = (q, np.broadcast_to(scale, q.shape[:1]))
            return
        if t in ("Constant", "Shape") or (all(i in self.const for i in ins if i) and ins):
            for o in n.output:
                self.const[o] = self.val[o]
            return
        if t in VIEW:
            self.ids[out] = self.id(ins[0])
            return
        c = lambda i: self.const[ins[i]]
        S = lambda i: sh[ins[i]]
        if t == "Transpose":
            p, st = a["perm"], strides(S(0))
            if [i for i in p if S(0)[i] > 1] == [i for i in range(len(p)) if S(0)[i] > 1]:
                self.ids[out] = self.id(ins[0])
            else:
                self.copy(self.id(ins[0]), self.new(out), sh[out], [st[i] for i in p], strides(sh[out]))
        elif t == "Expand":
            self.copy(self.id(ins[0]), self.new(out), sh[out], self.wide(S(0), sh[out]), strides(sh[out]))
        elif t == "Slice":
            st, axes = strides(S(0)), c(3) if len(ins) > 3 and ins[3] else range(len(c(1)))
            step = c(4) if len(ins) > 4 else [1] * len(c(1))
            sa, off = list(st), 0
            for b, ax, k in zip(c(1), axes, step):
                assert k > 0
                b = int(b) + (S(0)[ax] if b < 0 else 0)
                off += min(b, S(0)[ax]) * st[ax]
                sa[ax] = st[ax] * int(k)
            self.copy(self.id(ins[0]), self.new(out), sh[out], sa, strides(sh[out]), oa=off)
        elif t == "Split":
            ax, st, off = a.get("axis", 0) % len(S(0)), strides(S(0)), 0
            for o in n.output:
                self.copy(self.id(ins[0]), self.new(o), sh[o], st, strides(sh[o]), oa=off * st[ax])
                off += sh[o][ax]
        elif t == "Concat":
            ax, so, off, o = a["axis"] % len(sh[out]), strides(sh[out]), 0, self.new(out)
            for i in ins:
                self.copy(self.id(i), o, sh[i], strides(sh[i]), so, oo=off * so[ax])
                off += sh[i][ax]
        elif t == "Gather":
            ax, st, ix, o = a.get("axis", 0) % len(S(0)), strides(S(0)), np.array(c(1)), self.new(out)
            flat = [int(k) % S(0)[ax] for k in ix.reshape(-1)]
            lead, tail = S(0)[:ax], S(0)[ax + 1:]
            so = strides(lead + [len(flat)] + tail)
            i = 0
            while i < len(flat):            # runs of evenly spaced picks
                j, d = i + 1, (flat[i + 1] - flat[i] if i + 1 < len(flat) else 1)
                while j < len(flat) and flat[j] - flat[j - 1] == d:
                    j += 1
                self.copy(self.id(ins[0]), o, lead + [j - i] + tail, st[:ax] + [st[ax] * d] + st[ax + 1:], so,
                          oa=flat[i] * st[ax], oo=i * so[ax])
                i = j
        elif t in BIN:
            d, sa, sb = merge(sh[out], self.wide(S(0), sh[out]), self.wide(S(1), sh[out]))
            self.ops.append({"t": BIN[t], "a": self.id(ins[0]), "b": self.id(ins[1]), "o": self.new(out), "d": d, "sa": sa, "sb": sb})
        elif t == "Pow":
            assert float(c(1)) == 2
            self.ops.append({"t": "square", "a": self.id(ins[0]), "o": self.new(out)})
        elif t in UN:
            self.ops.append({"t": UN[t], "a": self.id(ins[0]), "o": self.new(out)})
        elif t == "Clip":
            self.ops.append({"t": "clip", "a": self.id(ins[0]), "o": self.new(out), "p": [float(c(1)), float(c(2))]})
        elif t in ("ReduceSum", "ReduceMean", "ReduceL2"):
            axes = a.get("axes") or c(1).tolist()
            axes = [x % len(S(0)) for x in axes]
            keep = strides([1 if i in axes else d for i, d in enumerate(S(0))])
            d, sa, so = merge(S(0), strides(S(0)), [0 if i in axes else k for i, k in enumerate(keep)])
            self.ops.append({"t": {"ReduceSum": "sum", "ReduceMean": "mean", "ReduceL2": "l2"}[t], "a": self.id(ins[0]),
                             "o": self.new(out), "d": d, "sa": sa, "so": so, "p": [float(np.prod([S(0)[i] for i in axes]))]})
        elif t == "DFT":                    # the sums of the transform, as one matrix product
            size, width = int(c(1)), S(0)[-2]
            assert S(0)[-1] == 1 and a.get("onesided") == 1 and not a.get("inverse")
            w = 2 * np.pi * np.outer(np.arange(width), np.arange(size // 2 + 1)) / size
            mat = np.stack([np.cos(w), -np.sin(w)], -1).reshape(width, -1)
            self.product(self.id(ins[0]), self.made(mat, out + ".sums"), None, out, int(np.prod(S(0)[:-2])), width, mat.shape[1])
        elif t == "MatMul":
            A, B = S(0), S(1)
            if len(B) == 2 or all(x == 1 for x in B[:-2]):
                self.product(self.id(ins[0]), self.id(ins[1]), None, out, int(np.prod(A[:-1])), A[-1], B[-1])
            else:
                assert A[:-2] == B[:-2], (A, B)
                self.product(self.id(ins[0]), self.id(ins[1]), None, out, A[-2], A[-1], B[-1], int(np.prod(A[:-2])))
        elif t == "Gemm":
            assert a.get("alpha", 1) == 1 and a.get("beta", 1) == 1 and not a.get("transA")
            w = c(1).T if a.get("transB") else c(1)
            bias = self.made(np.broadcast_to(c(2), (w.shape[1],)), out + ".b") if len(ins) > 2 else None
            self.product(self.id(ins[0]), self.made(np.ascontiguousarray(w), out + ".w"), bias, out, S(0)[0], S(0)[1], w.shape[1])
        elif t == "Conv":
            assert all(x == 1 for x in a.get("dilations", [1])) and S(0)[0] == 1
            self.ops.append({"t": "conv", "a": self.id(ins[0]), "b": self.id(ins[1]), "c": self.id(ins[2]) if len(ins) > 2 and ins[2] else -1,
                             "o": self.new(out), "d": S(0)[1:] + sh[out][1:] + S(1)[2:] + list(a.get("strides", [1, 1]))
                             + list(a.get("pads", [0] * 4))[:2] + [a.get("group", 1)]})
        elif t == "LayerNormalization":
            assert a.get("axis", -1) in (-1, len(S(0)) - 1)
            self.ops.append({"t": "norm", "a": self.id(ins[0]), "b": self.id(ins[1]), "c": self.id(ins[2]), "o": self.new(out),
                             "d": [int(np.prod(S(0)[:-1])), S(0)[-1]], "p": [float(a["epsilon"])]})
        elif t == "GRU":
            assert a.get("linear_before_reset") == 1 and "activations" not in a and "clip" not in a and not a.get("layout")
            assert len(ins) < 5 or not ins[4]
            W, R, B, h = c(1), c(2), c(3), a["hidden_size"]
            y = self.new(out) if out else -1
            last = self.new(n.output[1]) if len(n.output) > 1 and n.output[1] else -1
            start = self.id(ins[5]) if len(ins) > 5 and ins[5] else -1
            assert a.get("direction", b"forward") in (b"forward", b"bidirectional")
            self.ops.append({"t": "gru", "a": self.id(ins[0]), "o": y, "last": last, "start": start,
                             "b": self.made(np.ascontiguousarray(W.transpose(0, 2, 1)), (out or n.output[1]) + ".w"),
                             "r": self.made(np.ascontiguousarray(R.transpose(0, 2, 1)), (out or n.output[1]) + ".r"),
                             "c": self.made(B, (out or n.output[1]) + ".b"), "d": S(0) + [h, W.shape[0]]})
        else:
            raise SystemExit(f"unknown step {t}")

    def wide(self, shape, to):
        s = strides(shape)
        return [0] * (len(to) - len(shape)) + [0 if d == 1 else k for d, k in zip(shape, s)]

    def product(self, a, b, c, out, m, k, n, batch=1):
        self.ops.append({"t": "product", "a": a, "b": b, "c": -1 if c is None else c, "o": self.new(out), "d": [batch, m, k, n]})


if __name__ == "__main__":
    p = Pack(sys.argv[1])
    h = json.dumps(p.head, separators=(",", ":")).encode()
    h += b" " * (-(len(h)) % 4)
    with open(sys.argv[2], "wb") as f:
        f.write(b"SNET" + struct.pack("<I", len(h)) + h + bytes(p.blob))
    kinds = {}
    for o in p.ops:
        kinds[o["t"]] = kinds.get(o["t"], 0) + 1
    print(f"{sys.argv[2]}: {len(p.ops)} steps {kinds}, {(8 + len(h) + len(p.blob)) / 1e6:.1f} MB")
