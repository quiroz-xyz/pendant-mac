import Foundation

// The pendant's Bluetooth messages. Field numbers follow the protocol
// documented by pendant-cli (github.com/MAkcanca/pendant-cli), whose authors
// worked it out; this is a Swift port of the parts needed to sync audio.

/// Bluetooth identifiers of the pendant's service and characteristics.
public enum PendantUUID {
    public static let service = "632DE001-604C-446B-A80F-7963E950F3FB"
    public static let write = "632DE002-604C-446B-A80F-7963E950F3FB"    // phone -> pendant
    public static let notify = "632DE003-604C-446B-A80F-7963E950F3FB"   // pendant -> phone
    public static let batteryService = "180F"
    public static let batteryLevel = "2A19"
}

/// One Bluetooth packet. A message too big for one packet is split into
/// fragments that share an index and are numbered 0..<count.
public struct Fragment: Equatable {
    public var index: UInt32
    public var seq: UInt32
    public var count: UInt32
    public var payload: Data

    public func encoded() -> Data {
        var w = ProtoWriter()
        // Always written, even when zero, to match what the pendant expects.
        w.varint(field: 1, UInt64(index))
        w.varint(field: 2, UInt64(seq))
        w.varint(field: 3, UInt64(count))
        w.bytes(field: 4, payload)
        return w.data
    }

    public static func decode(_ data: Data) throws -> Fragment {
        var f = Fragment(index: 0, seq: 0, count: 0, payload: Data())
        var r = ProtoReader(data)
        while let (field, value) = try r.next() {
            switch (field, value) {
            case (1, .varint(let v)): f.index = UInt32(truncatingIfNeeded: v)
            case (2, .varint(let v)): f.seq = UInt32(truncatingIfNeeded: v)
            case (3, .varint(let v)): f.count = UInt32(truncatingIfNeeded: v)
            case (4, .bytes(let d)): f.payload = d
            default: break
            }
        }
        return f
    }

    /// Splits a command into fragments of at most `size` payload bytes.
    public static func split(_ message: Data, index: UInt32, size: Int) -> [Fragment] {
        var chunks: [Data] = []
        var start = 0
        repeat {
            let end = min(start + size, message.count)
            chunks.append(message.subdata(in: (message.startIndex + start)..<(message.startIndex + end)))
            start = end
        } while start < message.count
        return chunks.enumerated().map {
            Fragment(index: index, seq: UInt32($0.offset), count: UInt32(chunks.count), payload: $0.element)
        }
    }
}

/// Puts fragments back together into whole messages.
public struct Reassembler {
    private var pending: [UInt32: (count: UInt32, parts: [UInt32: Data])] = [:]
    public init() {}

    /// Returns a complete message once its last fragment has arrived.
    public mutating func add(_ f: Fragment) -> Data? {
        var entry = pending[f.index] ?? (count: 0, parts: [:])
        if f.count != 0, entry.count == 0 { entry.count = f.count }
        entry.parts[f.seq] = f.payload
        if entry.count != 0, entry.parts.count >= Int(entry.count) {
            pending[f.index] = nil
            var whole = Data()
            for i in 0..<entry.count { whole.append(entry.parts[i] ?? Data()) }
            return whole
        }
        pending[f.index] = entry
        return nil
    }
}

/// Commands sent to the pendant (ServerCommandMsg).
public enum Command: Sendable {
    case setCurrentTime(unixMilliseconds: UInt64)
    case deleteFlashPage(olderThanOrEqualTo: UInt32)
    case downloadFlashPages(batch: Bool)
    case getDeviceInfo

    /// - Parameter expectsReply: false marks the command "do not acknowledge".
    public func encoded(requestID: Int64, expectsReply: Bool) -> Data {
        var body = ProtoWriter()
        let field: Int
        switch self {
        case .setCurrentTime(let ms):
            field = 6
            body.varint(field: 1, ms)
        case .deleteFlashPage(let index):
            field = 7
            body.varint(field: 1, UInt64(index))
        case .downloadFlashPages(let batch):
            field = 8
            body.bool(field: 1, batch)
        case .getDeviceInfo:
            field = 14
        }
        var request = ProtoWriter()
        request.varint(field: 1, UInt64(bitPattern: requestID))
        request.bool(field: 2, !expectsReply)

        var message = ProtoWriter()
        message.bytes(field: field, body.data)
        message.bytes(field: 30, request.data)
        return message.data
    }
}

public struct DeviceInfo: Equatable {
    public var deviceID: UInt64 = 0
    public var firmware = ""
    public var batteryPercent = 0
}

/// One page of the pendant's storage, as delivered during a sync.
public struct StorageBuffer {
    public var ingestType = 0      // 1 real-time, 2 batch, 3 debug logs (not audio)
    public var session = 0
    public var run = 0
    public var index: UInt32 = 0   // page number; acknowledged with deleteFlashPage
    public var flashPage = Data()
}

/// A message from the pendant (PendantAllMsg).
public struct PendantMessage {
    public var requestID: Int64 = 0
    public var deviceInfo: DeviceInfo?
    public var storageBuffer: StorageBuffer?

    public static func decode(_ data: Data) throws -> PendantMessage {
        var m = PendantMessage()
        var r = ProtoReader(data)
        while let (field, value) = try r.next() {
            guard case .bytes(let sub) = value else { continue }
            switch field {
            case 6:
                var rr = ProtoReader(sub)
                while let (f, v) = try rr.next() {
                    if f == 1, case .varint(let id) = v { m.requestID = Int64(bitPattern: id) }
                }
            case 1:
                var info = DeviceInfo()
                var rr = ProtoReader(sub)
                while let (f, v) = try rr.next() {
                    switch (f, v) {
                    case (1, .varint(let x)): info.deviceID = x
                    case (3, .bytes(let d)): info.firmware = String(decoding: d, as: UTF8.self)
                    case (12, .varint(let x)): info.batteryPercent = Int(Int32(truncatingIfNeeded: x))
                    default: break
                    }
                }
                m.deviceInfo = info
            case 2:
                var sb = StorageBuffer()
                var rr = ProtoReader(sub)
                while let (f, v) = try rr.next() {
                    switch (f, v) {
                    case (1, .varint(let x)): sb.ingestType = Int(x)
                    case (2, .varint(let x)): sb.session = Int(Int32(truncatingIfNeeded: x))
                    case (3, .varint(let x)): sb.run = Int(Int32(truncatingIfNeeded: x))
                    case (5, .varint(let x)): sb.index = UInt32(truncatingIfNeeded: x)
                    case (6, .bytes(let d)): sb.flashPage = d
                    default: break
                    }
                }
                m.storageBuffer = sb
            default:
                break
            }
        }
        return m
    }
}

/// The audio inside one storage page.
public struct FlashPage {
    public var absoluteTimestampMs: UInt64 = 0   // pendant's wall clock when the page was sealed
    public var bootUptimeMs: UInt64 = 0          // pendant's uptime when the page was sealed
    public var opusPackets: [Data] = []          // one 20 ms Opus packet per audio chunk

    public static func decode(_ data: Data) throws -> FlashPage {
        var page = FlashPage()
        var r = ProtoReader(data)
        while let (field, value) = try r.next() {
            switch (field, value) {
            case (1, .varint(let v)): page.absoluteTimestampMs = v
            case (2, .varint(let v)): page.bootUptimeMs = v
            case (3, .bytes(let chunk)):
                // Chunk: field 2 is audio_data; within it field 4 (or 5 with
                // manual beamforming) is the Opus packet.
                var cr = ProtoReader(chunk)
                while let (cf, cv) = try cr.next() {
                    guard cf == 2, case .bytes(let audio) = cv else { continue }
                    var beamformed = Data(), manual = Data()
                    var ar = ProtoReader(audio)
                    while let (af, av) = try ar.next() {
                        if af == 4, case .bytes(let d) = av { beamformed = d }
                        if af == 5, case .bytes(let d) = av { manual = d }
                    }
                    let opus = beamformed.isEmpty ? manual : beamformed
                    if !opus.isEmpty { page.opusPackets.append(opus) }
                }
            default: break
            }
        }
        return page
    }
}
