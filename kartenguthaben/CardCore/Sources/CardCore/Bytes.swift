import Foundation

public typealias Bytes = [UInt8]

private let hexDigits = Array("0123456789ABCDEF".utf8)

public extension Sequence where Element == UInt8 {
    /// Upper-case hex without separators, e.g. `5F8415`.
    var hex: String {
        var out = [UInt8]()
        for byte in self {
            out.append(hexDigits[Int(byte >> 4)])
            out.append(hexDigits[Int(byte & 0x0F)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// Upper-case hex with a space between bytes, e.g. `5F 84 15`.
    var spacedHex: String {
        map { [$0].hex }.joined(separator: " ")
    }
}

public extension Array where Element == UInt8 {
    /// Parses hex text; spaces, colons and line breaks are ignored.
    /// Returns nil for an odd number of digits or a non-hex character.
    init?(hex text: String) {
        var nibbles = [UInt8]()
        for scalar in text.unicodeScalars {
            switch scalar {
            case "0"..."9": nibbles.append(UInt8(scalar.value - 48))
            case "a"..."f": nibbles.append(UInt8(scalar.value - 87))
            case "A"..."F": nibbles.append(UInt8(scalar.value - 55))
            case " ", ":", "\n", "\t", "\r": continue
            default: return nil
            }
        }
        guard nibbles.count % 2 == 0 else { return nil }
        self = stride(from: 0, to: nibbles.count, by: 2).map { nibbles[$0] << 4 | nibbles[$0 + 1] }
    }
}

enum ByteOrder {
    case littleEndian
    case bigEndian
}

/// Reads up to eight bytes as an unsigned integer.
func unsignedInteger<C: Collection>(_ bytes: C, _ order: ByteOrder) -> UInt64 where C.Element == UInt8 {
    precondition(bytes.count <= 8, "at most eight bytes fit into UInt64")
    var value: UInt64 = 0
    switch order {
    case .bigEndian:
        for byte in bytes { value = value << 8 | UInt64(byte) }
    case .littleEndian:
        for byte in bytes.reversed() { value = value << 8 | UInt64(byte) }
    }
    return value
}

/// Reads four little-endian bytes as a signed 32-bit integer (DESFire value files are signed).
func signedInt32LE<C: Collection>(_ bytes: C) -> Int32 where C.Element == UInt8 {
    Int32(bitPattern: UInt32(truncatingIfNeeded: unsignedInteger(bytes.prefix(4), .littleEndian)))
}

/// Encodes the low three bytes of `value`, least significant byte first (DESFire offsets and lengths).
func threeBytesLE(_ value: Int) -> Bytes {
    [UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF), UInt8((value >> 16) & 0xFF)]
}
