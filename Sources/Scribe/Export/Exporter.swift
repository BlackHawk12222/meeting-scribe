// Exporter.swift
// Turns a meeting into .txt, .srt (subtitles), Markdown notes or (0.9) a PDF.
// 0.9 Markdown is written to paste cleanly into Notion (and any Markdown editor): headings,
// bullets, "- [ ]" to-dos, **bold** names, no code spans, no HTML, no empty placeholder items,
// and transcript text escaped so a line that starts with "#" or "-" stays plain text.
// No Notion API: you paste it (Copy as Markdown) or import the .md file.
// The PDF is laid out with Core Text on US Letter pages, on this Mac.

import AppKit
import CoreText
import Foundation

enum ExportFormat: String, CaseIterable, Identifiable {
    case txt, srt, md, pdf
    var id: String { rawValue }
    /// 0.9.1.0: PDF and Markdown export are part of Pro (.txt and .srt stay free).
    var needsPro: Bool { self == .pdf || self == .md }
    var label: String {
        switch self {
        case .txt: return "Plain text (.txt)"
        case .srt: return "Subtitles (.srt)"
        case .md: return "Markdown (.md, pastes into Notion)"
        case .pdf: return "PDF (.pdf)"
        }
    }
}

enum Exporter {
    /// 83.5 -> "00:01:23"
    static func clock(_ t: Double) -> String {
        let s = Int(t.rounded(.down))
        return String(format: "%02d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
    }

    /// 83.5 -> "00:01:23,500" (SRT wants a comma before the milliseconds)
    static func srtClock(_ t: Double) -> String {
        let ms = Int((t * 1000).rounded())
        return String(format: "%02d:%02d:%02d,%03d", ms / 3_600_000, (ms % 3_600_000) / 60_000,
                      (ms % 60_000) / 1000, ms % 1000)
    }

    /// Text that must stay plain in Markdown: inline marks escaped, and a line that would start a
    /// heading, list, quote or numbered item gets a backslash in front.
    static func mdEscape(_ s: String) -> String {
        var t = s.replacingOccurrences(of: "\\", with: "\\\\")
        for ch in ["*", "_", "`", "[", "]", "<", ">", "|"] { t = t.replacingOccurrences(of: ch, with: "\\" + ch) }
        t = t.replacingOccurrences(of: "\n", with: " ")
        if let f = t.first, "#-+".contains(f) { t = "\\" + t }
        if t.range(of: #"^\d+\."#, options: .regularExpression) != nil, let dot = t.firstIndex(of: ".") {
            t.replaceSubrange(dot...dot, with: "\\.")
        }
        return t
    }

    static func render(_ m: Meeting, format: ExportFormat, name: (String) -> String) -> String {
        // 0.9.2: Background speakers (announcers, ignored voices…) are left out of every export.
        let m = m.foreground()
        switch format {
        case .txt:
            var out = "\(m.title)\n\(m.date.formatted(date: .long, time: .shortened))\n\n"
            for u in m.utterances {
                out += "[\(clock(u.start))] \(name(u.speakerKey)): \(u.text)\n"
            }
            return out

        case .srt:
            var out = ""
            for (n, u) in m.utterances.enumerated() {
                out += "\(n + 1)\n\(srtClock(u.start)) --> \(srtClock(max(u.end, u.start + 0.5)))\n"
                out += "\(name(u.speakerKey)): \(u.text)\n\n"
            }
            return out

        case .md, .pdf:
            return markdown(m, name: name)
        }
    }

    /// 0.9: Notion-friendly Markdown.
    static func markdown(_ m: Meeting, name: (String) -> String) -> String {
        let m = m.foreground()
        var out = "# \(mdEscape(m.title))\n\n"
        out += "\(m.date.formatted(date: .long, time: .shortened)) · \(clock(m.duration)) long\n\n"
        if let n = m.notes {
            out += "## Summary\n\n\(mdEscape(n.summary))\n\n"
            if !n.keyPoints.isEmpty {
                out += "## Key points\n\n"
                for p in n.keyPoints { out += "- \(mdEscape(p))\n" }
                out += "\n"
            }
            if let ds = n.decisions, !ds.isEmpty {
                out += "## Decisions\n\n"
                for d in ds { out += "- \(mdEscape(d))\n" }
                out += "\n"
            }
            out += "## Action items\n\n"
            if n.actionItems.isEmpty { out += "Nothing to follow up on.\n" }
            for a in n.actionItems { out += "- [\(a.done ? "x" : " ")] \(mdEscape(a.task)) — **\(mdEscape(a.owner))**\n" }
            out += "\nNotes by \(n.method == .appleIntelligence ? "Apple Intelligence (on-device)" : "Scribe quick notes (no AI)").\n\n"
        }
        if !m.clusters.isEmpty {
            out += "## Who talked\n\n"
            let total = max(m.clusters.reduce(0) { $0 + $1.talkSeconds }, 1)
            for c in m.clusters {
                let pct = Int((c.talkSeconds / total * 100).rounded())
                out += "- **\(mdEscape(name(c.key)))**\(c.isCall == true ? " (call)" : "") – \(clock(c.talkSeconds)) (\(pct)%)\n"
            }
            out += "\n"
        }
        out += "## Transcript\n\n"
        if m.utterances.isEmpty { out += "No transcript.\n" }
        for u in m.utterances {
            out += "**\(mdEscape(name(u.speakerKey)))** (\(clock(u.start))): \(mdEscape(u.text))\n\n"
        }
        return out
    }

    // MARK: - PDF (0.9)

    static let pageSize = CGSize(width: 612, height: 792)     // US Letter, points
    static let margin: CGFloat = 54

    private static func attrs(_ size: CGFloat, _ weight: NSFont.Weight = .regular, color: NSColor = NSColor(srgbRed: 0x14 / 255, green: 0x14 / 255, blue: 0x16 / 255, alpha: 1),
                              before: CGFloat = 0, after: CGFloat = 4) -> [NSAttributedString.Key: Any] {
        let p = NSMutableParagraphStyle()
        p.paragraphSpacingBefore = before
        p.paragraphSpacing = after
        p.lineHeightMultiple = 1.15
        return [.font: NSFont.systemFont(ofSize: size, weight: weight),
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): color.cgColor,
                .foregroundColor: color,
                .paragraphStyle: p]
    }

    /// The meeting as styled text (title, notes, decisions, to-dos, who talked, transcript).
    static func attributed(_ m: Meeting, name: (String) -> String) -> NSAttributedString {
        let s = NSMutableAttributedString()
        let grey = NSColor(srgbRed: 0x6B / 255, green: 0x6B / 255, blue: 0x73 / 255, alpha: 1)
        func add(_ t: String, _ a: [NSAttributedString.Key: Any]) { s.append(NSAttributedString(string: t + "\n", attributes: a)) }
        func heading(_ t: String) { add(t, attrs(14, .semibold, before: 14, after: 6)) }
        add(m.title, attrs(22, .bold, after: 4))
        add("\(m.date.formatted(date: .long, time: .shortened)) · \(clock(m.duration)) long", attrs(10.5, color: grey, after: 10))
        if let n = m.notes {
            heading("Summary")
            add(n.summary, attrs(11))
            if !n.keyPoints.isEmpty {
                heading("Key points")
                for p in n.keyPoints { add("•  " + p, attrs(11, after: 3)) }
            }
            if let ds = n.decisions, !ds.isEmpty {
                heading("Decisions")
                for d in ds { add("•  " + d, attrs(11, after: 3)) }
            }
            heading("Action items")
            if n.actionItems.isEmpty { add("Nothing to follow up on.", attrs(11, color: grey)) }
            for a in n.actionItems { add("\(a.done ? "☑" : "☐")  \(a.task) — \(a.owner)", attrs(11, after: 3)) }
        }
        if !m.clusters.isEmpty {
            heading("Who talked")
            let total = max(m.clusters.reduce(0) { $0 + $1.talkSeconds }, 1)
            for c in m.clusters {
                add("•  \(name(c.key))\(c.isCall == true ? " (call)" : "") – \(clock(c.talkSeconds)) (\(Int((c.talkSeconds / total * 100).rounded()))%)",
                    attrs(11, after: 3))
            }
        }
        heading("Transcript")
        for u in m.utterances {
            let line = NSMutableAttributedString(string: "\(name(u.speakerKey))  ", attributes: attrs(10.5, .semibold, after: 6))
            line.append(NSAttributedString(string: clock(u.start) + "  ", attributes: attrs(9.5, color: grey, after: 6)))
            line.append(NSAttributedString(string: u.text + "\n", attributes: attrs(10.5, after: 6)))
            s.append(line)
        }
        return s
    }

    /// A paginated PDF (US Letter, 0.75 in margins, page numbers). Empty data only if Core
    /// Graphics can't make a PDF context.
    static func pdf(_ m: Meeting, name: (String) -> String) -> Data {
        let text = attributed(m.foreground(), name: name)
        let data = NSMutableData()
        var box = CGRect(origin: .zero, size: pageSize)
        let info: [CFString: Any] = [kCGPDFContextTitle: m.title, kCGPDFContextCreator: "Scribe"]
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let ctx = CGContext(consumer: consumer, mediaBox: &box, info as CFDictionary) else { return Data() }
        let setter = CTFramesetterCreateWithAttributedString(text as CFAttributedString)
        let body = CGRect(x: margin, y: margin + 18, width: pageSize.width - 2 * margin, height: pageSize.height - 2 * margin - 18)
        var pos = 0
        var page = 0
        repeat {
            ctx.beginPDFPage(nil)
            let frame = CTFramesetterCreateFrame(setter, CFRange(location: pos, length: 0), CGPath(rect: body, transform: nil), nil)
            CTFrameDraw(frame, ctx)
            page += 1
            let footer = NSAttributedString(string: "\(m.title) · page \(page)", attributes: attrs(8.5, color: .gray))
            let line = CTLineCreateWithAttributedString(footer as CFAttributedString)
            ctx.textPosition = CGPoint(x: margin, y: margin - 6)
            CTLineDraw(line, ctx)
            ctx.endPDFPage()
            let shown = CTFrameGetVisibleStringRange(frame).length
            if shown == 0 { break }
            pos += shown
        } while pos < text.length && page < 2_000
        ctx.closePDF()
        return data as Data
    }
}
