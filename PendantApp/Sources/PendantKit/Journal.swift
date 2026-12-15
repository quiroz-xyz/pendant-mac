import Foundation

/// The sync journal: every message from the pendant is appended here the
/// moment it arrives, because the pendant deletes a page once it has been
/// acknowledged. Format: [4-byte little-endian length][message bytes], repeated.
/// (The same format pendant_drain.py writes.)
public final class JournalWriter {
    private let handle: FileHandle
    public let url: URL

    public init(url: URL) throws {
        self.url = url
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
    }

    public func append(_ message: Data) throws {
        var record = withUnsafeBytes(of: UInt32(message.count).littleEndian) { Data($0) }
        record.append(message)
        try handle.write(contentsOf: record)
    }

    public func close() throws {
        try handle.synchronize()
        try handle.close()
    }
}

public enum Journal {
    /// All complete messages in a journal. A truncated last record (a crash
    /// in the middle of a write) is dropped.
    public static func messages(in url: URL) throws -> [Data] {
        let data = try Data(contentsOf: url)
        var out: [Data] = []
        var pos = 0
        while pos + 4 <= data.count {
            let n = Int(data[pos]) | Int(data[pos + 1]) << 8 | Int(data[pos + 2]) << 16 | Int(data[pos + 3]) << 24
            pos += 4
            guard pos + n <= data.count else { break }
            out.append(data.subdata(in: pos..<(pos + n)))
            pos += n
        }
        return out
    }
}
