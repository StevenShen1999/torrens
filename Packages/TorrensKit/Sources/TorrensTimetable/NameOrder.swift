/// The order in which names are listed: ASCII case is ignored and a run of
/// digits counts as one number, so "Stop 2" comes before "Stop 10" and route
/// "99C" before "100". It works on UTF-8 bytes and does not depend on the
/// device locale.
///
/// `SQLiteDatabase` registers it as the SQL collation `NAMEORDER`, so queries
/// can sort and apply their `LIMIT` inside SQLite.
enum NameOrder {
    static let collationName = "NAMEORDER"

    /// Negative if `lhs` sorts first, positive if `rhs` does, 0 if they are
    /// equal in this order.
    static func compare(_ lhs: UnsafeRawBufferPointer, _ rhs: UnsafeRawBufferPointer) -> Int32 {
        var left = 0
        var right = 0
        while left < lhs.count, right < rhs.count {
            if isDigit(lhs[left]), isDigit(rhs[right]) {
                let leftDigits = digits(in: lhs, from: left)
                let rightDigits = digits(in: rhs, from: right)
                // Without leading zeros, the longer number is the larger one.
                if leftDigits.count != rightDigits.count { return leftDigits.count < rightDigits.count ? -1 : 1 }
                for offset in 0..<leftDigits.count where lhs[leftDigits.lowerBound + offset] != rhs[rightDigits.lowerBound + offset] {
                    return lhs[leftDigits.lowerBound + offset] < rhs[rightDigits.lowerBound + offset] ? -1 : 1
                }
                left = leftDigits.upperBound
                right = rightDigits.upperBound
            } else {
                let leftByte = lowercased(lhs[left])
                let rightByte = lowercased(rhs[right])
                if leftByte != rightByte { return leftByte < rightByte ? -1 : 1 }
                left += 1
                right += 1
            }
        }
        // One is a prefix of the other: the shorter one sorts first.
        let leftRest = lhs.count - left
        let rightRest = rhs.count - right
        return leftRest == rightRest ? 0 : (leftRest < rightRest ? -1 : 1)
    }

    static func compare(_ lhs: String, _ rhs: String) -> Int32 {
        var lhs = lhs
        var rhs = rhs
        return lhs.withUTF8 { left in rhs.withUTF8 { right in compare(UnsafeRawBufferPointer(left), UnsafeRawBufferPointer(right)) } }
    }

    /// The run of digits starting at `start`, without its leading zeros.
    private static func digits(in bytes: UnsafeRawBufferPointer, from start: Int) -> Range<Int> {
        var end = start
        while end < bytes.count, isDigit(bytes[end]) { end += 1 }
        var first = start
        while first < end - 1, bytes[first] == UInt8(ascii: "0") { first += 1 }
        return first..<end
    }

    private static func isDigit(_ byte: UInt8) -> Bool {
        byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9")
    }

    private static func lowercased(_ byte: UInt8) -> UInt8 {
        byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z") ? byte + 32 : byte
    }
}
