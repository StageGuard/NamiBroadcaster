import Foundation

// MARK: - AMF0 value model (encoding)

/// AMF0 value tree used to build RTMP command / data message payloads.
indirect enum AMF0Value {
    case number(Double)
    case boolean(Bool)
    case string(String)
    /// Anonymous object; pair order is preserved on the wire.
    case object([(String, AMF0Value)])
    case null
    /// ECMA (associative) array; the count hint is derived from the pair count.
    case ecmaArray([(String, AMF0Value)])
}

enum AMF0Error: Error, CustomStringConvertible {
    case truncated
    case malformedObject
    case unsupportedMarker(UInt8)

    var description: String {
        switch self {
        case .truncated: return "AMF0 payload truncated"
        case .malformedObject: return "AMF0 object malformed"
        case .unsupportedMarker(let marker): return "AMF0 unsupported marker 0x\(String(marker, radix: 16))"
        }
    }
}

/// Minimal AMF0 encoder/decoder covering the types RTMP publishing needs:
/// number, boolean, string, object, null, ECMA array (encode + decode) and
/// strict array / long string / date / undefined (decode only).
enum AMF0 {

    // MARK: Encoding

    static func encode(_ values: [AMF0Value]) -> Data {
        var out = Data()
        for value in values { append(value, to: &out) }
        return out
    }

    private static func append(_ value: AMF0Value, to out: inout Data) {
        switch value {
        case .number(let v):
            out.append(0x00)
            appendDouble(v, to: &out)
        case .boolean(let v):
            out.append(0x01)
            out.append(v ? 1 : 0)
        case .string(let s):
            let utf8 = Array(s.utf8)
            if utf8.count > 0xFFFF {
                out.append(0x0C) // long string
                appendU32(UInt32(utf8.count), to: &out)
            } else {
                out.append(0x02)
                appendU16(UInt16(utf8.count), to: &out)
            }
            out.append(contentsOf: utf8)
        case .object(let pairs):
            out.append(0x03)
            appendProperties(pairs, to: &out)
        case .null:
            out.append(0x05)
        case .ecmaArray(let pairs):
            out.append(0x08)
            appendU32(UInt32(pairs.count), to: &out)
            appendProperties(pairs, to: &out)
        }
    }

    private static func appendProperties(_ pairs: [(String, AMF0Value)], to out: inout Data) {
        for (key, value) in pairs {
            let utf8 = Array(key.utf8).prefix(0xFFFF)
            appendU16(UInt16(utf8.count), to: &out)
            out.append(contentsOf: utf8)
            append(value, to: &out)
        }
        out.append(contentsOf: [0x00, 0x00, 0x09]) // object end marker
    }

    private static func appendU16(_ v: UInt16, to out: inout Data) {
        out.append(UInt8(v >> 8))
        out.append(UInt8(v & 0xFF))
    }

    private static func appendU32(_ v: UInt32, to out: inout Data) {
        out.append(UInt8((v >> 24) & 0xFF))
        out.append(UInt8((v >> 16) & 0xFF))
        out.append(UInt8((v >> 8) & 0xFF))
        out.append(UInt8(v & 0xFF))
    }

    private static func appendDouble(_ v: Double, to out: inout Data) {
        var bits = v.bitPattern.bigEndian
        withUnsafeBytes(of: &bits) { out.append(contentsOf: $0) }
    }

    // MARK: Decoding

    /// Decodes as many sequential AMF0 values as possible from `payload`.
    /// Objects/ECMA arrays become `[String: Any?]`, strict arrays `[Any?]`,
    /// null/undefined `nil`, dates the epoch-milliseconds Double.
    static func decode(_ payload: Data) -> [Any?] {
        var reader = ByteReader(bytes: [UInt8](payload))
        var values: [Any?] = []
        do {
            while reader.hasMore {
                values.append(try decodeValue(&reader))
            }
        } catch {
            // Tolerate trailing garbage / unsupported markers: keep what parsed.
        }
        return values
    }

    private static func decodeValue(_ r: inout ByteReader) throws -> Any? {
        let marker = try r.u8()
        switch marker {
        case 0x00:
            return try r.double()
        case 0x01:
            return try r.u8() != 0
        case 0x02:
            let length = Int(try r.u16())
            return try r.utf8(length)
        case 0x03:
            return try decodeProperties(&r)
        case 0x05, 0x06: // null, undefined
            return nil
        case 0x08: // ECMA array: 32-bit count hint then object-style properties
            _ = try r.u32()
            return try decodeProperties(&r)
        case 0x0A: // strict array
            let count = Int(try r.u32())
            var items: [Any?] = []
            items.reserveCapacity(min(count, 1024))
            for _ in 0..<count { items.append(try decodeValue(&r)) }
            return items
        case 0x0B: // date: double epoch ms + 2-byte (reserved) timezone
            let value = try r.double()
            _ = try r.u16()
            return value
        case 0x0C:
            let length = Int(try r.u32())
            return try r.utf8(length)
        default:
            throw AMF0Error.unsupportedMarker(marker)
        }
    }

    private static func decodeProperties(_ r: inout ByteReader) throws -> [String: Any?] {
        var dict: [String: Any?] = [:]
        while true {
            let keyLength = Int(try r.u16())
            if keyLength == 0 {
                let marker = try r.u8()
                if marker == 0x09 { break } // object end
                throw AMF0Error.malformedObject
            }
            let key = try r.utf8(keyLength)
            // updateValue keeps keys whose decoded value is an explicit null.
            dict.updateValue(try decodeValue(&r), forKey: key)
        }
        return dict
    }

    // MARK: Byte reader

    private struct ByteReader {
        let bytes: [UInt8]
        var pos = 0

        var hasMore: Bool { pos < bytes.count }

        mutating func u8() throws -> UInt8 {
            guard pos < bytes.count else { throw AMF0Error.truncated }
            defer { pos += 1 }
            return bytes[pos]
        }

        mutating func take(_ n: Int) throws -> ArraySlice<UInt8> {
            guard n >= 0, pos + n <= bytes.count else { throw AMF0Error.truncated }
            defer { pos += n }
            return bytes[pos..<(pos + n)]
        }

        mutating func u16() throws -> UInt16 {
            let s = try take(2)
            return UInt16(s[s.startIndex]) << 8 | UInt16(s[s.startIndex + 1])
        }

        mutating func u32() throws -> UInt32 {
            let s = try take(4)
            return UInt32(s[s.startIndex]) << 24 | UInt32(s[s.startIndex + 1]) << 16
                | UInt32(s[s.startIndex + 2]) << 8 | UInt32(s[s.startIndex + 3])
        }

        mutating func double() throws -> Double {
            let s = try take(8)
            var bits: UInt64 = 0
            for byte in s { bits = bits << 8 | UInt64(byte) }
            return Double(bitPattern: bits)
        }

        mutating func utf8(_ n: Int) throws -> String {
            String(decoding: try take(n), as: UTF8.self)
        }
    }
}
