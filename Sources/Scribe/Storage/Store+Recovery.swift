// Store+Recovery.swift
// 0.8.5: if Scribe (or the Mac) crashes WHILE a meeting records, the audio is already on disk but
// the WAV header was never finished (macOS writes the sizes when the file is closed) and the
// meeting was never added to the list. At the next launch such a file is repaired (header sizes
// set from the real file length) and added as "Recovered meeting – …", which is then processed
// like any other recorded meeting. Only files with an UNFINISHED header count: a finished file
// that isn't in the list is left alone (it could be from a meeting you deleted in an old version).

import Foundation

extension Store {
    func recoverUnfinishedRecordings() {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: audioFolder.path) else { return }
        let known = Set(meetings.map(\.audioFileName))
        var added = 0
        for name in names.sorted() where name.hasPrefix("meeting_") && name.hasSuffix(".wav") && !known.contains(name) {
            if name.dropLast(4).contains(".") { continue }      // .call / .system / .mixed side files
            let url = audioFolder.appendingPathComponent(name)
            guard let layout = Self.wavLayout(url), !layout.finished,
                  let seconds = Self.repairWAV(url, layout), seconds >= 2 else { continue }
            let date = ((try? fm.attributesOfItem(atPath: url.path))?[.creationDate] as? Date) ?? Date()
            let f = DateFormatter()
            f.dateFormat = "EEE MMM d, h:mm a"
            let m = Meeting(title: "Recovered meeting – \(f.string(from: date))", date: date,
                            duration: seconds, audioFileName: name)
            meetings.insert(m, at: meetings.firstIndex(where: { $0.date < date }) ?? meetings.count)
            added += 1
        }
        guard added > 0 else { return }
        save()
        AppLog.log("meeting: recovered \(added) recording(s) cut off by a crash")
    }

    struct WAVLayout {
        var fileLength: Int
        var dataOffset: Int
        var riffSize: UInt32
        var dataSize: UInt32
        var sampleRate: UInt32
        var bytesPerFrame: Int
        /// The header's sizes agree with the file (it was closed properly).
        var finished: Bool { Int(riffSize) == fileLength - 8 && dataSize > 0 && Int(dataSize) <= fileLength - dataOffset }
    }

    nonisolated static func wavLayout(_ url: URL) -> WAVLayout? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        guard let end = try? h.seekToEnd(), end > 44, (try? h.seek(toOffset: 0)) != nil,
              let head = try? h.read(upToCount: Int(min(end, 65_536))) else { return nil }
        let b = [UInt8](head)
        func u16(_ o: Int) -> UInt16 { UInt16(b[o]) | UInt16(b[o + 1]) << 8 }
        func u32(_ o: Int) -> UInt32 { UInt32(b[o]) | UInt32(b[o + 1]) << 8 | UInt32(b[o + 2]) << 16 | UInt32(b[o + 3]) << 24 }
        func tag(_ o: Int) -> String { String(bytes: b[o..<(o + 4)], encoding: .ascii) ?? "" }
        guard b.count >= 12, tag(0) == "RIFF", tag(8) == "WAVE" else { return nil }
        var off = 12
        var rate: UInt32 = 0, channels: UInt16 = 0, bits: UInt16 = 0
        while off + 8 <= b.count {
            let id = tag(off), size = u32(off + 4)
            if id == "fmt ", off + 24 <= b.count {
                channels = u16(off + 10); rate = u32(off + 12); bits = u16(off + 22)
            }
            if id == "data" {
                guard rate > 0, channels > 0, bits >= 8 else { return nil }
                return WAVLayout(fileLength: Int(end), dataOffset: off + 8, riffSize: u32(4), dataSize: size,
                                 sampleRate: rate, bytesPerFrame: Int(channels) * Int(bits) / 8)
            }
            off += 8 + Int(size) + Int(size & 1)
        }
        return nil
    }

    /// Writes the real sizes into the header. Returns the audio length in seconds.
    nonisolated static func repairWAV(_ url: URL, _ l: WAVLayout) -> Double? {
        guard l.bytesPerFrame > 0 else { return nil }
        let frames = (l.fileLength - l.dataOffset) / l.bytesPerFrame
        let dataSize = UInt32(clamping: frames * l.bytesPerFrame)
        let riff = UInt32(clamping: l.dataOffset + Int(dataSize) - 8)
        guard let h = try? FileHandle(forUpdating: url) else { return nil }
        defer { try? h.close() }
        func le(_ v: UInt32) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
        do {
            try h.seek(toOffset: 4); try h.write(contentsOf: le(riff))
            try h.seek(toOffset: UInt64(l.dataOffset - 4)); try h.write(contentsOf: le(dataSize))
        } catch { return nil }
        return Double(frames) / Double(l.sampleRate)
    }
}
