import Foundation

/// The numbers in the bundle's line blobs (`shape.points` and `shape.stops` in
/// schema/bundle.sql): base-128 varints, seven bits a byte from the low end,
/// with the top bit set on every byte of a number but its last.
enum Varint {
    /// Every number in `blob`, in order. Nil when the blob ends in the middle
    /// of a number or a number does not fit in 64 bits. An empty blob has no
    /// numbers.
    static func numbers(in blob: Data) -> [UInt64]? {
        var numbers: [UInt64] = []
        // Steps between neighbouring points are small: most numbers take one
        // or two bytes.
        numbers.reserveCapacity(blob.count / 2 + 1)
        var value: UInt64 = 0
        var shift = 0
        for byte in blob {
            let bits = UInt64(byte & 0x7F)
            // The tenth byte of a number has room for one more bit only.
            guard shift < 64, shift < 63 || bits <= 1 else { return nil }
            value |= bits << UInt64(shift)
            if byte & 0x80 == 0 {
                numbers.append(value)
                value = 0
                shift = 0
            } else {
                shift += 7
            }
        }
        return shift == 0 ? numbers : nil
    }

    /// The signed number a zigzag value stands for: 0, -1, 1, -2, 2, ... for
    /// 0, 1, 2, 3, 4, ...
    static func zigzag(_ value: UInt64) -> Int64 {
        Int64(bitPattern: value >> 1) ^ -Int64(bitPattern: value & 1)
    }
}
