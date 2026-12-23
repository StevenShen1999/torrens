import Foundation
import SQLite3
import TorrensCore

/// A value bound to a statement parameter.
enum SQLValue {
    case int(Int)
    case text(String)
}

/// Collects the values of a statement while its SQL is being written, and
/// hands out the numbered placeholder (`?1`, `?2`, ...) of each.
struct SQLBindings {
    private(set) var values: [SQLValue] = []

    /// Adds one value. The returned placeholder can be used more than once.
    mutating func add(_ value: SQLValue) -> String {
        values.append(value)
        return "?\(values.count)"
    }

    /// Adds several values and returns their placeholders for an `IN (...)`.
    mutating func list(_ items: [SQLValue]) -> String {
        items.map { add($0) }.joined(separator: ", ")
    }
}

/// The current row of a running statement. Columns are numbered from 0.
struct SQLRow {
    fileprivate let statement: OpaquePointer

    func int(_ column: Int32) -> Int {
        Int(sqlite3_column_int64(statement, column))
    }

    func optionalInt(_ column: Int32) -> Int? {
        sqlite3_column_type(statement, column) == SQLITE_NULL ? nil : int(column)
    }

    func text(_ column: Int32) -> String {
        optionalText(column) ?? ""
    }

    func optionalText(_ column: Int32) -> String? {
        sqlite3_column_text(statement, column).map { String(cString: $0) }
    }

    func double(_ column: Int32) -> Double {
        sqlite3_column_double(statement, column)
    }

    /// A BLOB column's bytes. Empty for NULL.
    func data(_ column: Int32) -> Data {
        guard let bytes = sqlite3_column_blob(statement, column) else { return Data() }
        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, column)))
    }
}

/// A read-only connection to a SQLite file, with the `NAMEORDER` collation
/// (see `NameOrder`) available to its queries.
///
/// Not safe to share: `SQLiteTimetable` holds the only reference and its actor
/// isolation keeps calls from overlapping. Every failure is reported as
/// `TorrensError.corruptBundle`.
final class SQLiteDatabase {
    private let handle: OpaquePointer

    init(readingFileAt url: URL) throws {
        var handle: OpaquePointer?
        let code = sqlite3_open_v2(url.path(percentEncoded: false), &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil)
        guard code == SQLITE_OK, let handle else {
            // SQLite hands back a handle even when opening fails, to carry the message.
            let reason = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "out of memory"
            sqlite3_close(handle)
            throw TorrensError.corruptBundle(reason)
        }
        // A collation belongs to the connection; nothing is written to the file.
        let registered = sqlite3_create_collation(handle, NameOrder.collationName, SQLITE_UTF8, nil) { _, leftCount, left, rightCount, right in
            NameOrder.compare(
                UnsafeRawBufferPointer(start: left, count: Int(leftCount)), UnsafeRawBufferPointer(start: right, count: Int(rightCount)))
        }
        guard registered == SQLITE_OK else {
            let reason = String(cString: sqlite3_errmsg(handle))
            sqlite3_close(handle)
            throw TorrensError.corruptBundle(reason)
        }
        self.handle = handle
    }

    deinit {
        sqlite3_close(handle)
    }

    /// Runs `sql` with `values` bound to `?1`, `?2`, ... and maps every row.
    func rows<T>(_ sql: String, _ values: [SQLValue] = [], _ read: (SQLRow) throws -> T) throws -> [T] {
        var prepared: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &prepared, nil) == SQLITE_OK, let statement = prepared else {
            sqlite3_finalize(prepared)
            throw failure()
        }
        defer { sqlite3_finalize(statement) }

        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            let code =
                switch value {
                case .int(let number): sqlite3_bind_int64(statement, index, Int64(number))
                case .text(let string): sqlite3_bind_text(statement, index, string, -1, Self.transient)
                }
            guard code == SQLITE_OK else { throw failure() }
        }

        var result: [T] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: result.append(try read(SQLRow(statement: statement)))
            case SQLITE_DONE: return result
            default: throw failure()
            }
        }
    }

    private func failure() -> TorrensError {
        .corruptBundle(String(cString: sqlite3_errmsg(handle)))
    }

    /// `SQLITE_TRANSIENT`, which Swift does not import: SQLite copies the
    /// bound string before the call returns.
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
}
