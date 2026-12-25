// SmallNet.swift
// Runs Chorus's two small networks (Resources/Family/*.net, made by training/pack_net.py) without
// an outside library: a fixed list of steps over fixed-size blocks of numbers. On a Mac the matrix
// products go through Apple's Accelerate; elsewhere (tests on Linux) through a plain loop.

import Foundation
#if canImport(Accelerate)
import Accelerate
#endif

final class SmallNet: ChorusNet, @unchecked Sendable {
    enum Problem: LocalizedError {
        case file(String), input(String)
        var errorDescription: String? {
            switch self {
            case .file(let s): return "The sound model file can't be used (\(s))."
            case .input(let s): return "The sound model got the wrong input (\(s))."
            }
        }
    }

    // MARK: The file

    private struct Head: Decodable {
        struct Port: Decodable { var name: String, id: Int }
        /// `at`: where its numbers start. With `scale` they are bytes, one scale per row.
        struct Const: Decodable { var id: Int, at: Int, scale: Int?, rows: Int? }
        var inputs: [Port], outputs: [Port], sizes: [Int], consts: [Const], ops: [Op]
    }

    private enum Kind: String, Decodable {
        case copy, add, sub, mul, div, relu, sigmoid, tanh, log, sqrt, square, clip, sum, mean, l2, product, conv, gru, norm
    }

    /// One step. a, b, c = what it reads, o = what it writes; d = sizes; s* = strides, in numbers.
    private struct Op: Decodable {
        var t: Kind
        var a: Int, o: Int
        var b: Int?, c: Int?, r: Int?, start: Int?, last: Int?
        var d: [Int]?, sa: [Int]?, sb: [Int]?, so: [Int]?
        var oa: Int?, oo: Int?
        var p: [Float]?
    }

    private typealias Floats = UnsafeMutablePointer<Float>
    private let head: Head
    private let memory: Floats, at: [Floats]
    private let scratch: Floats
    private let lock = NSLock()

    convenience init(_ url: URL) throws { try self.init(Data(contentsOf: url)) }

    init(_ file: Data) throws {
        let bytes = [UInt8](file)
        guard bytes.count > 8, bytes[0..<4].elementsEqual("SNET".utf8) else { throw Problem.file("not a net") }
        let n = (0..<4).reduce(0) { $0 | Int(bytes[4 + $1]) << (8 * $1) }, base = 8 + n
        guard base <= bytes.count else { throw Problem.file("cut short") }
        let head = try JSONDecoder().decode(Head.self, from: Data(bytes[8..<base]))
        // Every block starts on a 16-number boundary.
        var starts: [Int] = [], total = 0
        for s in head.sizes {
            guard s > 0, s < 1 << 28 else { throw Problem.file("size") }
            starts.append(total)
            total += (s + 15) / 16 * 16
        }
        let need = try head.ops.map { try Self.check($0, sizes: head.sizes) }.max() ?? 0
        guard (head.inputs + head.outputs).allSatisfy({ head.sizes.indices.contains($0.id) }) else { throw Problem.file("ports") }
        for c in head.consts {
            guard head.sizes.indices.contains(c.id), c.at >= 0,
                  base + c.at + head.sizes[c.id] * (c.scale == nil ? 4 : 1) <= bytes.count else { throw Problem.file("numbers") }
            if let s = c.scale {
                guard let r = c.rows, r > 0, head.sizes[c.id] % r == 0, s >= 0, base + s + r * 4 <= bytes.count else { throw Problem.file("scales") }
            }
        }
        let m = Floats.allocate(capacity: max(total, 1))
        m.initialize(repeating: 0, count: max(total, 1))
        bytes.withUnsafeBytes { raw in
            for c in head.consts {
                let to = m + starts[c.id], count = head.sizes[c.id]
                guard let s = c.scale, let rows = c.rows else {
                    UnsafeMutableRawPointer(to).copyMemory(from: raw.baseAddress! + base + c.at, byteCount: count * 4)
                    continue
                }
                let each = count / rows
                for r in 0..<rows {
                    let k = raw.loadUnaligned(fromByteOffset: base + s + r * 4, as: Float.self)
                    for i in r * each..<(r + 1) * each { to[i] = Float(Int8(bitPattern: raw[base + c.at + i])) * k }
                }
            }
        }
        self.head = head
        memory = m
        at = starts.map { m + $0 }
        scratch = Floats.allocate(capacity: max(need, 1))
        scratch.initialize(repeating: 0, count: max(need, 1))
    }

    deinit {
        memory.deallocate()
        scratch.deallocate()
    }

    /// Makes sure a step stays inside its blocks. Returns how much scratch room it needs.
    private static func check(_ op: Op, sizes: [Int]) throws -> Int {
        func size(_ i: Int?) throws -> Int {
            guard let i, sizes.indices.contains(i) else { throw Problem.file("\(op.t.rawValue): block") }
            return sizes[i]
        }
        func inside(_ d: [Int], _ s: [Int]?, _ offset: Int, _ id: Int?) throws {
            guard let s, s.count == d.count, d.allSatisfy({ $0 > 0 }) else { throw Problem.file("\(op.t.rawValue): shape") }
            var low = offset, high = offset
            for (n, k) in zip(d, s) { if k < 0 { low += (n - 1) * k } else { high += (n - 1) * k } }
            guard try low >= 0 && high < size(id) else { throw Problem.file("\(op.t.rawValue): out of range") }
        }
        func atLeast(_ id: Int?, _ n: Int) throws { guard try size(id) >= n else { throw Problem.file("\(op.t.rawValue): too small") } }
        func dims(_ n: Int) throws -> [Int] {
            guard let d = op.d, d.count == n, d.allSatisfy({ $0 >= 0 }) else { throw Problem.file("\(op.t.rawValue): shape") }
            return d
        }
        switch op.t {
        case .copy:
            try inside(op.d ?? [], op.sa, op.oa ?? 0, op.a)
            try inside(op.d ?? [], op.so, op.oo ?? 0, op.o)
        case .add, .sub, .mul, .div:
            let d = op.d ?? []
            try inside(d, op.sa, 0, op.a)
            try inside(d, op.sb, 0, op.b)
            try atLeast(op.o, d.reduce(1, *))
        case .relu, .sigmoid, .tanh, .log, .sqrt, .square: try atLeast(op.a, size(op.o))
        case .clip:
            guard op.p?.count == 2 else { throw Problem.file("clip") }
            try atLeast(op.a, size(op.o))
        case .sum, .mean, .l2:
            guard op.p?.count == 1 else { throw Problem.file("sum") }
            try inside(op.d ?? [], op.sa, 0, op.a)
            try inside(op.d ?? [], op.so, 0, op.o)
        case .product:
            let d = try dims(4)
            try atLeast(op.a, d[0] * d[1] * d[2])
            try atLeast(op.b, d[0] * d[2] * d[3])
            try atLeast(op.o, d[0] * d[1] * d[3])
            if op.c ?? -1 >= 0 { try atLeast(op.c, d[3]) }
        case .conv:
            let d = try dims(13), g = d[12]
            guard g > 0, d[0] % g == 0, d[3] % g == 0, d[8] > 0, d[9] > 0 else { throw Problem.file("conv") }
            try atLeast(op.a, d[0] * d[1] * d[2])
            try atLeast(op.b, d[3] * d[0] / g * d[6] * d[7])
            try atLeast(op.o, d[3] * d[4] * d[5])
            if op.c ?? -1 >= 0 { try atLeast(op.c, d[3]) }
            return d[0] / g * d[6] * d[7] * d[4] * d[5]
        case .gru:
            let d = try dims(5), (seq, batch, wide, h, ways) = (d[0], d[1], d[2], d[3], d[4])
            try atLeast(op.a, seq * batch * wide)
            try atLeast(op.b, ways * wide * 3 * h)
            try atLeast(op.r, ways * h * 3 * h)
            try atLeast(op.c, ways * 6 * h)
            if op.o >= 0 { try atLeast(op.o, seq * ways * batch * h) }
            for x in [op.start, op.last] where x ?? -1 >= 0 { try atLeast(x, ways * batch * h) }
            return seq * batch * 3 * h + 5 * batch * h
        case .norm:
            let d = try dims(2)
            guard op.p?.count == 1 else { throw Problem.file("norm") }
            try atLeast(op.a, d[0] * d[1])
            try atLeast(op.o, d[0] * d[1])
            try atLeast(op.b, d[1])
            try atLeast(op.c, d[1])
        }
        return 0
    }

    // MARK: Running

    func run(_ inputs: [String: [Float]], outputs: [String]) throws -> [[Float]] {
        lock.lock()
        defer { lock.unlock() }
        for p in head.inputs {
            guard let x = inputs[p.name], x.count == head.sizes[p.id] else { throw Problem.input(p.name) }
            x.withUnsafeBufferPointer { at[p.id].update(from: $0.baseAddress!, count: x.count) }
        }
        for op in head.ops { step(op) }
        return try outputs.map { name in
            guard let p = head.outputs.first(where: { $0.name == name }) else { throw Problem.input(name) }
            return Array(UnsafeBufferPointer(start: at[p.id], count: head.sizes[p.id]))
        }
    }

    private func step(_ op: Op) {
        let a = at[op.a]
        switch op.t {
        case .copy:
            Self.each(op.d!, op.sa!, op.so!) { [o = at[op.o] + (op.oo ?? 0), a = a + (op.oa ?? 0)] n, i, j, si, sj in
                let x = a + i, y = o + j
                if si == 1, sj == 1 { y.update(from: x, count: n) } else { for k in 0..<n { y[k * sj] = x[k * si] } }
            }
        case .add: pair(op) { $0 + $1 }
        case .sub: pair(op) { $0 - $1 }
        case .mul: pair(op) { $0 * $1 }
        case .div: pair(op) { $0 / $1 }
        case .relu: one(op) { $0 > 0 ? $0 : 0 }
        case .square: one(op) { $0 * $0 }
        case .clip:
            let lo = op.p![0], hi = op.p![1]
            one(op) { min(max($0, lo), hi) }
        case .sqrt: one(op) { $0.squareRoot() }
        case .log: one(op) { logf($0) }
        case .tanh: Self.tanh(a, at[op.o], head.sizes[op.o])
        case .sigmoid: Self.sigmoid(a, at[op.o], head.sizes[op.o])
        case .sum, .mean, .l2:
            let o = at[op.o], count = head.sizes[op.o], square = op.t == .l2
            o.update(repeating: 0, count: count)
            Self.each(op.d!, op.sa!, op.so!) { n, i, j, si, sj in
                let x = a + i, y = o + j
                if sj == 0 {
                    var s: Float = 0
                    for k in 0..<n { let v = x[k * si]; s += square ? v * v : v }
                    y[0] += s
                } else {
                    for k in 0..<n { let v = x[k * si]; y[k * sj] += square ? v * v : v }
                }
            }
            if square { for i in 0..<count { o[i] = o[i].squareRoot() } }
            if op.t == .mean { let k = 1 / op.p![0]; for i in 0..<count { o[i] *= k } }
        case .product:
            let d = op.d!, b = at[op.b!], o = at[op.o]
            for i in 0..<d[0] {
                Self.product(a + i * d[1] * d[2], b + i * d[2] * d[3], o + i * d[1] * d[3], d[1], d[2], d[3])
            }
            if let c = op.c, c >= 0 { Self.shift(o, by: at[c], rows: d[0] * d[1], width: d[3]) }
        case .conv: conv(op)
        case .gru: gru(op)
        case .norm:
            let rows = op.d![0], w = op.d![1], scale = at[op.b!], bias = at[op.c!], o = at[op.o], e = op.p![0]
            for r in 0..<rows {
                let x = a + r * w, y = o + r * w
                var mean: Float = 0, spread: Float = 0
                for i in 0..<w { mean += x[i] }
                mean /= Float(w)
                for i in 0..<w { let v = x[i] - mean; spread += v * v }
                let k = 1 / (spread / Float(w) + e).squareRoot()
                for i in 0..<w { y[i] = (x[i] - mean) * k * scale[i] + bias[i] }
            }
        }
    }

    /// Walks two strided blocks together, one innermost row at a time: count, both positions, both strides.
    @inline(__always)
    private static func each(_ d: [Int], _ sa: [Int], _ sb: [Int], _ row: (Int, Int, Int, Int, Int) -> Void) {
        let last = d.count - 1, n = d[last], si = sa[last], sj = sb[last]
        if last == 0 { row(n, 0, 0, si, sj); return }
        if last == 1 {
            for r in 0..<d[0] { row(n, r * sa[0], r * sb[0], si, sj) }
            return
        }
        for r in 0..<d[..<last].reduce(1, *) {
            var rest = r, i = 0, j = 0
            for k in stride(from: last - 1, through: 0, by: -1) {
                let x = rest % d[k]
                rest /= d[k]
                i += x * sa[k]
                j += x * sb[k]
            }
            row(n, i, j, si, sj)
        }
    }

    @inline(__always)
    private func pair(_ op: Op, _ f: (Float, Float) -> Float) {
        let a = at[op.a], b = at[op.b!]
        var o = at[op.o]
        Self.each(op.d!, op.sa!, op.sb!) { n, i, j, si, sj in
            let x = a + i, y = b + j
            if si == 1, sj == 1 { for k in 0..<n { o[k] = f(x[k], y[k]) } }
            else if si == 1, sj == 0 { let v = y[0]; for k in 0..<n { o[k] = f(x[k], v) } }
            else { for k in 0..<n { o[k] = f(x[k * si], y[k * sj]) } }
            o += n
        }
    }

    @inline(__always)
    private func one(_ op: Op, _ f: (Float) -> Float) {
        let a = at[op.a], o = at[op.o]
        for i in 0..<head.sizes[op.o] { o[i] = f(a[i]) }
    }

    private static func tanh(_ a: Floats, _ o: Floats, _ n: Int) {
        #if canImport(Accelerate)
        var c = Int32(n)
        vvtanhf(o, a, &c)
        #else
        for i in 0..<n { o[i] = tanhf(a[i]) }
        #endif
    }

    private static func sigmoid(_ a: Floats, _ o: Floats, _ n: Int) {
        for i in 0..<n { o[i] = -a[i] }
        #if canImport(Accelerate)
        var c = Int32(n)
        vvexpf(o, o, &c)
        #else
        for i in 0..<n { o[i] = expf(o[i]) }
        #endif
        for i in 0..<n { o[i] = 1 / (1 + o[i]) }
    }

    /// o (m × n) = a (m × k) times b (k × n), all row after row.
    private static func product(_ a: Floats, _ b: Floats, _ o: Floats, _ m: Int, _ k: Int, _ n: Int) {
        #if canImport(Accelerate)
        vDSP_mmul(a, 1, b, 1, o, 1, vDSP_Length(m), vDSP_Length(n), vDSP_Length(k))
        #else
        for i in 0..<m {
            let y = o + i * n
            y.update(repeating: 0, count: n)
            var j = 0
            while j + 4 <= k {
                let u = a + i * k + j, (p, q, r, s) = (u[0], u[1], u[2], u[3])
                let w = b + j * n, x = w + n, z = x + n, t = z + n
                for c in 0..<n { y[c] += p * w[c] + q * x[c] + r * z[c] + s * t[c] }
                j += 4
            }
            while j < k {
                let v = a[i * k + j], x = b + j * n
                for c in 0..<n { y[c] += v * x[c] }
                j += 1
            }
        }
        #endif
    }

    @inline(__always)
    private static func shift(_ o: Floats, by c: Floats, rows: Int, width: Int) {
        for r in 0..<rows { let y = o + r * width; for i in 0..<width { y[i] += c[i] } }
    }

    private func conv(_ op: Op) {
        let d = op.d!, a = at[op.a], w = at[op.b!], o = at[op.o]
        let (inC, inH, inW, outC, outH, outW) = (d[0], d[1], d[2], d[3], d[4], d[5])
        let (kH, kW, sH, sW, top, left, groups) = (d[6], d[7], d[8], d[9], d[10], d[11], d[12])
        let area = outH * outW, perIn = inC / groups, perOut = outC / groups
        // The outputs in a row whose input column is inside the picture, for a filter column.
        func columns(_ x: Int) -> Range<Int> {
            let shift = left - x        // input column = out * sW - shift
            let low = max(0, shift > 0 ? (shift + sW - 1) / sW : 0), high = min(outW, (inW - 1 + shift) >= 0 ? (inW - 1 + shift) / sW + 1 : 0)
            return low..<max(low, high)
        }
        if perIn == 1, perOut == 1 {
            o.update(repeating: 0, count: outC * area)
            for c in 0..<outC {
                for y in 0..<kH {
                    for x in 0..<kW {
                        let v = w[(c * kH + y) * kW + x], cols = columns(x)
                        for r in 0..<outH {
                            let row = r * sH - top + y
                            guard row >= 0, row < inH, !cols.isEmpty else { continue }
                            let to = o + (c * outH + r) * outW, from = a + (c * inH + row) * inW
                            if sW == 1 {
                                let f = from + (x - left + cols.lowerBound), t = to + cols.lowerBound
                                for i in 0..<cols.count { t[i] += v * f[i] }
                            } else {
                                for i in cols { to[i] += v * from[i * sW - left + x] }
                            }
                        }
                    }
                }
            }
        } else {
            for g in 0..<groups {
                let part = a + g * perIn * inH * inW
                var from = part
                if !(kH == 1 && kW == 1 && sH == 1 && sW == 1 && top == 0 && left == 0) {
                    // Lay out what each filter weight sees, one row per weight.
                    from = scratch
                    var line = scratch
                    for c in 0..<perIn {
                        for y in 0..<kH {
                            for x in 0..<kW {
                                let cols = columns(x)
                                line.update(repeating: 0, count: area)
                                for r in 0..<outH {
                                    let row = r * sH - top + y
                                    guard row >= 0, row < inH else { continue }
                                    let f = part + (c * inH + row) * inW, t = line + r * outW
                                    for i in cols { t[i] = f[i * sW - left + x] }
                                }
                                line += area
                            }
                        }
                    }
                }
                Self.product(w + g * perOut * perIn * kH * kW, from, o + g * perOut * area, perOut, perIn * kH * kW, area)
            }
        }
        if let c = op.c, c >= 0 {
            let b = at[c]
            for k in 0..<outC { let y = o + k * area, v = b[k]; for i in 0..<area { y[i] += v } }
        }
    }

    /// ONNX's GRU with linear_before_reset = 1, one or two ways.
    private func gru(_ op: Op) {
        let d = op.d!, (seq, batch, wide, h, ways) = (d[0], d[1], d[2], d[3], d[4])
        let x = at[op.a], cell = batch * h
        let fromX = scratch, state = fromX + seq * batch * 3 * h, fromH = state + cell, gates = fromH + 3 * cell
        for way in 0..<ways {
            let b = at[op.c!] + way * 6 * h, rb = b + 3 * h
            Self.product(x, at[op.b!] + way * wide * 3 * h, fromX, seq * batch, wide, 3 * h)
            Self.shift(fromX, by: b, rows: seq * batch, width: 3 * h)
            if let s = op.start, s >= 0 { state.update(from: at[s] + way * cell, count: cell) }
            else { state.update(repeating: 0, count: cell) }
            for step in 0..<seq {
                let t = way == 0 ? step : seq - 1 - step
                Self.product(state, at[op.r!] + way * h * 3 * h, fromH, batch, h, 3 * h)
                Self.shift(fromH, by: rb, rows: batch, width: 3 * h)
                for k in 0..<batch {
                    // In a row: update gate, reset gate, new content.
                    let i = fromX + (t * batch + k) * 3 * h, r = fromH + k * 3 * h, s = state + k * h
                    for j in 0..<2 * h { r[j] += i[j] }
                    Self.sigmoid(r, r, 2 * h)
                    for j in 0..<h { gates[j] = i[2 * h + j] + r[h + j] * r[2 * h + j] }
                    Self.tanh(gates, gates, h)
                    for j in 0..<h { s[j] = (1 - r[j]) * gates[j] + r[j] * s[j] }
                }
                if op.o >= 0 { (at[op.o] + (t * ways + way) * cell).update(from: state, count: cell) }
            }
            if let l = op.last, l >= 0 { (at[l] + way * cell).update(from: state, count: cell) }
        }
    }
}
