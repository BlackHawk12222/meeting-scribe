// SelfTestStoreRecovery.swift
// `--suite targeted`: a damaged saved list must never wipe the user's data (Store.readList).
// Before, one unreadable meeting made meetings.json load as an empty list, and the next save
// (any dictation) wrote that empty list over the file. Temp folder only, no user data.
//   one bad entry   → the other meetings still load, the original file is kept as a backup
//   save + reload   → the good meetings stay, the backup is untouched
//   whole file bad  → nothing loads, the original bytes are kept, saving doesn't destroy them
//   voices          → the same for voices.json (trained voices)
//   clean file      → no backup made
//   delete          → a meeting with an empty audio name can't delete the Audio folder

import Foundation

extension SelfTest {
    @MainActor static func storeRecoveryTest() -> ([String: Any], [String]) {
        var fail: [String] = []
        var r: [String: Any] = [:]
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("st-store-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tmp) }
        let meetingsURL = tmp.appendingPathComponent("meetings.json")
        func backups(_ prefix: String) -> [URL] {
            ((try? fm.contentsOfDirectory(at: tmp, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.lastPathComponent.hasPrefix(prefix + ".unreadable-") }
        }

        // Three good meetings and one person on disk.
        let s = Store(folder: tmp)
        for t in ["One", "Two", "Three"] {
            _ = s.addMeeting(audioURL: tmp.appendingPathComponent("\(t).wav"), duration: 60, title: t)
        }
        s.people.append(Person(name: "Alex"))
        s.save(); Store.flushSaves()
        let clean = Store(folder: tmp)
        if clean.meetings.count != 3 { fail.append("store: clean reload has \(clean.meetings.count) meetings, not 3") }
        if !backups("meetings").isEmpty { fail.append("store: a clean file made a backup") }

        // One damaged meeting.
        guard let data = try? Data(contentsOf: meetingsURL),
              var rows = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]], rows.count == 3 else {
            fail.append("store: couldn't read the test meetings.json")
            return (r, fail)
        }
        rows[1]["status"] = "not-a-status"
        let damaged = try! JSONSerialization.data(withJSONObject: rows)
        try? damaged.write(to: meetingsURL)
        let partial = Store(folder: tmp)
        r["one_bad_entry_loaded"] = partial.meetings.count
        if partial.meetings.count != 2 { fail.append("store: one bad meeting → \(partial.meetings.count) loaded, want the other 2") }
        let b1 = backups("meetings")
        if b1.count != 1 || (try? Data(contentsOf: b1[0])) != damaged { fail.append("store: the damaged file wasn't kept as a backup (\(b1.count))") }
        partial.save(); Store.flushSaves()
        let after = Store(folder: tmp)
        if after.meetings.map(\.title).sorted() != ["One", "Three"] { fail.append("store: after save → \(after.meetings.map(\.title))") }
        if backups("meetings").count != 1 { fail.append("store: a clean reload made another backup") }

        // The whole file damaged.
        let garbage = Data("{ not json".utf8)
        try? garbage.write(to: meetingsURL)
        let broken = Store(folder: tmp)
        if !broken.meetings.isEmpty { fail.append("store: garbage file loaded meetings") }
        broken.save(); Store.flushSaves()
        let kept = backups("meetings").contains { (try? Data(contentsOf: $0)) == garbage }
        r["garbage_kept_after_save"] = kept
        if !kept { fail.append("store: the unreadable file's bytes were lost after a save") }

        // Voices (trained voices are the hardest to get back).
        let voicesURL = tmp.appendingPathComponent("voices.json")
        try? Data("[{\"broken\": true}]".utf8).write(to: voicesURL)
        let v = Store(folder: tmp)
        if !v.people.isEmpty { fail.append("store: broken voice entry loaded") }
        if backups("voices").count != 1 { fail.append("store: voices.json wasn't backed up") }

        // Deleting a meeting whose audio name is empty must not delete the Audio folder.
        let d = Store(folder: tmp)
        let keep = d.audioFolder.appendingPathComponent("other.wav")
        try? Data([1, 2, 3]).write(to: keep)
        let odd = d.addMeeting(audioURL: tmp.appendingPathComponent("x.wav"), duration: 5, title: "Odd")
        if let i = d.index(of: odd.id) { d.meetings[i].audioFileName = "" }
        d.deleteMeeting(odd.id)
        r["empty_audio_name_delete_kept_folder"] = fm.fileExists(atPath: keep.path)
        if !fm.fileExists(atPath: keep.path) { fail.append("store: deleting a meeting with no audio name removed other recordings") }

        log("store recovery: \(fail.isEmpty ? "PASS" : "FAIL \(fail)")")
        return (r, fail)
    }
}
