import Foundation

/// Writes Opus packets into an Ogg Opus (.opus) file, one packet per page,
/// in the same layout pendant-cli produces.
public final class OggOpusWriter {
    private let handle: FileHandle
    private let serial: UInt32
    private var pageSequence: UInt32 = 0
    private var granule: Int64 = 0
    public private(set) var packetCount = 0

    /// Opus granule positions always count 48 kHz samples: 20 ms = 960.
    private static let samplesPerPacket: Int64 = 960

    public init(url: URL) throws {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        handle = try FileHandle(forWritingTo: url)
        serial = UInt32.random(in: 1...UInt32.max) | 1

        var head = Data("OpusHead".utf8)
        head.append(contentsOf: [1, 1])                         // version, mono
        head.append(Self.le(UInt16(0)))                         // pre-skip
        head.append(Self.le(UInt32(16_000)))                    // input sample rate (informational)
        head.append(Self.le(UInt16(0)))                         // output gain
        head.append(0)                                          // channel mapping family
        try writePage(head, first: true, last: false, granule: 0)

        let vendor = Data("pendant-mac".utf8)
        var tags = Data("OpusTags".utf8)
        tags.append(Self.le(UInt32(vendor.count)))
        tags.append(vendor)
        tags.append(Self.le(UInt32(0)))                         // no comments
        try writePage(tags, first: false, last: false, granule: 0)
    }

    public func add(_ packet: Data) throws {
        guard !packet.isEmpty else { return }
        granule += Self.samplesPerPacket
        packetCount += 1
        try writePage(packet, first: false, last: false, granule: granule)
    }

    public func close() throws {
        if granule > 0 {
            try writePage(Data(), first: false, last: true, granule: granule)   // end-of-stream page
        }
        try handle.close()
    }

    private func writePage(_ packet: Data, first: Bool, last: Bool, granule: Int64) throws {
        var segments: [UInt8] = []
        var n = packet.count
        while n >= 255 { segments.append(255); n -= 255 }
        segments.append(UInt8(n))

        var page = Data("OggS".utf8)
        page.append(0)                                           // version
        page.append((first ? 0x02 : 0) | (last ? 0x04 : 0))      // header type
        page.append(Self.le(UInt64(bitPattern: granule)))
        page.append(Self.le(serial))
        page.append(Self.le(pageSequence))
        page.append(Self.le(UInt32(0)))                          // checksum, filled in below
        page.append(UInt8(segments.count))
        page.append(contentsOf: segments)
        page.append(packet)
        let crc = Self.le(OggCRC.checksum(page))
        page.replaceSubrange(22..<26, with: crc)
        try handle.write(contentsOf: page)
        pageSequence += 1
    }

    private static func le<T: FixedWidthInteger>(_ value: T) -> Data {
        withUnsafeBytes(of: value.littleEndian) { Data($0) }
    }
}

/// Reads the Opus audio packets back out of an Ogg Opus file.
public enum OggOpusReader {
    public static func packets(in url: URL) throws -> [Data] {
        let data = try Data(contentsOf: url)
        var packets: [Data] = []
        var pos = 0
        var current = Data()
        var index = 0
        while pos + 27 <= data.count, data[pos] == 0x4F, data[pos + 1] == 0x67, data[pos + 2] == 0x67, data[pos + 3] == 0x53 {
            let segmentCount = Int(data[pos + 26])
            guard pos + 27 + segmentCount <= data.count else { break }
            var body = pos + 27 + segmentCount
            for s in 0..<segmentCount {
                let length = Int(data[pos + 27 + s])
                guard body + length <= data.count else { return packets }
                current.append(data.subdata(in: body..<(body + length)))
                body += length
                if length < 255 {                 // a short segment ends the packet
                    if index >= 2, !current.isEmpty { packets.append(current) }   // 0 and 1 are headers
                    index += 1
                    current = Data()
                }
            }
            pos = body
        }
        return packets
    }
}

/// The CRC-32 variant Ogg uses (polynomial 0x04C11DB7, not reflected).
enum OggCRC {
    private static let table: [UInt32] = (0..<256).map { i in
        var r = UInt32(i) << 24
        for _ in 0..<8 { r = (r & 0x8000_0000) != 0 ? (r << 1) ^ 0x04C1_1DB7 : r << 1 }
        return r
    }

    static func checksum(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0
        for byte in data { crc = (crc << 8) ^ table[Int(UInt8(truncatingIfNeeded: crc >> 24) ^ byte)] }
        return crc
    }
}
