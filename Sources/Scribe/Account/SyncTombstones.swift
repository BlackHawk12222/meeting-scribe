// SyncTombstones.swift (0.8.1)
// "Deleted stays deleted" for the synced lists. 0.8.0 unioned the lists, so a word or a
// correction deleted on one Mac came back from the cloud (or from another Mac) on the next sync.
//
// How: at the start of a sync, this Mac compares each list with what it had after its last sync
// (a snapshot of the item keys). An item that is gone was deleted here → a tombstone
// (key → time). An item that is new here (or re-added after a deletion) → a "revived" mark.
// Both maps travel inside the sealed item (key "_tombstones") and are merged by the newest time.
// An item is dead when its newest deletion is newer than its newest re-add; dead items are taken
// out of the merged list and never added back from the cloud.
//
// Kinds: dictionary (key = the heard words, lowercased), vocabulary (the word, lowercased),
// learned_fixes (the learned item's id). Fix-up rules already stay gone through the block list.
// A 0.8.0 Mac ignores "_tombstones" (it can still upload a deleted item; this Mac drops it again).

import Foundation

struct SyncTombstones: Codable, Equatable {
    var deleted: [String: Double] = [:]      // item key → deleted at (seconds since 1970)
    var revived: [String: Double] = [:]      // item key → (re-)added at

    static let payloadKey = "_tombstones"
    static let kinds: [SyncKind] = [.dictionary, .vocabulary, .learned_fixes]
    /// Kept per map (the oldest are dropped first).
    static let maxEntries = 5_000

    static func storeKey(_ k: SyncKind) -> String { "syncTombstones.\(k.rawValue)" }
    static func snapshotKey(_ k: SyncKind) -> String { "syncSnapshot.\(k.rawValue)" }

    func isDead(_ key: String) -> Bool {
        guard let d = deleted[key] else { return false }
        return d > (revived[key] ?? -1)
    }

    /// Newest time per key from both.
    func merged(with o: SyncTombstones) -> SyncTombstones {
        var out = self
        for (k, t) in o.deleted { out.deleted[k] = max(out.deleted[k] ?? t, t) }
        for (k, t) in o.revived { out.revived[k] = max(out.revived[k] ?? t, t) }
        return out.trimmed()
    }

    func trimmed() -> SyncTombstones {
        func cap(_ m: [String: Double]) -> [String: Double] {
            guard m.count > Self.maxEntries else { return m }
            return Dictionary(uniqueKeysWithValues: m.sorted { $0.value > $1.value }.prefix(Self.maxEntries).map { ($0.key, $0.value) })
        }
        return SyncTombstones(deleted: cap(deleted), revived: cap(revived))
    }

    // MARK: Storage

    static func load(_ k: SyncKind, defaults: UserDefaults) -> SyncTombstones {
        guard let d = defaults.data(forKey: storeKey(k)) else { return SyncTombstones() }
        return (try? JSONDecoder().decode(SyncTombstones.self, from: d)) ?? SyncTombstones()
    }

    func save(_ k: SyncKind, defaults: UserDefaults) {
        if let d = try? JSONEncoder().encode(self) { defaults.set(d, forKey: Self.storeKey(k)) }
    }

    var data: Data { (try? JSONEncoder().encode(self)) ?? Data() }
    static func from(_ any: Any?) -> SyncTombstones {
        guard let d = any as? Data else { return SyncTombstones() }
        return (try? JSONDecoder().decode(SyncTombstones.self, from: d)) ?? SyncTombstones()
    }

    // MARK: Item keys per kind

    static func keys(_ k: SyncKind, defaults: UserDefaults) -> Set<String> {
        switch k {
        case .dictionary:
            return Set((defaults.array(forKey: DictionaryReplacements.key) as? [[String]] ?? []).compactMap { $0.first?.lowercased() })
        case .vocabulary:
            return Set((defaults.stringArray(forKey: Vocabulary.key) ?? Vocabulary.defaults).map { $0.lowercased() })
        case .learned_fixes:
            let items = defaults.data(forKey: FixLearner.itemsKey).flatMap { try? JSONDecoder().decode([LearnedFix].self, from: $0) } ?? []
            return Set(items.map { $0.id.uuidString })
        default:
            return []
        }
    }

    /// Start of a sync: what was deleted or added on this Mac since its last sync.
    static func recordLocalChanges(defaults: UserDefaults, now: Date = Date()) {
        let t = now.timeIntervalSince1970
        for k in kinds {
            let current = keys(k, defaults: defaults)
            guard let before = (defaults.stringArray(forKey: snapshotKey(k)).map { Set($0) }) else { continue }   // first sync: nothing to compare
            var tomb = load(k, defaults: defaults)
            for gone in before.subtracting(current) { tomb.deleted[gone] = t }
            for added in current.subtracting(before) { tomb.revived[added] = t }
            tomb.trimmed().save(k, defaults: defaults)
        }
    }

    /// End of a sync: remember what this Mac has now.
    static func snapshot(defaults: UserDefaults) {
        for k in kinds { defaults.set(Array(keys(k, defaults: defaults)).sorted(), forKey: snapshotKey(k)) }
    }
}
