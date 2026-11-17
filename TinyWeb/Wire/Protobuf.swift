import Foundation

/// Hand-rolled protobuf wire primitives mirroring protobufjs'
/// behaviour for the proto3 schemas in `tinywebrust-assembly/proto/`
/// (the TS reference uses protobufjs over the same definitions):
/// varint + length-delimited fields, with proto3 default-value
/// elision — zero numbers, false bools, empty strings and empty
/// bytes are never written. Repeated bytes elements are written one
/// tag per element, in order.

public enum ProtobufError: Error, Equatable {
    case truncatedVarint
    case varintTooLong
    case truncatedData
    case invalidWireType(Int)
    case invalidFieldNumber
    case lengthOverflow
}

public struct ProtobufWriter {
    public private(set) var data = Data()

    public init() {}

    public mutating func writeVarint(_ value: UInt64) {
        var v = value
        while true {
            let byte = UInt8(v & 0x7F)
            v >>= 7
            if v == 0 {
                data.append(byte)
                return
            }
            data.append(byte | 0x80)
        }
    }

    public mutating func writeTag(fieldNumber: Int, wireType: Int) {
        writeVarint(UInt64((fieldNumber << 3) | wireType))
    }

    public mutating func writeLengthDelimited(_ bytes: Data) {
        writeVarint(UInt64(bytes.count))
        data.append(bytes)
    }

    // MARK: Field writers (proto3 elision)

    /// Writes a length-delimited field unless `bytes` is empty.
    public mutating func writeBytesField(_ fieldNumber: Int, _ bytes: Data) {
        if bytes.isEmpty { return }
        writeTag(fieldNumber: fieldNumber, wireType: 2)
        writeLengthDelimited(bytes)
    }

    /// Writes a length-delimited field even when empty (repeated
    /// elements and nested messages that must be present).
    public mutating func writeBytesFieldAlways(_ fieldNumber: Int, _ bytes: Data) {
        writeTag(fieldNumber: fieldNumber, wireType: 2)
        writeLengthDelimited(bytes)
    }

    public mutating func writeStringField(_ fieldNumber: Int, _ string: String) {
        if string.isEmpty { return }
        writeBytesField(fieldNumber, Data(string.utf8))
    }

    public mutating func writeUInt32Field(_ fieldNumber: Int, _ value: UInt32) {
        if value == 0 { return }
        writeTag(fieldNumber: fieldNumber, wireType: 0)
        writeVarint(UInt64(value))
    }

    public mutating func writeUInt64Field(_ fieldNumber: Int, _ value: UInt64) {
        if value == 0 { return }
        writeTag(fieldNumber: fieldNumber, wireType: 0)
        writeVarint(value)
    }

    /// int64: negative values encode as the 10-byte two's-complement
    /// varint, exactly as protobufjs emits them.
    public mutating func writeInt64Field(_ fieldNumber: Int, _ value: Int64) {
        if value == 0 { return }
        writeTag(fieldNumber: fieldNumber, wireType: 0)
        writeVarint(UInt64(bitPattern: value))
    }

    /// Double: fixed64 (wire type 1), 8 little-endian bytes of
    /// the IEEE-754 bit pattern. Elided when zero (proto3).
    public mutating func writeDoubleField(_ fieldNumber: Int, _ value: Double) {
        if value == 0 { return }
        writeTag(fieldNumber: fieldNumber, wireType: 1)
        var bits = value.bitPattern.littleEndian
        data.append(Data(bytes: &bits, count: 8))
    }

    public mutating func writeBoolField(_ fieldNumber: Int, _ value: Bool) {
        if !value { return }
        writeTag(fieldNumber: fieldNumber, wireType: 0)
        writeVarint(1)
    }

    /// Writes each element as its own length-delimited field,
    /// including empty elements (protobufjs repeated-bytes shape).
    public mutating func writeRepeatedBytesField(_ fieldNumber: Int, _ values: [Data]) {
        for value in values {
            writeBytesFieldAlways(fieldNumber, value)
        }
    }

    /// Writes a nested message, always present on the wire.
    public mutating func writeMessageField(_ fieldNumber: Int, _ message: Data) {
        writeBytesFieldAlways(fieldNumber, message)
    }
}

public struct ProtobufReader {
    public let data: Data
    public private(set) var offset: Int = 0

    public init(_ data: Data) {
        self.data = data
    }

    public var isAtEnd: Bool { offset >= data.count }

    public mutating func readVarint() throws -> UInt64 {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while true {
            guard offset < data.count else { throw ProtobufError.truncatedVarint }
            let byte = data[offset]
            offset += 1
            if shift == 63 {
                // 10th byte: only bit 0 may be set.
                guard byte <= 1 else { throw ProtobufError.varintTooLong }
                result |= UInt64(byte) << shift
                return result
            }
            result |= UInt64(byte & 0x7F) << shift
            if byte & 0x80 == 0 { return result }
            shift += 7
            guard shift < 70 else { throw ProtobufError.varintTooLong }
        }
    }

    /// Returns (fieldNumber, wireType).
    public mutating func readTag() throws -> (fieldNumber: Int, wireType: Int) {
        let tag = try readVarint()
        let field = Int(tag >> 3)
        guard field > 0 else { throw ProtobufError.invalidFieldNumber }
        return (fieldNumber: field, wireType: Int(tag & 0x07))
    }

    public mutating func readLengthDelimited() throws -> Data {
        let length = try readVarint()
        guard length <= UInt64(Int.max), offset + Int(length) <= data.count else {
            throw ProtobufError.truncatedData
        }
        let slice = data.subdata(in: offset..<(offset + Int(length)))
        offset += Int(length)
        return slice
    }

    public mutating func readFixed64() throws -> Data {
        guard offset + 8 <= data.count else { throw ProtobufError.truncatedData }
        let slice = data.subdata(in: offset..<(offset + 8))
        offset += 8
        return slice
    }

    public mutating func readFixed32() throws -> Data {
        guard offset + 4 <= data.count else { throw ProtobufError.truncatedData }
        let slice = data.subdata(in: offset..<(offset + 4))
        offset += 4
        return slice
    }

    public mutating func readDouble() throws -> Double {
        let bytes = try readFixed64()
        var bits: UInt64 = 0
        for (index, byte) in bytes.enumerated() {
            bits |= UInt64(byte) << UInt64(index * 8)
        }
        return Double(bitPattern: bits)
    }

    /// Skips one field of the given wire type (decode tolerance for
    /// unknown fields).
    public mutating func skipField(wireType: Int) throws {
        switch wireType {
        case 0:
            _ = try readVarint()
        case 1:
            _ = try readFixed64()
        case 2:
            _ = try readLengthDelimited()
        case 5:
            _ = try readFixed32()
        default:
            throw ProtobufError.invalidWireType(wireType)
        }
    }
}
