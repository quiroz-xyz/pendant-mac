import Foundation

/// Minimal protobuf wire-format reading and writing: just what the pendant's
/// messages need, so the library has no dependencies and runs on macOS and iOS.
enum ProtoValue {
    case varint(UInt64)
    case bytes(Data)
    case fixed64(UInt64)
    case fixed32(UInt32)
}

struct ProtoError: Error, CustomStringConvertible {
    let description: String
}

struct ProtoReader {
    private let data: Data
    private var pos: Data.Index

    init(_ data: Data) {
        self.data = data
        self.pos = data.startIndex
    }

    private mutating func readVarint() throws -> UInt64 {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while true {
            guard pos < data.endIndex else { throw ProtoError(description: "truncated varint") }
            let byte = data[pos]
            pos += 1
            result |= UInt64(byte & 0x7F) << shift
            if byte & 0x80 == 0 { return result }
            shift += 7
            if shift > 63 { throw ProtoError(description: "varint too long") }
        }
    }

    /// The next field, or nil at the end of the message.
    mutating func next() throws -> (field: Int, value: ProtoValue)? {
        guard pos < data.endIndex else { return nil }
        let tag = try readVarint()
        let field = Int(tag >> 3)
        switch tag & 0x07 {
        case 0:
            return (field, .varint(try readVarint()))
        case 1:
            guard data.endIndex - pos >= 8 else { throw ProtoError(description: "truncated fixed64") }
            var v: UInt64 = 0
            for i in 0..<8 { v |= UInt64(data[pos + i]) << UInt64(8 * i) }
            pos += 8
            return (field, .fixed64(v))
        case 2:
            let length = Int(try readVarint())
            guard length >= 0, data.endIndex - pos >= length else { throw ProtoError(description: "truncated bytes") }
            let slice = data.subdata(in: pos..<(pos + length))
            pos += length
            return (field, .bytes(slice))
        case 5:
            guard data.endIndex - pos >= 4 else { throw ProtoError(description: "truncated fixed32") }
            var v: UInt32 = 0
            for i in 0..<4 { v |= UInt32(data[pos + i]) << UInt32(8 * i) }
            pos += 4
            return (field, .fixed32(v))
        default:
            throw ProtoError(description: "unsupported wire type \(tag & 0x07) for field \(field)")
        }
    }
}

struct ProtoWriter {
    private(set) var data = Data()

    static func varint(_ value: UInt64) -> Data {
        var v = value
        var out = Data()
        while v > 0x7F {
            out.append(UInt8(v & 0x7F) | 0x80)
            v >>= 7
        }
        out.append(UInt8(v))
        return out
    }

    mutating func varint(field: Int, _ value: UInt64) {
        data.append(Self.varint(UInt64(field) << 3))
        data.append(Self.varint(value))
    }

    mutating func bool(field: Int, _ value: Bool) {
        if value { varint(field: field, 1) }      // proto3 leaves out false
    }

    mutating func bytes(field: Int, _ value: Data) {
        data.append(Self.varint(UInt64(field) << 3 | 2))
        data.append(Self.varint(UInt64(value.count)))
        data.append(value)
    }
}
