import Foundation

/// GitHub public pre-releases are opt-in. Stable clients still use /releases/latest.
enum UpdateChannel {
    struct Tag: Comparable {
        let version: String
        let parts: [Int]
        let beta: Int?

        init?(_ raw: String, prerelease: Bool) {
            guard raw.hasPrefix("v") else { return nil }
            let split = raw.dropFirst().split(separator: "-", omittingEmptySubsequences: false)
            guard let first = split.first else { return nil }
            let core = String(first)
            let fields = core.split(separator: ".", omittingEmptySubsequences: false)
            let numbers = fields.compactMap { Int($0) }
            guard (2...4).contains(fields.count), fields.count == numbers.count,
                  numbers.allSatisfy({ $0 >= 0 }), fields.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isASCII && $0.isNumber } }) else { return nil }
            if prerelease {
                guard split.count == 2, split[1].hasPrefix("beta."),
                      let n = Int(split[1].dropFirst(5)), n > 0,
                      split[1] == "beta.\(n)" else { return nil }
                beta = n
            } else {
                guard split.count == 1 else { return nil }
                beta = nil
            }
            version = core
            parts = numbers + Array(repeating: 0, count: 4 - numbers.count)
        }

        static func == (a: Self, b: Self) -> Bool { a.parts == b.parts && a.beta == b.beta }

        static func < (a: Self, b: Self) -> Bool {
            if a.parts != b.parts { return a.parts.lexicographicallyPrecedes(b.parts) }
            switch (a.beta, b.beta) {
            case let (x?, y?): return x < y
            case (_?, nil): return true // GA of the same marketing version replaces beta
            default: return false
            }
        }
    }

    static func isNewer(tag: String, beta: Int?, installed: String, installedBeta: Int?) -> Bool {
        let suffix = installedBeta.map { "-beta.\($0)" } ?? ""
        guard let offered = Tag(tag, prerelease: beta != nil),
              let current = Tag("v" + installed + suffix, prerelease: installedBeta != nil) else { return false }
        return offered > current
    }

    static func assetIsAllowed(url: URL, tag: String, name: String) -> Bool {
        url.scheme == "https" && url.host == "github.com" && url.port == nil &&
            url.user == nil && url.password == nil && url.query == nil && url.fragment == nil &&
            url.path == "/BlackHawk12222/meeting-scribe/releases/download/\(tag)/\(name)"
    }
}
