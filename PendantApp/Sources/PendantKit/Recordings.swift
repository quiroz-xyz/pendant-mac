import Foundation

/// A recording filed in the library by a sync.
public struct RecordingInfo: Equatable {
    public var file: String
    public var start: String            // local time, yyyy-MM-dd'T'HH:mm:ss
    public var seconds: Double
    public var timeUncertain: Bool
    public var pages: [UInt32]          // first and last storage page
    public var sourceJournal: String
    public var url: URL
}

/// Turns a sync journal into recordings in the library. Same rules as
/// pendant_drain.py: audio stays in one recording while it is continuous.
public enum RecordingDecoder {
    static let gapMs: Int64 = 30_000              // a longer pause starts a new recording
    static let plausibleMs: UInt64 = 1_600_000_000_000   // below this the pendant's clock was not set
    static let minSeconds = 1.0
    static let frameMs = 20.0

    private final class Open {
        let tmpURL: URL
        let writer: OggOpusWriter
        var firstTs: UInt64 = 0
        var lastTs: UInt64 = 0
        var minPage = UInt32.max
        var maxPage = UInt32.min
        init(tmpURL: URL) throws {
            self.tmpURL = tmpURL
            writer = try OggOpusWriter(url: tmpURL)
        }
        var seconds: Double { Double(writer.packetCount) * RecordingDecoder.frameMs / 1000 }
    }

    public static func decode(journal: URL, library: URL, now: Date = Date()) throws -> [RecordingInfo] {
        let fm = FileManager.default
        let stem = journal.deletingPathExtension().lastPathComponent
        let tmpDir = library.appendingPathComponent("raw").appendingPathComponent(stem + ".tmp")
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)

        var recordings: [Open] = []
        var current: Open?
        var previousUptime: UInt64?
        var previousTs: UInt64?

        for message in try Journal.messages(in: journal) {
            guard let parsed = try? PendantMessage.decode(message),
                  let buffer = parsed.storageBuffer,
                  buffer.ingestType == 1 || buffer.ingestType == 2,
                  !buffer.flashPage.isEmpty,
                  let page = try? FlashPage.decode(buffer.flashPage) else { continue }

            for packet in page.opusPackets {
                var contiguous = false
                if current != nil {
                    if let up = previousUptime, page.bootUptimeMs >= up,
                       Int64(page.bootUptimeMs - up) <= gapMs {
                        contiguous = true            // same boot, no long pause
                    } else if let ts = previousTs, page.absoluteTimestampMs >= ts,
                              Int64(page.absoluteTimestampMs - ts) <= gapMs {
                        contiguous = true            // rebooted, but the wall clock is continuous
                    }
                }
                if !contiguous {
                    let name = String(format: "rec%04d.opus", recordings.count)
                    let open = try Open(tmpURL: tmpDir.appendingPathComponent(name))
                    recordings.append(open)
                    current = open
                }
                guard let rec = current else { continue }
                try rec.writer.add(packet)
                if rec.firstTs == 0 { rec.firstTs = page.absoluteTimestampMs }
                rec.lastTs = page.absoluteTimestampMs
                rec.minPage = min(rec.minPage, buffer.index)
                rec.maxPage = max(rec.maxPage, buffer.index)
                previousUptime = page.bootUptimeMs
                previousTs = page.absoluteTimestampMs
            }
        }

        let dayFormat = DateFormatter()
        dayFormat.locale = Locale(identifier: "en_US_POSIX")
        dayFormat.dateFormat = "yyyy-MM-dd"
        let timeFormat = DateFormatter()
        timeFormat.locale = Locale(identifier: "en_US_POSIX")
        timeFormat.dateFormat = "HHmmss"
        let isoFormat = DateFormatter()
        isoFormat.locale = Locale(identifier: "en_US_POSIX")
        isoFormat.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"

        var results: [RecordingInfo] = []
        for rec in recordings {
            try rec.writer.close()
            if rec.seconds < minSeconds {
                try? fm.removeItem(at: rec.tmpURL)
                continue
            }
            // The pendant's clock can be stale at the start of a recording (a
            // sync corrects it), so trust the last timestamp and count back.
            var uncertain = false
            let startMs: Int64
            if rec.lastTs > plausibleMs {
                startMs = Int64(rec.lastTs) - Int64(rec.seconds * 1000)
            } else if rec.firstTs > plausibleMs {
                startMs = Int64(rec.firstTs)
            } else {
                startMs = Int64(now.timeIntervalSince1970 * 1000)
                uncertain = true
            }
            let start = Date(timeIntervalSince1970: Double(startMs) / 1000)

            let dayDir = library.appendingPathComponent("audio").appendingPathComponent(dayFormat.string(from: start))
            try fm.createDirectory(at: dayDir, withIntermediateDirectories: true)
            let base = timeFormat.string(from: start)
            var dest = dayDir.appendingPathComponent("\(base).opus")
            var n = 1
            while fm.fileExists(atPath: dest.path) {
                n += 1
                dest = dayDir.appendingPathComponent("\(base)-\(n).opus")
            }
            try fm.moveItem(at: rec.tmpURL, to: dest)

            let info = RecordingInfo(file: dest.lastPathComponent,
                                     start: isoFormat.string(from: start),
                                     seconds: (rec.seconds * 10).rounded() / 10,
                                     timeUncertain: uncertain,
                                     pages: [rec.minPage, rec.maxPage],
                                     sourceJournal: journal.lastPathComponent,
                                     url: dest)
            let sidecar: [String: Any] = [
                "file": info.file, "start": info.start, "seconds": info.seconds,
                "time_uncertain": info.timeUncertain, "pages": info.pages.map { Int($0) },
                "source_journal": info.sourceJournal,
            ]
            let json = try JSONSerialization.data(withJSONObject: sidecar, options: [.prettyPrinted, .sortedKeys])
            try json.write(to: dest.deletingPathExtension().appendingPathExtension("json"))
            results.append(info)
        }

        try? fm.removeItem(at: tmpDir)
        // Mark the journal as decoded so recovery skips it.
        let stamp = isoFormat.string(from: now)
        try stamp.write(to: journal.deletingPathExtension().appendingPathExtension("done"),
                        atomically: true, encoding: .utf8)
        return results
    }
}
