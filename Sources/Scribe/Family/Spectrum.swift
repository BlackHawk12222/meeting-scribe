// Spectrum.swift
// How loud each of 23 pitch bands is, 62 times a second. MicProfile.swift judges voices with it.
// training/mic_rule.py measures the same way: change both together.

import Foundation

struct Spectrum: Sendable {
    static let fft = 512, hop = 256
    static let edges: [Float] = [0, 60, 100, 150, 200, 300, 400, 510, 630, 770, 920, 1080, 1270, 1480, 1720, 2000,
                                 2320, 2700, 3150, 3700, 4400, 5300, 6400, 8000]
    static let bands: [Range<Int>] = zip(edges, edges.dropFirst()).map { lo, hi in
        let bin: Float = 16_000 / Float(fft), a = Int((lo / bin).rounded(.up))
        return a..<max(a + 1, Int((hi / bin).rounded(.up)))
    }
    private static let window: [Float] = (0..<fft).map { 0.5 - 0.5 * cos(2 * .pi * Float($0) / Float(fft)) }
    private static let twiddle: [(Float, Float)] = (0..<fft / 2).map {
        let a = -2 * Double.pi * Double($0) / Double(fft)
        return (Float(cos(a)), Float(sin(a)))
    }

    /// Per frame: mean power of each band, and the frame's loudness in dB.
    private(set) var power: [[Float]] = []
    private(set) var loudness: [Float] = []
    private var pending: [Float] = []
    private var re = [Float](repeating: 0, count: fft), im = [Float](repeating: 0, count: fft)

    init() {}
    init(_ x: [Float]) {
        add(x)
        if power.isEmpty { add([Float](repeating: 0, count: Self.fft - x.count)) }
    }

    /// More sound, in any piece size.
    mutating func add(_ x: [Float]) {
        pending += x
        var at = 0
        while pending.count - at >= Self.fft {
            frame(at)
            at += Self.hop
        }
        pending.removeFirst(at)
    }

    /// One windowed frame through a radix-2 FFT.
    private mutating func frame(_ at: Int) {
        let n = Self.fft
        var j = 0
        for i in 0..<n {
            re[j] = pending[at + i] * Self.window[i]
            im[j] = 0
            var m = n >> 1
            while m >= 1, j & m != 0 { j ^= m; m >>= 1 }
            j |= m
        }
        var size = 2
        while size <= n {
            let half = size / 2, step = n / size
            var k = 0
            while k < n {
                for i in 0..<half {
                    let (c, s) = Self.twiddle[i * step], a = k + i, b = a + half
                    let tr = re[b] * c - im[b] * s, ti = re[b] * s + im[b] * c
                    re[b] = re[a] - tr; im[b] = im[a] - ti
                    re[a] += tr; im[a] += ti
                }
                k += size
            }
            size *= 2
        }
        var all: Float = 0
        let row = Self.bands.map { r -> Float in
            var s: Float = 0
            for k in r { s += re[k] * re[k] + im[k] * im[k] }
            all += s
            return s / Float(n) / Float(r.count)
        }
        all += re[n / 2] * re[n / 2] + im[n / 2] * im[n / 2]        // the last bin is in no band
        power.append(row)
        loudness.append(10 * log10(all / Float(n) / Float(n / 2 + 1) + 1e-10))
    }

    /// The value a fraction `p` of the way up (between two values: a mix of them).
    static func percentile(_ x: [Float], _ p: Float) -> Float {
        guard !x.isEmpty else { return 0 }
        let s = x.sorted(), at = Float(s.count - 1) * p, k = Int(at)
        return k + 1 < s.count ? s[k] + (at - Float(k)) * (s[k + 1] - s[k]) : s[k]
    }
}
